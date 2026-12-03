//! `RunCode`（PTC）的执行后端：与桌面端同构——起一个 `python3` 子进程跑
//! `bootstrap.py`，控制通道走 **stdio**（`MINK_PTC_STDIO_CTRL=1`）。
//!
//! 设备上不能 `execve`，所以"起进程"这一步交给 IEC：它 fork 后 dlopen
//! `libpycli.so`，后者在子进程里重新初始化 CPython 并按普通 CLI 运行。
//! 脚本、工具桥接、输出限额仍由 mink 的 `bootstrap.py` 负责，这里只做三件事：
//!
//! 1. 建 socketpair，把子进程那端的两个 dup 分别接到 fd 0 / fd 1；
//! 2. 用 `drive_bootstrap` 驱动协议（工具调用、输出帧都在那里）；
//! 3. 协议结束后收尸，并保证超时/崩溃不会留下进程。
//!
//! 为什么不用 `MINK_PTC_CTRL_FD=3`（桌面 subprocess 后端的做法）：IEC 的
//! exec 只接受 stdio 三个 fd，第 4 个 target 会被服务端拒绝（EINVAL）。
//! stdio 模式是 mink 里 WASI 后端同款，控制帧就是 stdin/stdout 上的 JSON 行。
//!
//! 这条路比"在宿主进程里跑解释器"简单，也更安全：每次运行都是干净的解释器，
//! 脚本里的 `os._exit()`、C 扩展段错误只带走子进程；超时直接 `SIGKILL`，
//! 不再需要 `sys.settrace` 那个每 256 行检查一次的钩子。

use std::sync::Arc;
use std::time::{Duration, Instant};

use async_trait::async_trait;
use mink::runtime::ptc::{
    PtcBackendKind, PtcBindingDispatcher, PtcConfig, PtcFailureKind, PtcRunFailure, PtcRunRequest,
    PtcRunResult, PtcRunSpec, PtcRuntime, resolve_timeout_and_cwd,
};

use crate::iec::IecClient;

pub struct NativePythonPtcRuntime {
    config: PtcConfig,
    client: Arc<IecClient>,
}

impl NativePythonPtcRuntime {
    pub fn new(config: PtcConfig, client: Arc<IecClient>) -> Self {
        Self { config, client }
    }
}

#[async_trait]
impl PtcRuntime for NativePythonPtcRuntime {
    fn kind(&self) -> PtcBackendKind {
        // 跑的是真正的 CPython（不是 WASI 沙箱），与桌面 subprocess 后端同类。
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
        use mink::runtime::ptc::drive_bootstrap;
        use tokio::io::BufReader;

        let failure = |kind: PtcFailureKind, message: String| PtcRunResult {
            output: Vec::new(),
            output_truncated: false,
            error: Some(PtcRunFailure { kind, message }),
        };

        // 控制通道：socketpair 的两份 dup 分别接 fd 0 / fd 1，bootstrap 在
        // stdio 模式下从 stdin 读请求帧、往 stdout 写结果帧。
        let (child_end, host_end) = std::os::unix::net::UnixStream::pair()
            .map_err(|error| anyhow::anyhow!("cannot create PTC control socketpair: {error}"))?;
        let child_in = child_end
            .try_clone()
            .map_err(|error| anyhow::anyhow!("cannot dup PTC control socket: {error}"))?;
        let child_out = child_end
            .try_clone()
            .map_err(|error| anyhow::anyhow!("cannot dup PTC control socket: {error}"))?;
        drop(child_end);

        let argv: Vec<String> = [
            "python3",
            "-B",
            "-W",
            "ignore",
            "-c",
            mink::runtime::ptc::BOOTSTRAP_PY,
        ]
        .into_iter()
        .map(str::to_string)
        .collect();
        let env = vec![
            "MINK_PTC_STDIO_CTRL=1".to_string(),
            "PYTHONUTF8=1".to_string(),
            "PYTHONDONTWRITEBYTECODE=1".to_string(),
        ];

        // 首装时运行时可能还在解压：等 `.ready` 出现再起进程。
        crate::wait_python_ready_async(std::time::Duration::from_secs(15)).await;
        let mut spawned = match self.client.spawn(
            &argv,
            &spec.cwd.to_string_lossy(),
            &env,
            Vec::new(),
            Some((child_in.into(), child_out.into())),
            spec.timeout,
        ) {
            Ok(spawned) => spawned,
            Err(error) => {
                return Ok(failure(
                    PtcFailureKind::SandboxUnavailable,
                    format!("cannot start python3: {error}"),
                ));
            }
        };

        // tokio 要求 from_std 的 fd 已是非阻塞模式。
        host_end
            .set_nonblocking(true)
            .map_err(|error| anyhow::anyhow!("cannot set control socket non-blocking: {error}"))?;
        let host = tokio::net::UnixStream::from_std(host_end)
            .map_err(|error| anyhow::anyhow!("cannot wrap PTC control socket: {error}"))?;
        let (read_half, write_half) = host.into_split();

        let result = drive_bootstrap(
            &self.config,
            &spec,
            &dispatcher,
            BufReader::new(read_half),
            write_half,
        )
        .await;

        // 收尸：bootstrap 写完 done 帧就自己退；不退（紧循环、卡在 C 扩展里）
        // 就杀。`wait` 是阻塞轮询，丢到 blocking 池里，别占 tokio worker。
        let client = self.client.clone();
        let deadline = Instant::now() + Duration::from_secs(2);
        let (_code, _out, stderr, _truncated) = tokio::task::spawn_blocking(move || {
            client.reap(&mut spawned, deadline, Duration::from_millis(200))
        })
        .await
        .unwrap_or((-1, Vec::new(), Vec::new(), false));

        // bootstrap 自身失败（语法/导入问题）只会把 traceback 打到 stderr：
        // 协议层给出的错误太泛，附上原文才能定位。
        if result.error.is_some() && !stderr.is_empty() {
            let text = String::from_utf8_lossy(&stderr).trim().to_string();
            if !text.is_empty() {
                let kind = result
                    .error
                    .as_ref()
                    .map(|error| error.kind)
                    .unwrap_or(PtcFailureKind::WorkerExit);
                return Ok(PtcRunResult {
                    output: result.output,
                    output_truncated: result.output_truncated,
                    error: Some(PtcRunFailure {
                        kind,
                        message: format!("{text}\n"),
                    }),
                });
            }
        }
        Ok(result)
    }
}
