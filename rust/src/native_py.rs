//! 进程内嵌 CPython 的 PTC 后端。
//!
//! 设备不允许 `execve`，也没有系统 `python3`：解释器是随包签名的
//! `libpython3.12.so`。这里用 C API 在应用进程内直接执行脚本，标准库与
//! 三方扩展由宿主提供的 `PYTHONPATH` 解析。
//!
//! 当前实现**不桥接工具调用**（脚本只能使用 Python 生态）；PTC 的
//! `bootstrap.py` 控制通道是独立的一步，待基础执行稳定后再接。

use std::sync::Arc;
#[cfg(target_env = "ohos")]
use std::sync::Mutex;

use async_trait::async_trait;
use mink::runtime::ptc::{
    PtcBackendKind, PtcBindingDispatcher, PtcConfig, PtcFailureKind, PtcRunFailure, PtcRunRequest,
    PtcRunResult, PtcRunSpec, PtcRuntime, resolve_timeout_and_cwd,
};

/// CPython 的全局初始化只能成功一次，且在进程内共享。
#[cfg(target_env = "ohos")]
static INIT: Mutex<()> = Mutex::new(());

/// 内嵌解释器是**进程级单例**：`sys.stdout`、`sys.path`、cwd、临时文件名
/// 都是全局的，两路会话同时跑会互相踩踏。这里把每次 Python 执行串行化。
/// `native_py` 的 async 路径用 `.lock().await`，同步的 `PythonBackend`
/// 用 `.blocking_lock()`。
pub(crate) static PY_LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

#[cfg(target_env = "ohos")]
mod ffi {
    use std::os::raw::{c_char, c_int};

    /// `PyObject`；只当不透明指针用。
    pub type PyObject = std::ffi::c_void;
    /// `Py_file_input`（`PyRun_String` 的 start 参数）。
    pub const PY_FILE_INPUT: c_int = 257;

    #[link(name = "python3.12")]
    unsafe extern "C" {
        pub fn Py_IsInitialized() -> c_int;
        pub fn Py_Initialize();
        pub fn Py_GetVersion() -> *const c_char;
        /// CPython 要求每个调用线程先持有 GIL。
        pub fn PyGILState_Ensure() -> c_int;
        pub fn PyGILState_Release(state: c_int);
        /// 初始化完成后释放主线程持有的 GIL，否则其他线程永远拿不到。
        pub fn PyEval_SaveThread() -> *mut std::ffi::c_void;
        pub fn PyRun_String(
            code: *const c_char,
            start: c_int,
            globals: *mut PyObject,
            locals: *mut PyObject,
        ) -> *mut PyObject;
        pub fn PyImport_AddModule(name: *const c_char) -> *mut PyObject;
        pub fn PyModule_GetDict(module: *mut PyObject) -> *mut PyObject;
        pub fn PyDict_GetItemString(dict: *mut PyObject, key: *const c_char) -> *mut PyObject;
        pub fn PyUnicode_AsUTF8(obj: *mut PyObject) -> *const c_char;
        pub fn PyErr_Print();
        pub fn Py_DecRef(obj: *mut PyObject);
        /// 执行一段源码：bootstrap 自己接管控制 fd 并进入循环。
        pub fn PyRun_SimpleString(code: *const c_char) -> c_int;
        /// 以 `RTLD_GLOBAL` 加载 libpython：`ctypes.pythonapi` 靠
        /// `dlsym(RTLD_DEFAULT, ...)` 找 C API 符号，而依赖链默认是 local。
        pub fn dlopen(filename: *const c_char, flags: c_int) -> *mut std::ffi::c_void;
    }

    /// musl/OHOS 的 `RTLD_*`。
    pub const RTLD_NOW: c_int = 2;
    pub const RTLD_GLOBAL: c_int = 0x100;
}

/// 确保解释器已初始化（只执行一次），并释放主线程持有的 GIL。
///
/// `INIT` 锁只保护初始化，不覆盖执行：否则 bootstrap 长跑期间会把
/// `Python` 工具完全堵住。执行靠 CPython 自己的 GIL 串行。
#[cfg(target_env = "ohos")]
fn ensure_initialized(python_path: &str) {
    use std::sync::atomic::{AtomicBool, Ordering};
    static INITIALIZED: AtomicBool = AtomicBool::new(false);
    if INITIALIZED.load(Ordering::SeqCst) {
        return;
    }
    let _guard = match INIT.lock() {
        Ok(guard) => guard,
        Err(poisoned) => poisoned.into_inner(),
    };
    if INITIALIZED.swap(true, Ordering::SeqCst) {
        return;
    }
    // SAFETY: 单次初始化，且在 INIT 锁内。
    unsafe {
        if let Ok(name) = std::ffi::CString::new("libpython3.12.so") {
            // 已加载时只提升可见性；失败不影响后续（ctypes.pythonapi 不可用）。
            ffi::dlopen(name.as_ptr(), ffi::RTLD_NOW | ffi::RTLD_GLOBAL);
        }
        std::env::set_var("PYTHONPATH", python_path);
        std::env::set_var("PYTHONDONTWRITEBYTECODE", "1");
        if ffi::Py_IsInitialized() == 0 {
            ffi::Py_Initialize();
            // 初始化后 GIL 由当前线程持有；先放掉，否则其他线程永远拿不到。
            ffi::PyEval_SaveThread();
        }
    }
}

/// 持有一段 GIL；`Drop` 时释放。
///
/// 调用方必须先调 `ensure_initialized`：这里不负责初始化，否则
/// 每次执行都去抢 `INIT` 锁。
#[cfg(target_env = "ohos")]
struct GilGuard(std::os::raw::c_int);

#[cfg(target_env = "ohos")]
impl GilGuard {
    fn acquire() -> Self {
        // SAFETY: 解释器已由 ensure_initialized 初始化。
        unsafe { Self(ffi::PyGILState_Ensure()) }
    }
}

#[cfg(target_env = "ohos")]
impl Drop for GilGuard {
    fn drop(&mut self) {
        // SAFETY: 与 acquire() 里的 PyGILState_Ensure 配对。
        unsafe { ffi::PyGILState_Release(self.0) };
    }
}

/// 包装脚本：把用户脚本的 stdout/stderr 与异常收进字符串，再由宿主读取。
///
/// 用户代码通过 `SCRIPT`（文件路径）传入，避免把任意源码拼进 Python 字面量。
#[cfg(target_env = "ohos")]
const WRAPPER: &str = r#"
import builtins as _mink_builtin_mod
import io, os, sys, time, traceback
_mink_out, _mink_err, _mink_exc = io.StringIO(), io.StringIO(), ""
_old_out, _old_err = sys.stdout, sys.stderr
sys.stdout, sys.stderr = _mink_out, _mink_err
# 不改进程 cwd（同进程里还有别的会话和子进程）：把相对路径的 open 绑到本次
# 调用的工作区。pathlib / 原生扩展仍遵循宿主进程 cwd，调用方应传绝对路径。
def _mink_open(file, *args, **kwargs):
    if not isinstance(file, int):
        path = os.fspath(file)
        base = os.fsencode(CWD) if isinstance(path, bytes) else CWD
        file = os.path.join(base, path)
    return _mink_builtin_mod.open(file, *args, **kwargs)
_mink_guest_builtins = dict(vars(_mink_builtin_mod))
_mink_guest_builtins["open"] = _mink_open
# 纯 Python 死循环不会自己让出控制权；靠 C 侧异步打断在嵌入环境里要跨线程
# 操作 GIL，风险高。这里用 trace 钩子每 256 行检查一次截止时间，超时抛
# TimeoutError，被下面的 BaseException 捕获后作为普通异常回报。
_mink_ticks = 0
_mink_deadline = time.monotonic() + TIMEOUT_SECONDS
def _mink_watch(frame, event, arg):
    global _mink_ticks
    _mink_ticks += 1
    if _mink_ticks % 256 == 0 and time.monotonic() > _mink_deadline:
        raise TimeoutError("mink: execution exceeded the tool timeout")
    return _mink_watch
sys.settrace(_mink_watch)
try:
    with open(SCRIPT, "rb") as _mink_f:
        _mink_src = _mink_f.read()
    exec(compile(_mink_src, "<mink-ptc>", "exec"),
         {"__name__": "__main__", "__builtins__": _mink_guest_builtins})
except SystemExit as _mink_exit:
    if _mink_exit.code not in (None, 0):
        _mink_exc = "SystemExit: %s" % (_mink_exit.code,)
except BaseException:
    _mink_exc = traceback.format_exc()
finally:
    sys.settrace(None)
    sys.stdout, sys.stderr = _old_out, _old_err
MINK_OUT = _mink_out.getvalue()
MINK_ERR = _mink_err.getvalue()
MINK_EXC = _mink_exc
"#;

pub struct NativePythonPtcRuntime {
    config: PtcConfig,
    /// `PYTHONPATH` 形式的路径列表（标准库 zip、三方包、C 扩展目录）。
    #[cfg_attr(not(target_env = "ohos"), allow(dead_code))]
    python_path: String,
}

impl NativePythonPtcRuntime {
    pub fn new(config: PtcConfig, python_path: impl Into<String>) -> Self {
        Self {
            config,
            python_path: python_path.into(),
        }
    }
}

/// 解释器版本（宿主启动时探测用）。
#[cfg(target_env = "ohos")]
pub fn interpreter_version(python_path: &str) -> anyhow::Result<String> {
    use std::ffi::CStr;

    ensure_initialized(python_path);
    // SAFETY: 见 `execute_script`。
    let _gil = GilGuard::acquire();
    unsafe {
        let version = ffi::Py_GetVersion();
        if version.is_null() {
            anyhow::bail!("Py_GetVersion returned null");
        }
        Ok(CStr::from_ptr(version).to_string_lossy().into_owned())
    }
}

#[cfg(not(target_env = "ohos"))]
#[allow(dead_code)]
pub fn interpreter_version(_python_path: &str) -> anyhow::Result<String> {
    anyhow::bail!("native python is only available on ohos")
}

/// 在当前线程执行 `bootstrap.py`（它会阻塞到脚本结束）。
///
/// `bootstrap_path` 是已落盘的 bootstrap 源码：不能把源码缩进包进 `try:`
/// （它第 4 行是 `from __future__`，必须在文件开头）；`error_path` 是
/// traceback 的落盘位置（设备上拿不到进程 stderr）。
#[cfg(target_env = "ohos")]
fn run_bootstrap(
    python_path: &str,
    bootstrap_path: &str,
    error_path: &str,
    capture_path: &str,
    ctrl_fd: i32,
    timeout_secs: f64,
) -> Result<(), String> {
    use std::ffi::CString;

    ensure_initialized(python_path);
    // SAFETY: 单次初始化；随后所有调用都在持有 GIL 的前提下进行。
    let _gil = GilGuard::acquire();
    unsafe {
        // 控制 fd 由调用方直接传参：走进程环境变量会让两路并发会话互相覆盖
        // （`os.environ` 在解释器初始化时缓存，本来也不该跨调用共享）。
        let path_list = python_path
            .split(':')
            .map(|entry| format!("{entry:?}"))
            .collect::<Vec<_>>()
            .join(", ");
        // 逐行拼装（不用 `\` 续行：它会吞掉行首缩进，生成的 Python 会变成
        // 语法错误）。bootstrap 末尾是 `sys.exit(_main())`，0 退出也算正常。
        let wrapped = [
            "import os as _mink_os, sys as _mink_sys".to_string(),
            // 死循环兜底：drive_bootstrap 的超时只能收尾协议层，管不住一个
            // 不再读写控制通道的紧循环。
            format!("_mink_deadline = __import__('time').monotonic() + {timeout_secs}"),
            "_mink_ticks = 0".to_string(),
            "def _mink_watch(frame, event, arg):".to_string(),
            "    global _mink_ticks".to_string(),
            "    _mink_ticks += 1".to_string(),
            "    if _mink_ticks % 256 == 0 and __import__('time').monotonic() > _mink_deadline:"
                .to_string(),
            "        raise TimeoutError('mink: execution exceeded the tool timeout')".to_string(),
            "    return _mink_watch".to_string(),
            "_mink_sys.settrace(_mink_watch)".to_string(),
            format!("for _mink_p in [{path_list}]:"),
            "    if _mink_p and _mink_p not in _mink_sys.path:".to_string(),
            "        _mink_sys.path.insert(0, _mink_p)".to_string(),
            // bootstrap 在 fd 模式下不包装 stdout（CLI 靠 stdout 管道收输出）；
            // native 嵌入没有那个管道，所以先接到捕获文件，结束后由宿主读入。
            format!("_mink_cap = open({capture_path:?}, 'w', buffering=1)"),
            "_mink_sys.stdout = _mink_cap".to_string(),
            "_mink_sys.stderr = _mink_cap".to_string(),
            "import traceback as _mink_tb".to_string(),
            "try:".to_string(),
            format!("    with open({bootstrap_path:?}, 'rb') as _mink_bf:"),
            "        _mink_src = _mink_bf.read()".to_string(),
            // 用非 __main__ 名字加载：末尾的 `__main__` 守卫不触发，模块只
            // 导出 run_embedded；控制流由这里显式传入（宿主契约，不改全局状态）。
            format!(
                "    _mink_ns = {{'__name__': 'mink_bootstrap', '__file__': {bootstrap_path:?}}}"
            ),
            format!("    exec(compile(_mink_src, {bootstrap_path:?}, 'exec'), _mink_ns)"),
            format!(
                "    _mink_reader = _mink_os.fdopen(_mink_os.dup({ctrl_fd}), 'rb', buffering=0)"
            ),
            format!(
                "    _mink_writer = _mink_os.fdopen(_mink_os.dup({ctrl_fd}), 'wb', buffering=0)"
            ),
            "    _mink_ns['run_embedded'](_mink_reader, _mink_writer)".to_string(),
            "except BaseException as _mink_exc:".to_string(),
            // 关键：不能 re-raise。bootstrap 在用户脚本抛异常时 `_main()` 返回 1，
            // 会变成 SystemExit(1)；re-raise 会让 PyRun_SimpleString 走
            // PyErr_Print，格式化含虚拟文件/asyncio frame 的 traceback 时在
            // 嵌入环境里会整进程崩溃。done 帧已经带上了错误，吞掉即可。
            "    if not isinstance(_mink_exc, SystemExit):".to_string(),
            format!("        with open({error_path:?}, 'w') as _mink_ef:"),
            "            _mink_ef.write(_mink_tb.format_exc())".to_string(),
            "finally:".to_string(),
            "    _mink_sys.settrace(None)".to_string(),
            "    try:".to_string(),
            "        _mink_cap.flush()".to_string(),
            "    except BaseException:".to_string(),
            "        pass".to_string(),
        ]
        .join("\n");
        let code =
            CString::new(wrapped.clone()).map_err(|error| format!("bootstrap source: {error}"))?;
        let rc = ffi::PyRun_SimpleString(code.as_ptr());
        if rc != 0 {
            // PyRun_SimpleString 会把异常打印到 stderr 再清掉；把 rc 与生成
            // 代码的头部带回去，至少能判断是语法错误还是运行时失败。
            let head: Vec<String> = wrapped.lines().take(8).map(str::to_string).collect();
            return Err(format!(
                "bootstrap exited rc={rc}; head: {}",
                head.join(" | ")
            ));
        }
        // 用户脚本的异常不写这里（见包裹脚本注释）；出现内容说明是 bootstrap
        // 自身失败。
        if let Ok(text) = std::fs::read_to_string(error_path)
            && !text.trim().is_empty()
        {
            return Err(text);
        }
        Ok(())
    }
}

#[cfg(not(target_env = "ohos"))]
#[allow(dead_code)]
fn run_bootstrap(
    _python_path: &str,
    _bootstrap_path: &str,
    _error_path: &str,
    _capture_path: &str,
    _ctrl_fd: i32,
    _timeout_secs: f64,
) -> Result<(), String> {
    Err("native python is only available on ohos".to_string())
}

/// 执行一段脚本，返回 PTC 结果。
#[cfg(target_env = "ohos")]
pub(crate) fn execute_script(
    python_path: &str,
    script: &str,
    cwd: &std::path::Path,
    max_output: usize,
    timeout: Option<std::time::Duration>,
) -> PtcRunResult {
    use mink::runtime::ptc::PtcOutputItem;
    use std::ffi::{CStr, CString};

    let failure = |kind: PtcFailureKind, message: String| PtcRunResult {
        output: Vec::new(),
        output_truncated: false,
        error: Some(PtcRunFailure { kind, message }),
    };

    // 脚本落到 cwd 下的临时文件：包装脚本按路径读取，避免源码转义。
    // 名字带 pid + 纳秒：两路调用即使并发也不会互相覆盖。
    let unique = format!(
        "{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|elapsed| elapsed.as_nanos())
            .unwrap_or(0)
    );
    let script_path = cwd.join(format!(".mink-ptc-script-{unique}.py"));
    if let Err(error) = std::fs::write(&script_path, script) {
        return failure(
            PtcFailureKind::SandboxUnavailable,
            format!("cannot write script to {}: {error}", script_path.display()),
        );
    }

    ensure_initialized(python_path);
    // SAFETY: 单次初始化；随后所有调用都在持有 GIL 的前提下进行。
    let _gil = GilGuard::acquire();
    unsafe {
        let Ok(module_name) = CString::new("__main__") else {
            return failure(PtcFailureKind::Protocol, "module name".to_string());
        };
        let module = ffi::PyImport_AddModule(module_name.as_ptr());
        if module.is_null() {
            ffi::PyErr_Print();
            return failure(
                PtcFailureKind::SandboxUnavailable,
                "cannot obtain __main__ module".to_string(),
            );
        }
        let globals = ffi::PyModule_GetDict(module);
        // 注入 SCRIPT 供包装脚本读取。
        let script_value = CString::new(script_path.to_string_lossy().as_bytes())
            .unwrap_or_else(|_| CString::new("/dev/null").expect("literal"));
        // 相对路径必须落在会话 cwd 上；超时交给 WRAPPER 的 trace 钩子。
        let cwd_value = CString::new(cwd.to_string_lossy().as_bytes())
            .unwrap_or_else(|_| CString::new(".").expect("literal"));
        let timeout_secs = timeout.map(|limit| limit.as_secs_f64()).unwrap_or(1e18);
        let Ok(setter) = CString::new(format!(
            "SCRIPT = {script_value:?}\nCWD = {cwd_value:?}\nTIMEOUT_SECONDS = {timeout_secs:.6}"
        )) else {
            return failure(PtcFailureKind::Protocol, "script setter".to_string());
        };
        if ffi::PyRun_String(setter.as_ptr(), ffi::PY_FILE_INPUT, globals, globals).is_null() {
            ffi::PyErr_Print();
            return failure(
                PtcFailureKind::Protocol,
                "cannot bind SCRIPT in __main__".to_string(),
            );
        }

        let Ok(wrapper) = CString::new(WRAPPER) else {
            return failure(PtcFailureKind::Protocol, "wrapper".to_string());
        };
        let result = ffi::PyRun_String(wrapper.as_ptr(), ffi::PY_FILE_INPUT, globals, globals);
        if result.is_null() {
            ffi::PyErr_Print();
            return failure(
                PtcFailureKind::Exception,
                "python wrapper failed before producing output".to_string(),
            );
        }
        ffi::Py_DecRef(result);

        let read = |key: &str| -> String {
            let Ok(name) = CString::new(key) else {
                return String::new();
            };
            let value = ffi::PyDict_GetItemString(globals, name.as_ptr());
            if value.is_null() {
                return String::new();
            }
            let text = ffi::PyUnicode_AsUTF8(value);
            if text.is_null() {
                return String::new();
            }
            CStr::from_ptr(text).to_string_lossy().into_owned()
        };
        let stdout = read("MINK_OUT");
        let stderr = read("MINK_ERR");
        let exception = read("MINK_EXC");

        let _ = std::fs::remove_file(&script_path);

        let mut text = stdout;
        if !stderr.is_empty() {
            if !text.is_empty() && !text.ends_with('\n') {
                text.push('\n');
            }
            text.push_str(&stderr);
        }
        if !exception.is_empty() {
            if !text.is_empty() && !text.ends_with('\n') {
                text.push('\n');
            }
            text.push_str(&exception);
        }

        let truncated = text.len() > max_output;
        if truncated {
            // 直接 `truncate` 会在多字节字符中间切开而 panic；退到最近的字符边界。
            let mut cut = max_output.min(text.len());
            while cut > 0 && !text.is_char_boundary(cut) {
                cut -= 1;
            }
            text.truncate(cut);
        }
        let mut output = Vec::new();
        if !text.is_empty() {
            output.push(PtcOutputItem::Text(text));
        }
        PtcRunResult {
            output,
            output_truncated: truncated,
            error: if exception.is_empty() {
                None
            } else {
                Some(PtcRunFailure {
                    kind: PtcFailureKind::Exception,
                    message: exception,
                })
            },
        }
    }
}

#[cfg(not(target_env = "ohos"))]
#[allow(dead_code)]
pub(crate) fn execute_script(
    _python_path: &str,
    _script: &str,
    _cwd: &std::path::Path,
    _max_output: usize,
    _timeout: Option<std::time::Duration>,
) -> PtcRunResult {
    PtcRunResult {
        output: Vec::new(),
        output_truncated: false,
        error: Some(PtcRunFailure {
            kind: PtcFailureKind::SandboxUnavailable,
            message: "native python is only available on ohos".to_string(),
        }),
    }
}

#[async_trait]
impl PtcRuntime for NativePythonPtcRuntime {
    fn kind(&self) -> PtcBackendKind {
        // 跑的是真正的 CPython（不是 WASI 沙箱），与 subprocess 后端同类。
        PtcBackendKind::SubprocessPython
    }

    fn resolve(&self, request: PtcRunRequest) -> anyhow::Result<PtcRunSpec> {
        resolve_timeout_and_cwd(&self.config, request)
    }

    async fn run(
        &self,
        spec: PtcRunSpec,
        dispatcher: Arc<dyn PtcBindingDispatcher>,
    ) -> anyhow::Result<PtcRunResult> {
        #[cfg(not(target_env = "ohos"))]
        {
            let _ = (&spec, &dispatcher);
            return Ok(PtcRunResult {
                output: Vec::new(),
                output_truncated: false,
                error: Some(PtcRunFailure {
                    kind: PtcFailureKind::SandboxUnavailable,
                    message: "native python is only available on ohos".to_string(),
                }),
            });
        }

        #[cfg(target_env = "ohos")]
        {
            use mink::runtime::ptc::drive_bootstrap;
            use std::os::fd::AsRawFd;
            use tokio::io::BufReader;

            // 内嵌解释器是进程级单例（sys.path / sys.stdout / cwd / 临时文件
            // 都是全局的）：同一时刻只允许一路执行。
            let _guard = PY_LOCK.lock().await;

            // 控制通道：bootstrap 接管其中一端，宿主在另一端跑内置协议
            // （工具调用、输出限额、超时收尾都在那里）。
            let (py_end, host_end) = std::os::unix::net::UnixStream::pair().map_err(|error| {
                anyhow::anyhow!("cannot create PTC control socketpair: {error}")
            })?;
            let py_fd = py_end.as_raw_fd();

            // 每次执行用独立文件名：同一工作区里两路会话（或上一次的残留）
            // 不能互相覆盖，也不能把旧错误当成本次失败。
            let token = format!(
                "{}-{}",
                std::process::id(),
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map(|elapsed| elapsed.as_nanos())
                    .unwrap_or(0)
            );
            let python_path = self.python_path.clone();
            let error_path = spec
                .cwd
                .join(format!("bootstrap-error-{token}.txt"))
                .display()
                .to_string();
            // bootstrap 源码落盘：它是独立文件（`from __future__` 必须在文件
            // 开头），不能缩进包进 try 块。
            let bootstrap_path = spec.cwd.join(format!(".mink-bootstrap-{token}.py"));
            if let Err(error) = std::fs::write(&bootstrap_path, mink::runtime::ptc::BOOTSTRAP_PY) {
                return Ok(PtcRunResult {
                    output: Vec::new(),
                    output_truncated: false,
                    error: Some(PtcRunFailure {
                        kind: PtcFailureKind::SandboxUnavailable,
                        message: format!("cannot write bootstrap: {error}"),
                    }),
                });
            }
            let bootstrap_path = bootstrap_path.display().to_string();
            // fd 模式下 bootstrap 不包装 stdout；它的输出由捕获文件回传。
            let capture_path = spec
                .cwd
                .join(format!("ptc-stdout-{token}.txt"))
                .display()
                .to_string();
            let capture_for_thread = capture_path.clone();
            // 看门狗用的截止时间：`drive_bootstrap` 只管协议层超时，管不住
            // 一个不再读写控制通道的紧循环。
            let timeout_for_thread = spec.timeout.as_secs_f64();
            let (done_tx, done_rx) = tokio::sync::oneshot::channel();
            std::thread::Builder::new()
                .stack_size(8 * 1024 * 1024)
                .spawn(move || {
                    // 线程持有 py_end：bootstrap 用 `os.fdopen` 接管同一个 fd，
                    // 这里保持它存活到脚本结束。
                    let _keep = py_end;
                    let _ = done_tx.send(run_bootstrap(
                        &python_path,
                        &bootstrap_path,
                        &error_path,
                        &capture_for_thread,
                        py_fd,
                        timeout_for_thread,
                    ));
                })
                .map_err(|error| anyhow::anyhow!("cannot start python thread: {error}"))?;

            // tokio 要求 from_std 的 fd 已是非阻塞模式；pair() 返回的是阻塞 fd，
            // 不转换的话宿主端会在 from_std 处失败并关闭，Python 写 ready 时
            // 得到 BrokenPipeError。
            host_end.set_nonblocking(true).map_err(|error| {
                anyhow::anyhow!("cannot set control socket non-blocking: {error}")
            })?;
            let host = tokio::net::UnixStream::from_std(host_end)
                .map_err(|error| anyhow::anyhow!("cannot wrap PTC control socket: {error}"))?;
            let (read_half, write_half) = host.into_split();
            let mut result = drive_bootstrap(
                &self.config,
                &spec,
                &dispatcher,
                BufReader::new(read_half),
                write_half,
            )
            .await;

            // fd 模式下 bootstrap 不包装 stdout，程序输出在捕获文件里；
            // 把它作为首块输出并回结果。
            if let Ok(text) = std::fs::read_to_string(&capture_path)
                && !text.trim().is_empty()
            {
                result
                    .output
                    .insert(0, mink::runtime::ptc::PtcOutputItem::Text(text));
            }
            let _ = std::fs::remove_file(&capture_path);

            // bootstrap 写完终帧就退出；给它一点收尾时间。
            if let Ok(Ok(Err(error))) =
                tokio::time::timeout(std::time::Duration::from_millis(500), done_rx).await
            {
                return Ok(PtcRunResult {
                    output: Vec::new(),
                    output_truncated: false,
                    error: Some(PtcRunFailure {
                        kind: PtcFailureKind::SandboxUnavailable,
                        message: error,
                    }),
                });
            }
            Ok(result)
        }
    }
}
