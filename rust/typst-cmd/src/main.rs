//! 桌面入口：与设备上跑的是同一份实现。
//!
//! 设备上由 IEC `dlopen` 后调用 `iec_typst_main`；桌面开发时用这个 bin 直接调
//! `run`，可以 `cargo run -p typst-cmd -- compile doc.typ` 快速迭代，不必装机。

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    std::process::exit(typstcmd::run(&args));
}
