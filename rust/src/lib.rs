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
/// 当前 HTTP 服务的端口与任务句柄；重启时先关闭设备监听，再同端口重绑。
type ServerSlot = (
    u16,
    tokio::sync::watch::Sender<bool>,
    tokio::task::JoinHandle<()>,
    mink_server::peer::PeerShutdown,
);
static SERVER: OnceLock<std::sync::Mutex<Option<ServerSlot>>> = OnceLock::new();
static PORT: std::sync::atomic::AtomicU16 = std::sync::atomic::AtomicU16::new(0);
static HOME: OnceLock<PathBuf> = OnceLock::new();
/// IEC socket：`probe_native_python` 用它跑 `python3 -V`（不再链进程内解释器）。
static IEC_SOCKET: OnceLock<String> = OnceLock::new();
/// 首次安装时 Python 运行时还在后台解压（147MB，可能几秒）。`Python` /
/// `RunCode` 直接起 `python3` 会撞到还没解完的 `extras/` 或 `fonts/`，
/// 所以在执行前等 `<home>/python-runtime/.ready` 出现。
pub(crate) fn wait_python_ready(budget: std::time::Duration) {
    let Some(home) = HOME.get() else {
        return;
    };
    let marker = home.join("python-runtime").join(".ready");
    let start = std::time::Instant::now();
    while !marker.exists() {
        if start.elapsed() >= budget {
            eprintln!("[mink-mobile] python runtime not ready after {budget:?}");
            return;
        }
        std::thread::sleep(std::time::Duration::from_millis(100));
    }
}

/// 同上，异步版：PTC 的 RunCode 跑在 tokio 上，不能阻塞工作线程。
pub(crate) async fn wait_python_ready_async(budget: std::time::Duration) {
    let Some(home) = HOME.get() else {
        return;
    };
    let marker = home.join("python-runtime").join(".ready");
    let start = std::time::Instant::now();
    while !marker.exists() {
        if start.elapsed() >= budget {
            eprintln!("[mink-mobile] python runtime not ready after {budget:?}");
            return;
        }
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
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

/// 取当前 Registry；`restart_server` 会整体替换它，所以后台清扫任务每 tick
/// 都要重取，不能在 spawn 时捕获一份。单独一个名字：`init()` 里那个局部
/// `registry` 绑定会遮住同名的 `registry()` 函数。
fn current_registry() -> Option<Arc<Registry>> {
    REGISTRY
        .get()
        .map(|cell| cell.lock().expect("registry lock").clone())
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
    device_name: Option<String>,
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
            // 没有 PYTHONHOME 时 CPython 会按 argv[0] 找 prefix，找不到就往
            // stderr 打 "Could not find platform independent libraries"——
            // 每次 `python3` 调用都会带上这两行噪声。
            // 指向 `<filesDir>/python`：那里由宿主从 `python-stdlib.tar` 解出
            // `lib/python3.12/`，与参考项目 `build_python.sh` 的布局一致。
            std::env::set_var("PYTHONHOME", PathBuf::from(&home).join("python"));
        }
        // 用户级配置：`load_user_layer` 读 `$MINK_HOME/.minkrc`（或 `$HOME`）。
        // 不设的话每个新工作区都必须自带一份 `.minkrc`，否则连 api_key 都
        // 找不到。宿主把随包配置写到这个目录，新工作区自动继承。
        let config_home = PathBuf::from(&home).join("home");
        let _ = std::fs::create_dir_all(&config_home);
        std::env::set_var("MINK_HOME", &config_home);
        std::env::set_var("HOME", &config_home);
        // 随包字体目录：IEC 的 `typst` 命令与 Python 的 guncat_fonts 共用。
        // 子进程继承进程环境，所以在这里设一次，`Bash` 里的 typst 就能直接
        // 找到字体（不用模型每次传 `--font-path`）。
        std::env::set_var(
            "MINK_FONTS_DIR",
            PathBuf::from(&home).join("python-runtime").join("fonts"),
        );
        if let Some(name) = device_name
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            std::env::set_var("MINK_DEVICE_NAME", name);
        }
        // 手机端没有本机 shell，也不做 Goal：固定工具面，免得桌面配置里的
        // 开放工具集在设备上暴露一个永远跑不起来的工具。
        let has_iec = iec_socket
            .as_deref()
            .is_some_and(|path| !path.trim().is_empty());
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
            "SubAgent",
            // 模型触发的上下文投影。curator 是进程内的 `SubAgentExecutor`，
            // 只用 `Read`/`Grep` 读 `session://current*`，不需要 execve，
            // 设备上本来就能跑。
            "SelectProjection",
        ];
        if stdlib_zip.is_some() && has_iec {
            // `Python` 与 `RunCode` 都是 shell 里的 `python3`（IEC 命令 `.so`）
            // 起的子进程：没有 IEC 就没有它们。
            tools.push("RunCode");
            tools.push("Python");
        }
        // 网页搜索/读取：走 DeepSeek 的 `/v1/tools/` 端点（`[web] client = true`
        // 才会在工具面里暴露；关闭时 surface 会自动隐藏）。
        tools.push("WebSearch");
        tools.push("WebFetch");
        // MCP 元工具不在这里判断：hub 是后台异步连的，静态猜"有没有配置"
        // 既会抢跑（连完之前建会话 → `unknown tool`），也漏掉"配置存在但
        // 一个 server 都没启用"的情况。`mink-server` 在装配 AgentOptions 时
        // 按 hub 的就绪状态动态增删（`registry/options.rs`）。
        // 手机端没有本机 bash，但 IEC 执行核提供了真正的 shell；
        // 执行后端由 `with_shell_backend` 注入，工具名仍是 `Bash`。
        if iec_socket
            .as_deref()
            .is_some_and(|path| !path.trim().is_empty())
        {
            tools.push("Bash");
        }
        std::env::set_var("MINK_ENABLED_TOOLS", tools.join(","));
        // `SelectProjection` 只在 `context_strategy = fork_curator` 下可用：
        // 白名单里显式选了它而策略不是 `fork_curator` 时，`mink-core` 的
        // surface 解析会直接 `bail!`，会话创建失败（`tools/surface.rs`）。
        // 环境变量在 `mink-server` 的 `apply_env_overrides` 里优先级最高
        // （user + project 合并之后才应用），所以钉住它就同时盖掉了
        // 工作区级 `.minkrc` 的 `strategy`，手机端策略恒为 `fork_curator`。
        //
        // ScopedChild（ephemeral 子会话）不受影响：它的白名单被
        // `opts.allowed_tools` 整体替换，不是这份宿主白名单；唯一调用方
        // （goal review）也不含 `SelectProjection`。
        std::env::set_var("MINK_CONTEXT_STRATEGY", "fork_curator");
    }
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .map_err(|error| Error::from_reason(format!("cannot start tokio runtime: {error}")))?;
    let _ = HOME.set(PathBuf::from(&home));
    if let Some(socket) = iec_socket.as_deref().filter(|path| !path.trim().is_empty()) {
        let _ = IEC_SOCKET.set(socket.to_string());
    }
    let build_home = PathBuf::from(&home);
    let build_model = model.clone();
    let build_stdlib = stdlib_zip.clone();
    let build_iec = iec_socket.clone();
    let build = move || -> Result<Registry> {
        let home = build_home.clone();
        let model = build_model.clone();
        let stdlib_zip = build_stdlib.clone();
        let iec_socket = build_iec.clone();
        let mut registry = Registry::new_with_user_layer(home, model, max_running as usize)
            .map_err(|error| {
                Error::from_reason(format!("cannot load user configuration: {error}"))
            })?;
        let mut iec_client: Option<Arc<iec::IecClient>> = None;
        // 图片输入默认关闭；显式注入胜过配置文件与环境变量，否则上传图片 400、
        // `Read` 也不会读图。
        //
        // 视觉模型清单以 `[provider] vision_models`（`.minkrc`）为准：这里注入的
        // 是**默认值层**（`with_user_layer_overlay`）——文件声明了就文件胜出，
        // 没声明才用这份；而且每次保存配置触发的 reload 都会重放它，不会失效。
        registry =
            registry.with_user_layer_overlay(mink_server::session::agent_config::AgentConfig {
                vision_models: Some(default_vision_models()),
                ..Default::default()
            });
        // 图片输入不再由宿主钉死：能力由 `.minkrc` 的 `provider.image_input`
        // 决定，没写时看 `vision_models` 是否含当前模型（白名单默认值由
        // `with_user_layer_overlay` 注入）。设置页的「支持读图」开关就是写它。
        if let Some(socket) = iec_socket.filter(|path| !path.trim().is_empty()) {
            // 设备禁止 execve，`Bash` 由 IEC 执行核在 fork 的子进程里 dlopen
            // 命令 `.so` 跑；这里只把执行后端换成 IEC。
            iec_client = Some(Arc::new(iec::IecClient::new(socket)));
        }
        if let Some(client) = &iec_client {
            registry = registry.with_shell_backend(Arc::new(shell_backend::IecShellBackend::new(
                client.clone(),
            )));
        }
        if stdlib_zip.is_some()
            && let Some(client) = &iec_client
        {
            // `Python` 工具：与桌面端同构的 `python3 -B -W ignore -c`，
            // 每次一个干净的子进程。
            registry = registry.with_python_backend(Arc::new(
                python_backend::NativePythonBackend::new(client.clone()),
            ));
            // PTC 的 RunCode：同一个 `python3`，控制通道走 fd 3。
            let config = mink::runtime::ptc::PtcConfig::default();
            registry = registry.with_ptc_runtime(Arc::new(native_py::NativePythonPtcRuntime::new(
                config,
                client.clone(),
            )));
        }
        Ok(registry)
    };
    let registry = Arc::new(build()?);
    let _ = BUILD.set(Box::new(build));
    let _ = RUNTIME.set(runtime);
    let _ = REGISTRY.set(std::sync::Mutex::new(registry.clone()));
    // MCP 连接不能阻塞冷启动：远端 HTTP 超时由后台任务自己收尾。
    if let Some(runtime) = RUNTIME.get() {
        let registry = registry.clone();
        runtime.spawn(async move {
            if let Err(error) = registry.init_mcp_from_user_layer().await {
                eprintln!("[mink-mobile] mcp init failed: {error}");
            }
        });
    }
    // 空闲/已关闭会话清扫，与 `mink-server` 的 idle reaper 同构。turn 超时
    // 被强制 `Closed` 的 runtime 否则永远留在 `active` 表里：占内存，
    // `GET /api/sessions/{id}` 也一直报 open。
    //
    // 每 tick 重新取当前 `REGISTRY`：`restart_server` 会整体替换它，
    // spawn 时捕获的 `Arc` 会变成再也没人用的孤儿。单独开一个块，避免上面
    // MCP 那个局部 `registry` 绑定遮住 `registry()` 函数。
    if let Some(runtime) = RUNTIME.get() {
        runtime.spawn(async move {
            let mut interval = tokio::time::interval(REAP_INTERVAL);
            loop {
                interval.tick().await;
                // 锁在语句结束时就释放，不跨 await。
                let Some(registry) = current_registry() else {
                    continue;
                };
                for (id, project) in registry.idle_session_ids(IDLE_CLOSE) {
                    if let Err(error) = registry.close(&id, Some(&project)).await {
                        eprintln!("[mink-mobile] idle close {id} failed: {error:#}");
                    }
                }
                for (id, project) in registry.closed_session_ids() {
                    if let Err(error) = registry.close(&id, Some(&project)).await {
                        eprintln!("[mink-mobile] closed-session reap {id} failed: {error:#}");
                    }
                }
            }
        });
    }
    Ok(())
}

/// 移动端默认的视觉模型清单（旧安装的配置里没有 `vision_models` 字段）。
///
/// 只留 `deepseek-flash` 一项：这是明确支持读图的模型。以前那份四项列表里
/// `deepseek-v4-pro` 之类的模型其实不一定支持视觉，带图请求会被 provider 拒掉；
/// 用户需要别的模型读图时，在设置页打开「支持读图」开关即可（写
/// `provider.image_input = "on"`，与模型无关）。
fn default_vision_models() -> Vec<String> {
    vec!["deepseek-flash".to_string()]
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
/// 首选固定端口：端口一变 origin 就变，ArkWeb 的 HTTP/代码缓存与前端
/// `localStorage`（草稿、主题）会一起作废。被占用时退回内核分配。
const PREFERRED_PORT: u16 = 18765;

/// 空闲会话自动关闭阈值：与 `mink-server` 的 `idle_close_secs` 默认值一致。
const IDLE_CLOSE: std::time::Duration = std::time::Duration::from_secs(1800);
/// 清扫周期：与 `mink-server` 的 idle reaper 一致。
const REAP_INTERVAL: std::time::Duration = std::time::Duration::from_secs(30);

/// 绑定固定端口，失败时短暂重试（重启时旧监听可能还没释放）。
fn bind_preferred(port: u16, attempts: u32) -> Option<std::net::TcpListener> {
    for attempt in 0..attempts {
        if let Ok(listener) = bind_loopback(port) {
            return Some(listener);
        }
        if attempt + 1 < attempts {
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
    }
    None
}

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
    let build = BUILD
        .get()
        .ok_or_else(|| Error::from_reason("mink runtime not initialised: call init() first"))?;
    eprintln!(
        "[mink-mobile] restarting server on port {}",
        PORT.load(std::sync::atomic::Ordering::SeqCst)
    );
    // 旧服务只**通知**关闭、不 await 也不 abort：`abort()` 之后等在
    // JoinHandle 上会让进程在设备上直接 SIGABRT（实测），而优雅关闭的信号
    // 足以让它在 SSE 结束后自行退出。句柄随之 drop（detach）即可。
    if let Some((_, shutdown, _handle, peer)) = SERVER
        .get_or_init(|| std::sync::Mutex::new(None))
        .lock()
        .expect("server lock")
        .take()
    {
        let _ = shutdown.send(true);
        rt()?.block_on(peer.close());
    }
    // 旧 Registry 的会话必须先关：会话写租约是 `<session_dir>/session.lock` 上的
    // 文件锁，旧 runtime 不释放的话，新 Registry 重新 open 会拿到 WouldBlock →
    // 409 "session is locked by another process"（web 侧直接把这句抛给用户）。
    // 旧服务只是被通知关闭、还挂着 SSE，不会自己关会话，所以这里显式
    // shutdown_all（顺带关掉 MCP hub）。
    if let (Ok(old), Some(runtime)) = (registry(), RUNTIME.get())
        && let Err(error) = runtime.block_on(async { old.shutdown_all().await })
    {
        eprintln!("[mink-mobile] shutdown old sessions failed: {error}");
    }
    // 端口保留：start_server 会带重试地重绑同一个端口，origin 不变，
    // WebView 的缓存与 localStorage 都能续用。
    let registry = Arc::new(build()?);
    *REGISTRY
        .get()
        .ok_or_else(|| Error::from_reason("mink runtime not initialised: call init() first"))?
        .lock()
        .expect("registry lock") = registry.clone();
    if let Some(runtime) = RUNTIME.get() {
        runtime.spawn(async move {
            let _ = registry.init_mcp_from_user_layer().await;
        });
    }
    start_server()
}

/// 热重载用户配置：重新读 `.minkrc`，只影响之后新建的会话。
///
/// 视觉模型默认值是注册在 Registry 里的 overlay，reload 会自动重放，
/// 这里不需要再手动合并一次。
#[napi]
pub fn reload_config() -> Result<()> {
    let registry = registry()?;
    registry
        .reload_user_layer()
        .map_err(|error| Error::from_reason(format!("reload config failed: {error}")))?;
    if let Some(runtime) = RUNTIME.get() {
        let registry = registry.clone();
        runtime.spawn(async move {
            if let Err(error) = registry.reload_mcp().await {
                eprintln!("[mink-mobile] mcp reload failed: {error}");
            }
        });
    }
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
    // Host/Origin 守卫：只允许 loopback 的 Host；非只读请求里，
    // `Sec-Fetch-Site: cross-site` 或对不上的 `Origin` 直接 403。
    //
    // 它挡的是**浏览器侧**的跨站 CSRF 与 DNS rebinding：同机的原生应用用普通
    // HTTP 客户端直连 `127.0.0.1:<port>`（不带 Origin / Sec-Fetch-Site）依然会
    // 被放行——本仓库的 `Workspaces.ets` 就是这么调的。要防同机应用扫端口，
    // 需要再加一层启动时随机生成的 token。
    let guard =
        Arc::new(mink_server::api::middleware::HostGuardConfig::from_bind_host("127.0.0.1", None));
    let runtime = rt()?;
    let requested = PORT.load(std::sync::atomic::Ordering::SeqCst);
    // 重启优先沿用原端口（origin 不变）；首次启动优先固定端口。
    let std_listener = if requested != 0 {
        bind_preferred(requested, 20).or_else(|| bind_preferred(PREFERRED_PORT, 1))
    } else {
        bind_preferred(PREFERRED_PORT, 1)
    };
    let listener = match std_listener {
        Some(std_listener) => {
            // `from_std` 必须在 runtime 上下文里调用（否则 panic: no reactor）。
            let _enter = runtime.enter();
            tokio::net::TcpListener::from_std(std_listener)
                .map_err(|error| Error::from_reason(format!("cannot adopt listener: {error}")))?
        }
        // 固定端口被占用：退回内核分配，功能和缓存都还能用，只是这次 origin 变了。
        None => runtime
            .block_on(async { tokio::net::TcpListener::bind("127.0.0.1:0").await })
            .map_err(|error| Error::from_reason(format!("cannot bind loopback: {error}")))?,
    };
    let port = listener
        .local_addr()
        .map_err(|error| Error::from_reason(format!("cannot read local addr: {error}")))?
        .port();
    let (routes, peer) = runtime.block_on(mink_server::peer::mount_managed(
        mink_server::api::api_routes(state.clone()),
        state,
        home.join("home"),
        port,
    ));
    let app = mink_server::api::middleware::apply_security_layer(
        routes.fallback_service(mink_server::web_assets::embedded_serve.into_service()),
        guard,
    )
    // REST JSON、历史分页与嵌入的 5 MB 前端包在链路上压缩。tower-http 的默认
    // predicate 已经把 SSE 排除在外——压缩缓冲会给每一帧加延迟。
    .layer(tower_http::compression::CompressionLayer::new());

    PORT.store(port, std::sync::atomic::Ordering::SeqCst);
    eprintln!("[mink-mobile] http server on 127.0.0.1:{port} (rebind={requested})");
    let handle = runtime.spawn(async move {
        if let Err(error) = axum::serve(listener, app)
            .with_graceful_shutdown(async move {
                let _ = shutdown_rx.changed().await;
            })
            .await
        {
            eprintln!("[mink-mobile] http server stopped: {error}");
        }
    });
    *SERVER
        .get_or_init(|| std::sync::Mutex::new(None))
        .lock()
        .expect("server lock") = Some((port, shutdown_tx, handle, peer));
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

/// 返回当前正在执行一轮的会话 ID 列表，供宿主切后台时初始化通知基线。
#[napi]
pub fn running_session_ids() -> Vec<String> {
    REGISTRY
        .get()
        .map(|cell| cell.lock().expect("registry lock").running_session_ids())
        .unwrap_or_default()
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

/// 随包 CPython 的版本：跑一次 shell 里的 `python3 -V`。
///
/// 解释器不再链进宿主进程（`Python` / `RunCode` 都走 `python3` 子进程），
/// 所以这里也走同一条路，避免为了一个版本号把整个解释器加载进 app。
#[napi]
#[cfg(target_env = "ohos")]
pub fn probe_native_python(_stdlib_zip: String) -> Result<String> {
    let socket = IEC_SOCKET
        .get()
        .cloned()
        .ok_or_else(|| Error::from_reason("IEC runtime not initialised"))?;
    let client = iec::IecClient::new(socket);
    let argv = vec!["python3".to_string(), "-V".to_string()];
    let outcome = client
        .run_argv(&argv, "/", 64 * 1024, std::time::Duration::from_secs(15))
        .map_err(|error| Error::from_reason(format!("cannot run python3: {error}")))?;
    if outcome.exit_code != 0 {
        return Err(Error::from_reason(format!(
            "python3 -V exited {}: {}",
            outcome.exit_code,
            outcome.stderr.trim()
        )));
    }
    Ok(outcome.stdout.trim().to_string())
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
