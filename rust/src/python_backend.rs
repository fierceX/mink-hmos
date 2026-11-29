//! 进程内嵌 CPython 实现 `Python` 工具的执行后端。
//!
//! 设备没有系统 `python3`，也不允许 `execve`；解释器是随包的
//! `libpython3.12.so`。工具层（`Python` 的名字、超时、输出整形）仍由
//! `mink-core` 负责，这里只替换"如何执行脚本"。

use anyhow::Result;
use mink::runtime::tools::{ProcessTermination, PythonBackend, PythonOutcome, PythonRequest};

use crate::native_py;

pub struct NativePythonBackend {
    /// `PYTHONPATH` 形式的路径列表（标准库 zip、三方包、C 扩展目录）。
    python_path: String,
}

impl NativePythonBackend {
    pub fn new(python_path: impl Into<String>) -> Self {
        Self {
            python_path: python_path.into(),
        }
    }
}

impl PythonBackend for NativePythonBackend {
    fn run(&self, request: PythonRequest<'_>) -> Result<PythonOutcome> {
        let cwd = request
            .cwd
            .map(std::path::Path::to_path_buf)
            .unwrap_or_else(|| std::path::PathBuf::from("."));
        // 复用同一套执行逻辑（GIL、WRAPPER、脚本落盘）。
        let result = native_py::execute_script(&self.python_path, request.script, &cwd, usize::MAX);
        let mut stdout = String::new();
        for item in &result.output {
            if let mink::runtime::ptc::PtcOutputItem::Text(text) = item {
                stdout.push_str(text);
            }
        }
        let stderr = result
            .error
            .as_ref()
            .map(|failure| failure.message.clone())
            .unwrap_or_default();
        let exit_code = if result.error.is_some() { 1 } else { 0 };
        Ok(PythonOutcome {
            stdout,
            stderr,
            exit_code: Some(exit_code),
            termination: ProcessTermination::Exited(exit_code),
        })
    }
}
