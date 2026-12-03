//! 通过 IEC 执行核实现 `Bash` 后端。
//!
//! 设备禁止 `execve`（IEC 自报 `caps.exec = 0`），本机没有可用 shell。
//! IEC 能 `fork` 并在子进程里 `dlopen` 随包签名的命令 `.so`（mksh / toybox），
//! 所以这里只把 `Bash` 的执行动作转给它——工具名、超时、输出整形仍由
//! `mink-core` 的 `Bash` 工具负责。

use anyhow::{Result, anyhow};
use mink::runtime::tools::{ProcessTermination, ShellBackend, ShellOutcome, ShellRequest};

use crate::iec::IecClient;

/// IEC fake root 的 home：请求没给 cwd 时的默认起点。
const IEC_DEFAULT_HOME: &str = "/data/storage/el2/base/files/home";
/// 单次输出上限（字节）：与 `Bash` 工具的结果预算同量级。
const MAX_OUTPUT_BYTES: usize = 256 * 1024;

pub struct IecShellBackend {
    client: std::sync::Arc<IecClient>,
}

impl IecShellBackend {
    pub fn new(client: std::sync::Arc<IecClient>) -> Self {
        Self { client }
    }
}

impl ShellBackend for IecShellBackend {
    fn run(&self, request: ShellRequest<'_>) -> Result<ShellOutcome> {
        let cwd = request
            .cwd
            .map(|path| path.display().to_string())
            .unwrap_or_else(|| IEC_DEFAULT_HOME.to_string());
        let outcome = self
            .client
            .run(request.command, &cwd, MAX_OUTPUT_BYTES, request.timeout)
            .map_err(|error| anyhow!("IEC exec failed: {error}"))?;

        let mut output = outcome.output;
        if outcome.truncated {
            output.push_str("\n[... output truncated ...]");
        }
        Ok(ShellOutcome {
            output,
            exit_code: Some(outcome.exit_code),
            termination: ProcessTermination::Exited(outcome.exit_code),
        })
    }
}
