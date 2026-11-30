//! 鸿蒙 app 的嵌入式 mink 运行时（NAPI 边界）。
//!
//! 会话注册表与运行时来自 `mink-server` 的 `session` 模块；`web-api`
//! feature 打开后，同一进程还对外提供 loopback HTTP 服务，供 ArkWeb 里的
//! Web 工作台使用。ArkTS 侧只负责初始化与取端口。
//!
//! 线程模型：宿主进程里只有一个多线程 tokio 运行时。所有异步操作都用
//! `block_on` 在该运行时上推进，因此会话层内部的 `tokio::spawn` 始终能
//! 看到反应器。

use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};

use napi::bindgen_prelude::{Error, Result};
use napi_derive::napi;

mod iec;
mod native_py;
mod python_backend;
mod shell_backend;

use mink_server::session::registry::Registry;

static RUNTIME: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
static REGISTRY: OnceLock<std::sync::Mutex<Arc<Registry>>> = OnceLock::new();
/// 重建 Registry 的闭包：restart_server 用它重新读取 `.minkrc`。
static BUILD: OnceLock<Box<dyn Fn() -> Result<Registry> + Send + Sync>> = OnceLock::new();
/// 当前 HTTP 服务的端口与任务句柄；重启时先 abort 再同端口重绑。
static SERVER: OnceLock<std::sync::Mutex<Option<(u16, tokio::sync::watch::Sender<bool>, tokio::task::JoinHandle<()>)>>> = OnceLock::new();
static PORT: std::sync::atomic::AtomicU16 = std::sync::atomic::AtomicU16::new(0);
static HOME: OnceLock<PathBuf> = OnceLock::new();

/// 写入工作区日志，便于通过 hdc 读取重启过程（hilog 里看不到 Rust 侧）。
fn log_line(message: &str) {
    use std::io::Write;
    if let Some(home) = HOME.get() {
        let path = home.join("workspace").join("restart.log");
        if let Ok(mut file) = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
        {
            let _ = writeln!(file, "{message}");
        }
    }
}
fn rt() -> Result<&'static tokio::runtime::Runtime> {
    RUNTIME
        .get()
        .ok_or_else(|| Error::from_reason("mink runtime not initialised: call init() first"))
}

fn registry() -> Result<Arc<Registry>> {
    REGISTRY
        .get()
        .map(|cell| cell.lock().expect("registry lock").clone())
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
        // 设备默认 locale 可能是 C/POSIX，模型与工具提示会偶发英文。
        // 进程内固定为中文 UTF-8；Python 与 IEC fork 出的子进程都会继承。
        std::env::set_var("LANG", "zh_CN.UTF-8");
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
    let build_home = PathBuf::from(&home);
    let build_config_home = build_home.join("home");
    let build_model = model.clone();
    let build_stdlib = stdlib_zip.clone();
    let build_iec = iec_socket.clone();
    let build = move || -> Result<Registry> {
        let home = build_home.clone();
        let config_home = build_config_home.clone();
        let model = build_model.clone();
        let stdlib_zip = build_stdlib.clone();
        let iec_socket = build_iec.clone();
        let mut registry =
            Registry::new_with_user_layer(home, model, max_running as usize).map_err(
                |error| Error::from_reason(format!("cannot load user configuration: {error}")),
            )?;
    // 图片输入默认关闭；显式注入胜过配置文件与环境变量，否则上传图片 400、
    // `Read` 也不会读图。
    //
    // 视觉模型清单以 `[provider] vision_models`（`.minkrc`）为准：这里只在
    // **未声明**时补一份默认值，避免旧安装（播种过的配置里没有该字段）升级
    // 后图片能力意外失效；用户写了就原样生效。
    let vision_models = if configured_vision_models(&config_home).is_some() {
        None
    } else {
        Some(
            [
                "deepseek-flash",
                "deepseek-v4-flash",
                "deepseek-v4-pro",
                "deepseek-v4-flash-vision-exp",
            ]
            .iter()
            .map(|model| (*model).to_string())
            .collect::<Vec<_>>(),
        )
    };
    registry = registry.with_agent_layer(mink_server::session::agent_config::AgentConfig {
        vision_models,
        ..Default::default()
    });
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
        Ok(registry)
    };
    let registry = build()?;
    let _ = BUILD.set(Box::new(build));
    let _ = RUNTIME.set(runtime);
    let _ = REGISTRY.set(std::sync::Mutex::new(Arc::new(registry)));
    Ok(())
}

/// 用户层 `.minkrc` 里是否显式声明了 `[provider] vision_models`。
///
/// 返回 `Some` 表示用户已给出清单（可能为空，表示禁用图片），此时不得用
/// 默认值覆盖；解析失败交给 `Registry::new_with_user_layer` 报错，这里只
/// 负责"有没有"。
fn configured_vision_models(config_home: &Path) -> Option<Vec<String>> {
    let text = std::fs::read_to_string(config_home.join(".minkrc")).ok()?;
    mink::config_file::parse_config_file(&text)
        .ok()
        .and_then(|file| file.provider.vision_models)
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

/// 用 SO_REUSEADDR 绑定回环端口：重启时旧连接可能处于 TIME_WAIT，
/// 直接 bind 会 EADDRINUSE。
fn bind_loopback(port: u16) -> std::io::Result<std::net::TcpListener> {
    use std::os::fd::FromRawFd;
    unsafe {
        let fd = libc::socket(libc::AF_INET, libc::SOCK_STREAM, 0);
        if fd < 0 {
            return Err(std::io::Error::last_os_error());
        }
        let one: libc::c_int = 1;
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_REUSEADDR,
            (&raw const one).cast(),
            std::mem::size_of::<libc::c_int>() as libc::socklen_t,
        );
        let mut addr: libc::sockaddr_in = std::mem::zeroed();
        addr.sin_family = libc::AF_INET as libc::sa_family_t;
        addr.sin_port = port.to_be();
        addr.sin_addr = libc::in_addr {
            // s_addr 按网络字节序存放；小端设备上必须用 from_ne_bytes，
            // from_be_bytes 会变成 1.0.0.127。
            s_addr: u32::from_ne_bytes([127, 0, 0, 1]),
        };
        if libc::bind(
            fd,
            (&raw const addr).cast(),
            std::mem::size_of::<libc::sockaddr_in>() as libc::socklen_t,
        ) < 0
        {
            let error = std::io::Error::last_os_error();
            libc::close(fd);
            return Err(error);
        }
        if libc::listen(fd, 128) < 0 {
            let error = std::io::Error::last_os_error();
            libc::close(fd);
            return Err(error);
        }
        let listener = std::net::TcpListener::from_raw_fd(fd);
        listener.set_nonblocking(true)?;
        Ok(listener)
    }
}

/// 重启 loopback 服务：中断旧任务、重新读取 `.minkrc` 构建 Registry、同端口重绑。
#[napi]
pub fn restart_server() -> Result<u32> {
    log_line(&format!(
        "restart: begin, port={}",
        PORT.load(std::sync::atomic::Ordering::SeqCst)
    ));
    let build = BUILD
        .get()
        .ok_or_else(|| Error::from_reason("mink runtime not initialised: call init() first"))?;
    eprintln!(
        "[mink-mobile] restarting server on port {}",
        PORT.load(std::sync::atomic::Ordering::SeqCst)
    );
    if let Some((_, shutdown, handle)) = SERVER
        .get_or_init(|| std::sync::Mutex::new(None))
        .lock()
        .expect("server lock")
        .take()
    {
        let abort = handle.abort_handle();
        let _ = shutdown.send(true);
        let runtime = rt()?;
        // SSE 是长连接，优雅关闭会等它们自然结束；给 800ms 窗口后强制 abort，
        // 否则 NAPI 会一直阻塞在等待上。
        let _ = runtime.block_on(async {
            let _ = tokio::time::timeout(std::time::Duration::from_millis(800), handle).await;
        });
        abort.abort();
        let _ = runtime.block_on(tokio::time::sleep(std::time::Duration::from_millis(120)));
        log_line("restart: old server stopped");
    }
    let registry = build()?;
    *REGISTRY
        .get()
        .ok_or_else(|| Error::from_reason("mink runtime not initialised: call init() first"))?
        .lock()
        .expect("registry lock") = Arc::new(registry);
    start_server()
}

/// 热重载用户配置：重新读 `.minkrc`，只影响之后新建的会话。
#[napi]
pub fn reload_config() -> Result<()> {
    let registry = registry()?;
    registry
        .reload_user_layer()
        .map_err(|error| Error::from_reason(format!("reload config failed: {error}")))?;
    let config_home = HOME
        .get()
        .ok_or_else(|| Error::from_reason("mink home not initialised"))?
        .join("home");
    let vision_models = if configured_vision_models(&config_home).is_some() {
        None
    } else {
        Some(
            [
                "deepseek-flash",
                "deepseek-v4-flash",
                "deepseek-v4-pro",
                "deepseek-v4-flash-vision-exp",
            ]
            .iter()
            .map(|model| (*model).to_string())
            .collect::<Vec<_>>(),
        )
    };
    registry.merge_agent_layer(mink_server::session::agent_config::AgentConfig {
        vision_models,
        ..Default::default()
    });
    log_line("reload_config: done");
    Ok(())
}

/// 启动 loopback HTTP 服务（REST + SSE + 嵌入的 Web UI），返回监听端口。
///
/// 前端由 ArkWeb 加载 `http://127.0.0.1:<port>`。只绑回环地址；会话仍是本
/// 进程里同一个 [`Registry`]，HTTP 与 NAPI 两个入口共享状态。
#[napi]
pub fn start_server() -> Result<u32> {
    use axum::handler::HandlerWithoutStateExt;

    let registry = registry()?;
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
    let (shutdown_tx, mut shutdown_rx) = tokio::sync::watch::channel(false);
    let state = Arc::new(mink_server::api::ApiState {
        registry: state.registry.clone(),
        cwd: state.cwd.clone(),
        shutdown: shutdown_tx.clone(),
    });
    let app = mink_server::api::api_routes(state)
        .fallback_service(mink_server::web_assets::embedded_serve.into_service());

    let runtime = rt()?;
    let requested = PORT.load(std::sync::atomic::Ordering::SeqCst);
    let listener = if requested == 0 {
        // 首次启动：端口 0 由内核分配，避免与设备上其他服务冲突。
        runtime
            .block_on(async { tokio::net::TcpListener::bind("127.0.0.1:0").await })
            .map_err(|error| Error::from_reason(format!("cannot bind loopback: {error}")))?
    } else {
        // 重启：沿用原端口，WebView 不需要改 URL；重绑失败则退回新端口。
        match bind_loopback(requested) {
            Ok(std_listener) => tokio::net::TcpListener::from_std(std_listener)
                .map_err(|error| Error::from_reason(format!("cannot adopt listener: {error}")))?,
            Err(_) => runtime
                .block_on(async { tokio::net::TcpListener::bind("127.0.0.1:0").await })
                .map_err(|error| Error::from_reason(format!("cannot bind loopback: {error}")))?,
        }
    };
    let port = listener
        .local_addr()
        .map_err(|error| Error::from_reason(format!("cannot read local addr: {error}")))?
        .port();
    PORT.store(port, std::sync::atomic::Ordering::SeqCst);
    log_line(&format!("start_server: port={port} rebind={requested}"));
    eprintln!("[mink-mobile] http server on 127.0.0.1:{port} (rebind={requested})");
    let handle = runtime.spawn(async move {
        if let Err(error) = axum::serve(listener, app)
            .with_graceful_shutdown(async move { let _ = shutdown_rx.changed().await; })
            .await
        {
            eprintln!("[mink-mobile] http server stopped: {error}");
        }
    });
    *SERVER
        .get_or_init(|| std::sync::Mutex::new(None))
        .lock()
        .expect("server lock") = Some((port, shutdown_tx, handle));
    Ok(port as u32)
}

/// 是否有会话正在执行一轮。ArkTS 在切后台时据此决定是否申请长时任务：
/// 空转的后台保活既费电，也会被系统判为滥用。
#[napi]
pub fn has_running_sessions() -> bool {
    REGISTRY
        .get()
        .map(|cell| cell.lock().expect("registry lock").has_running_sessions())
        .unwrap_or(false)
}

/// 库版本，供宿主在设置页展示。
#[napi]
pub fn version() -> String {
    env!("CARGO_PKG_VERSION").to_string()
}

/// 校验一份 `.minkrc` 文本：空串表示通过，否则返回解析错误。
#[napi]
pub fn validate_config(text: String) -> String {
    match mink::config_file::parse_config_file(&text) {
        Ok(_) => String::new(),
        Err(error) => format!("{error:#}"),
    }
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
