//! 鸿蒙 app 的嵌入式 mink 运行时（NAPI 边界）。
//!
//! 会话注册表与运行时来自 `mink-server` 的 `session` 模块（依赖时关闭了
//! `web-api`，不带 axum 与前端资产）。ArkTS 侧通过本模块导出的函数驱动
//! 多会话，并以回调接收已序列化的事件 JSON——不经过 HTTP 或 SSE。
//!
//! 线程模型：宿主进程里只有一个多线程 tokio 运行时。所有异步操作都用
//! `block_on` 在该运行时上推进，事件转发用 `spawn` 提交到同一运行时，因此
//! 会话层内部的 `tokio::spawn` 始终能看到反应器。

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use napi::bindgen_prelude::{Error, Result};
use napi_derive::napi;

mod iec;
mod native_py;
mod python_backend;
mod shell_backend;

use mink_server::session::registry::Registry;

static RUNTIME: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
static REGISTRY: OnceLock<Arc<Registry>> = OnceLock::new();
static HOME: OnceLock<PathBuf> = OnceLock::new();
static REQUEST_SEQ: AtomicU64 = AtomicU64::new(1);
/// 每个会话的事件缓冲。宿主用 `drain_events` 拉取，避免从 tokio 线程直接
/// 调用 JS 回调（鸿蒙上 `napi_call_function` 跨线程会崩溃）。
type EventQueue = Arc<Mutex<Vec<String>>>;
static EVENT_BUFFERS: OnceLock<Mutex<HashMap<String, EventQueue>>> = OnceLock::new();
const MAX_BUFFERED_EVENTS: usize = 512;

fn event_buffer(session_id: &str) -> EventQueue {
    let map = EVENT_BUFFERS.get_or_init(|| Mutex::new(HashMap::new()));
    let mut map = map.lock().unwrap_or_else(|e| e.into_inner());
    Arc::clone(
        map.entry(session_id.to_string())
            .or_insert_with(|| Arc::new(Mutex::new(Vec::new()))),
    )
}

fn rt() -> Result<&'static tokio::runtime::Runtime> {
    RUNTIME
        .get()
        .ok_or_else(|| Error::from_reason("mink runtime not initialised: call init() first"))
}

fn registry() -> Result<&'static Arc<Registry>> {
    REGISTRY
        .get()
        .ok_or_else(|| Error::from_reason("mink runtime not initialised: call init() first"))
}

/// 宿主启动时调用一次：`home` 是应用私有目录，会话落在
/// `<home>/.mink/projects/<project_key>/<session_id>`。
///
/// `python_stdlib_zip` 是宿主释放好的 `PYTHONPATH`（标准库 zip、三方包、
/// C 扩展目录，用 `:` 分隔）；缺省时 Python 与 PTC 保持关闭。
#[napi]
pub fn init(
    home: String,
    model: String,
    max_running: u32,
    python_stdlib_zip: Option<String>,
    iec_socket: Option<String>,
) -> Result<()> {
    if REGISTRY.get().is_some() {
        return Ok(());
    }
    let stdlib_zip = python_stdlib_zip.filter(|path| !path.trim().is_empty());
    // SAFETY: init() 在宿主启动阶段调用，此时没有其它线程读取环境变量。
    unsafe {
        // 原生 CPython：解释器是随包签名的 .so，运行时目录由宿主解压后传入。
        std::env::set_var("MINK_PTC_BACKEND", "native_python");
        std::env::set_var(
            "MINK_PTC_MODE",
            if stdlib_zip.is_some() { "tool" } else { "off" },
        );
        if let Some(path) = &stdlib_zip {
            std::env::set_var("MINK_NATIVE_PYTHON_STDLIB", path);
        }
        // 用户级配置：`load_user_layer` 读 `$MINK_HOME/.minkrc`（或 `$HOME`）。
        // 不设的话每个新工作区都必须自带一份 `.minkrc`，否则连 api_key 都
        // 找不到。宿主把随包配置写到这个目录，新工作区自动继承。
        let config_home = PathBuf::from(&home).join("home");
        let _ = std::fs::create_dir_all(&config_home);
        std::env::set_var("MINK_HOME", &config_home);
        std::env::set_var("HOME", &config_home);
        // 手机端没有本机 shell，也不做 Goal：固定工具面，免得桌面配置里的
        // 开放工具集在设备上暴露一个永远跑不起来的工具。
        let mut tools = vec![
            "Read",
            "Write",
            "Edit",
            "Grep",
            "Glob",
            "TodoRead",
            "TodoWrite",
            "TodoAdvance",
            "PlanDraft",
            "PlanConfirm",
            "PlanClear",
        ];
        if stdlib_zip.is_some() {
            tools.push("RunCode");
            // `Python` 工具：执行后端由 `with_python_backend` 注入。
            tools.push("Python");
        }
        // 网页搜索/读取：走 DeepSeek 的 `/v1/tools/` 端点（`[web] client = true`
        // 才会在工具面里暴露；关闭时 surface 会自动隐藏）。
        tools.push("WebSearch");
        tools.push("WebFetch");
        // 手机端没有本机 bash，但 IEC 执行核提供了真正的 shell；
        // 执行后端由 `with_shell_backend` 注入，工具名仍是 `Bash`。
        if iec_socket
            .as_deref()
            .is_some_and(|path| !path.trim().is_empty())
        {
            tools.push("Bash");
        }
        std::env::set_var("MINK_ENABLED_TOOLS", tools.join(","));
    }
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .map_err(|error| Error::from_reason(format!("cannot start tokio runtime: {error}")))?;
    let _ = HOME.set(PathBuf::from(&home));
    // 加载用户级配置（`MINK_HOME` 已在上面指向宿主写入的目录），
    // 这样新建工作区不用各自带一份 `.minkrc`。
    // 用户层配置读不出来时不要静默回退默认工具集（那会放开用户收紧过的
    // 限制）：把错误交给宿主，由 ArkTS 决定提示还是重置配置。
    let mut registry =
        Registry::new_with_user_layer(PathBuf::from(home), model, max_running as usize).map_err(
            |error| Error::from_reason(format!("cannot load user configuration: {error}")),
        )?;
    // 图片输入默认关闭；直接注入用户层，不依赖环境变量解析（`Registry::new`
    // 用的是 `AgentConfig::default()`，不会去读进程环境）。
    //
    // `vision_models` 决定哪些模型被声明为 image-capable；不列出来的时候
    // 即使 `image_input` 是 `OpenAiChatImageUrl`，`limits()` 也会返回 `None`。
    // 当前端点是视觉模型，所以把已知的模型名都列上。
    let layer = mink_server::session::agent_config::AgentConfig {
        vision_models: Some(vec![
            "deepseek-flash".to_string(),
            "deepseek-v4-flash".to_string(),
            "deepseek-v4-pro".to_string(),
            "deepseek-v4-flash-vision-exp".to_string(),
        ]),
        ..Default::default()
    };
    registry = registry.with_agent_layer(layer);
    // 图片输入默认关闭（`Config.image_input` 为 `None`）；显式注入胜过
    // 配置文件与环境变量，否则上传图片 400、`Read` 也不会读图。
    registry = registry.with_image_input(mink::runtime::ImageInputCapability::OpenAiChatImageUrl(
        Default::default(),
    ));
    if let Some(socket) = iec_socket.filter(|path| !path.trim().is_empty()) {
        // 设备禁止 execve，`Bash` 由 IEC 执行核在 fork 的子进程里 dlopen
        // 命令 `.so` 跑；这里只把执行后端换成 IEC。
        let client = iec::IecClient::new(socket);
        registry =
            registry.with_shell_backend(Arc::new(shell_backend::IecShellBackend::new(client)));
    }
    if let Some(path) = &stdlib_zip {
        // `Python` 工具：进程内嵌 CPython，直接执行脚本。
        registry = registry.with_python_backend(Arc::new(
            python_backend::NativePythonBackend::new(path.clone()),
        ));
        // PTC 的 RunCode：同一解释器，协议另接（bootstrap.py 控制通道）。
        let config = mink::runtime::ptc::PtcConfig::default();
        registry = registry.with_ptc_runtime(Arc::new(native_py::NativePythonPtcRuntime::new(
            config,
            path.clone(),
        )));
    }
    let _ = RUNTIME.set(runtime);
    let _ = REGISTRY.set(Arc::new(registry));
    Ok(())
}

/// 解析默认工作区根：原生应用设置里的 `workspace_root`，否则沙箱内 `workspace`。
///
/// 设置文件由 ArkTS 的应用设置页写入（`<home>/home/app-settings.json`）。
/// 指定的目录不可建时静默回落，避免一个坏配置让 app 起不来。
fn default_workspace(home: &Path) -> PathBuf {
    let settings = home.join("home").join("app-settings.json");
    if let Ok(text) = std::fs::read_to_string(&settings)
        && let Ok(value) = serde_json::from_str::<serde_json::Value>(&text)
        && let Some(root) = value.get("workspace_root").and_then(|v| v.as_str())
        && !root.trim().is_empty()
    {
        let path = PathBuf::from(root);
        if std::fs::create_dir_all(&path).is_ok() {
            return path;
        }
    }
    home.join("workspace")
}

/// 启动 loopback HTTP 服务（REST + SSE + 嵌入的 Web UI），返回监听端口。
///
/// 前端由 ArkWeb 加载 `http://127.0.0.1:<port>`。只绑回环地址；会话仍是本
/// 进程里同一个 [`Registry`]，HTTP 与 NAPI 两个入口共享状态。
#[napi]
pub fn start_server() -> Result<u32> {
    use axum::handler::HandlerWithoutStateExt;

    let registry = Arc::clone(registry()?);
    let home = HOME
        .get()
        .cloned()
        .ok_or_else(|| Error::from_reason("mink home not initialised: call init() first"))?;
    // HTTP 与 NAPI 共用同一个工作区根，否则两边会派生出不同的 project_key。
    // 根目录可由原生应用设置页指定（例如公共下载目录）。
    let workspace = default_workspace(&home);
    std::fs::create_dir_all(&workspace)
        .map_err(|error| Error::from_reason(format!("cannot create workspace: {error}")))?;
    let state = Arc::new(mink_server::api::ApiState {
        registry,
        cwd: workspace,
        shutdown: tokio::sync::watch::channel(false).0,
    });
    let app = mink_server::api::api_routes(state)
        .fallback_service(mink_server::web_assets::embedded_serve.into_service());

    let runtime = rt()?;
    // 端口 0 由内核分配，避免与设备上其他服务冲突。
    let listener = runtime
        .block_on(async { tokio::net::TcpListener::bind("127.0.0.1:0").await })
        .map_err(|error| Error::from_reason(format!("cannot bind loopback: {error}")))?;
    let port = listener
        .local_addr()
        .map_err(|error| Error::from_reason(format!("cannot read local addr: {error}")))?
        .port();
    runtime.spawn(async move {
        if let Err(error) = axum::serve(listener, app).await {
            eprintln!("[mink-mobile] http server stopped: {error}");
        }
    });
    Ok(port as u32)
}

/// 新建会话后返回的定位信息：`project_key` 是后续所有调用的工作区标识。
#[napi(object)]
pub struct SessionHandle {
    pub id: String,
    pub project_key: String,
    pub title: Option<String>,
}

#[napi]
pub fn create_session(name: String, cwd: String) -> Result<SessionHandle> {
    let summary = rt()?
        .block_on(registry()?.create(&name, Path::new(&cwd)))
        .map_err(|error| Error::from_reason(error.to_string()))?;
    Ok(SessionHandle {
        id: summary.id,
        project_key: summary.project_key,
        title: summary.title,
    })
}

#[napi]
pub fn open_session(id: String, project_key: String) -> Result<()> {
    rt()?
        .block_on(registry()?.open(&id, Some(&project_key)))
        .map_err(|error| Error::from_reason(error.to_string()))
}

#[napi]
pub fn close_session(id: String, project_key: String) -> Result<()> {
    rt()?
        .block_on(registry()?.close(&id, Some(&project_key)))
        .map_err(|error| Error::from_reason(error.to_string()))
}

/// 投递一条人类输入。`request_id` 由本层生成，保证重放不重复入队。
#[napi]
pub fn submit_turn(session_id: String, project_key: String, text: String) -> Result<()> {
    let text = text.trim().to_string();
    if text.is_empty() {
        return Err(Error::from_reason("input must not be empty"));
    }
    let input = mink::runtime::HumanInput {
        request_id: next_request_id(),
        text,
        target_turn_id: None,
        attachment_ids: Vec::new(),
    };
    // `submit` 内部会 `tokio::spawn` 驱动 turn。ArkTS 主线程没有 tokio
    // 上下文，直接调用会 panic；enter() 只设置线程上下文，不阻塞。
    let runtime = rt()?;
    let _guard = runtime.enter();
    registry()?
        .submit_input(&session_id, Some(&project_key), input, None)
        .map_err(|error| Error::from_reason(error.to_string()))?;
    Ok(())
}

#[napi]
pub fn interrupt(session_id: String, project_key: String) -> Result<()> {
    let runtime = rt()?;
    let _guard = runtime.enter();
    registry()?
        .interrupt(&session_id, Some(&project_key))
        .map_err(|error| Error::from_reason(error.to_string()))
}

/// 开始缓存会话事件。事件在 native 侧排队，宿主通过 `drain_events` 拉取。
#[napi]
pub fn subscribe_events(session_id: String, project_key: String) -> Result<()> {
    let runtime = registry()?
        .active_runtime(&session_id, Some(&project_key))
        .map_err(|error| Error::from_reason(error.to_string()))?
        .ok_or_else(|| Error::from_reason(format!("session {session_id} is not open")))?;
    let mut receiver = runtime.event_receiver();
    let buffer = event_buffer(&session_id);
    rt()?.spawn(async move {
        loop {
            match receiver.recv().await {
                Ok(event) => {
                    let mut queue = buffer.lock().unwrap_or_else(|e| e.into_inner());
                    if queue.len() >= MAX_BUFFERED_EVENTS {
                        queue.remove(0);
                    }
                    queue.push(event.payload.to_string());
                }
                // 慢消费者丢帧后继续跟随，不终止订阅。
                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
            }
        }
    });
    Ok(())
}

/// 取走并清空已缓存的事件（按产生顺序）。宿主用定时器拉取。
#[napi]
pub fn drain_events(session_id: String) -> Vec<String> {
    let buffer = event_buffer(&session_id);
    let mut queue = buffer.lock().unwrap_or_else(|e| e.into_inner());
    std::mem::take(&mut *queue)
}

/// 库版本，供宿主在设置页展示。
#[napi]
pub fn version() -> String {
    env!("CARGO_PKG_VERSION").to_string()
}

/// 原生 CPython：解释器编成随包签名的 `.so`，在应用进程内直接跑。
///
/// 不需要 JIT、不需要可执行页、也不需要 `execve`——这是受限平台上最直接
/// 的 Python 形态。`stdlib_zip` 指向 CPython 标准库 zip（zipimport）。
#[napi]
#[cfg(target_env = "ohos")]
pub fn probe_native_python(stdlib_zip: String) -> Result<String> {
    native_py::interpreter_version(&stdlib_zip)
        .map_err(|error| Error::from_reason(error.to_string()))
}

/// 非 ohos 目标（桌面 `--all-features` 检查）没有可链接的解释器。
#[napi]
#[cfg(not(target_env = "ohos"))]
pub fn probe_native_python(_stdlib_zip: String) -> Result<String> {
    Ok("native python is only available on ohos".to_string())
}

fn next_request_id() -> String {
    let seq = REQUEST_SEQ.fetch_add(1, Ordering::Relaxed);
    let millis = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_millis())
        .unwrap_or(0);
    format!("mobile-{millis}-{seq}")
}

/// 鸿蒙的 native 模块注册走 `napi_module_register` + `napi_module`，而
/// napi-rs 生成的是 Node 风格的 `napi_register_module_v1`。少了这一层桥接，
/// `.so` 能被 `dlopen` 成功，但 ArkTS 侧的模块对象是空的。
mod ohos_register {
    use napi::sys;

    unsafe extern "C" {
        fn napi_register_module_v1(env: sys::napi_env, exports: sys::napi_value)
        -> sys::napi_value;
    }

    unsafe extern "C" fn register_func(
        env: sys::napi_env,
        exports: sys::napi_value,
    ) -> sys::napi_value {
        unsafe { napi_register_module_v1(env, exports) }
    }

    static mut MODULE: sys::napi_module = sys::napi_module {
        nm_version: 1,
        nm_flags: 0,
        nm_filename: std::ptr::null(),
        nm_register_func: Some(register_func),
        // ArkTS 侧 `import ... from 'libmink_mobile.so'` 对应的模块名：
        // 去掉 `lib` 前缀与 `.so` 后缀。
        nm_modname: c"mink_mobile".as_ptr(),
        nm_priv: std::ptr::null_mut(),
        reserved: [std::ptr::null_mut(); 4],
    };

    #[ctor::ctor]
    fn register() {
        unsafe {
            sys::napi_module_register(&raw mut MODULE);
        }
    }
}
