//! `Python` 工具的执行后端：走 shell 里那条 `python3`（IEC 命令 `.so`）。
//!
//! 设备没有系统 `python3`，也不允许 `execve`；解释器是随包的
//! `libpython3.12.so`，由 `native/pycmd.c` 编成的 `libpycli.so` 在 fork 出的
//! 子进程里按普通 CLI 起起来。工具层（`Python` 的名字、超时、输出整形）仍由
//! `mink-core` 负责，这里只替换"如何执行脚本"。
//!
//! 与桌面端 `ProcessPythonBackend` 完全同构：`python3 -B -W ignore -c <script>`
//! —— 每次调用一个全新进程，`sys.modules` / `os.environ` / cwd / fd 都是干净的，
//! 脚本崩溃或 `os._exit()` 也只带走子进程。

use std::sync::Arc;

use anyhow::Result;
use mink::runtime::tools::{ProcessTermination, PythonBackend, PythonOutcome, PythonRequest};

use crate::iec::IecClient;

/// 单条流的上限：死循环打印不能把 app 的内存打爆。
const MAX_OUTPUT: usize = 4 * 1024 * 1024;

pub struct NativePythonBackend {
    client: Arc<IecClient>,
}

impl NativePythonBackend {
    pub fn new(client: Arc<IecClient>) -> Self {
        Self { client }
    }
}

impl PythonBackend for NativePythonBackend {
    fn run(&self, request: PythonRequest<'_>) -> Result<PythonOutcome> {
        let cwd = request
            .cwd
            .map(std::path::Path::to_path_buf)
            .unwrap_or_else(|| std::path::PathBuf::from("."));
        // 与 `ProcessPythonBackend` 同一个命令行：`-B` 不写 .pyc，`-W ignore`
        // 压掉警告，脚本走 `-c`（不过 shell，没有引号/转义问题）。
        let argv: Vec<String> = ["python3", "-B", "-W", "ignore", "-c", request.script]
            .into_iter()
            .map(str::to_string)
            .collect();

        // 首装时运行时可能还在解压：等 `.ready` 出现再起进程。
        crate::wait_python_ready(std::time::Duration::from_secs(15));
        let outcome = self
            .client
            .run_argv(&argv, &cwd.to_string_lossy(), MAX_OUTPUT, request.timeout)
            .map_err(|error| anyhow::anyhow!("failed to start python3: {error}"))?;

        let mut stdout = outcome.stdout;
        let mut stderr = outcome.stderr;
        if outcome.timed_out {
            if !stdout.is_empty() && !stdout.ends_with('\n') {
                stdout.push('\n');
            }
            stdout.push_str(&format!(
                "[... truncated, Python script timed out after {} seconds ...]",
                request.timeout.as_secs()
            ));
        }
        if outcome.truncated {
            if !stderr.is_empty() && !stderr.ends_with('\n') {
                stderr.push('\n');
            }
            stderr.push_str("[... output truncated ...]");
        }

        let exit_code = outcome.exit_code;
        let termination = if outcome.timed_out {
            ProcessTermination::TimedOut
        } else if exit_code > 128 {
            ProcessTermination::Signaled(exit_code - 128)
        } else {
            ProcessTermination::Exited(exit_code)
        };
        Ok(PythonOutcome {
            stdout,
            stderr,
            exit_code: Some(exit_code),
            termination,
        })
    }
}
