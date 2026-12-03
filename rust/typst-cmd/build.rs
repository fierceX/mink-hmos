//! 把 typst 编译器的实际版本编进 `--version` 输出。
//!
//! typst 没有导出 `VERSION` 常量，而从 `Cargo.toml` 抄一份到代码里迟早会漂移。
//! 这里直接读 workspace 的 `Cargo.lock`：升级 typst 之后版本号自动跟上。

use std::path::PathBuf;

fn main() {
    println!("cargo:rerun-if-changed=../Cargo.lock");
    let version = typst_version().unwrap_or_else(|| "unknown".to_string());
    println!("cargo:rustc-env=TYPST_COMPILER_VERSION={version}");
}

fn typst_version() -> Option<String> {
    let lock = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../Cargo.lock");
    let text = std::fs::read_to_string(lock).ok()?;

    let mut in_package = false;
    let mut is_typst = false;
    for line in text.lines().map(str::trim) {
        if line == "[[package]]" {
            in_package = true;
            is_typst = false;
            continue;
        }
        if !in_package {
            continue;
        }
        if let Some(name) = line.strip_prefix("name = ") {
            // 精确匹配 `"typst"`，别把 `"typst-layout"` 当成它。
            is_typst = name.trim() == "\"typst\"";
        } else if is_typst && let Some(version) = line.strip_prefix("version = ") {
            return Some(version.trim().trim_matches('"').to_string());
        }
    }
    None
}
