//! `typst` 命令：IEC 执行核里的一个命令 `.so`。
//!
//! 设备禁止 `execve`，命令由 IEC 在 `fork` 出的子进程里 `dlopen`，再按 launcher
//! 记的 arity 调用入口（arity = 2 → `int entry(int argc, char **argv)`）。所以
//! 这里没有 `fn main`：
//!
//! * 入口是 [`iec_typst_main`]，返回退出码而不是 `exit()`——进程是 IEC 的，
//!   收尾（管道、会话）要留给它；
//! * 必须自己 `catch_unwind`：`extern "C"` 上逃逸的 panic 在 Rust 2024 会直接
//!   abort，连一行错误都留不下。
//!
//! 只实现 `compile` / `fonts` / `version` 三个子命令。上游 CLI 的 `watch`、
//! `query`、包下载都不做：沙箱里没有 inotify 也不该联网装包。

use std::ffi::{CStr, c_char, c_int};
use std::num::NonZeroUsize;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::{Path, PathBuf};
use std::time::Instant;

use typst::diag::SourceDiagnostic;
use typst::layout::{PageRange, PageRanges};
use typst::syntax::{FileId, RootedPath, Source, VirtualPath, VirtualRoot};
use typst::{World, WorldExt};
use typst_layout::PagedDocument;
use typst_pdf::{PdfOptions, PdfStandard, PdfStandards, Timestamp};
use typst_render::RenderOptions;

mod world;

use world::{FontSet, TypstWorld};

const EXIT_OK: i32 = 0;
const EXIT_ERROR: i32 = 1;
const EXIT_USAGE: i32 = 2;
const EXIT_PANIC: i32 = 101;

/// 随包字体目录的兑底路径。真正生效的是宿主在 `init()` 里注入的
/// `MINK_FONTS_DIR`（应用 filesDir 因渠道/签名不同会变，写死的路径只当兑底）。
const DEVICE_FONT_DIR: &str = "/data/storage/el2/base/files/python-runtime/fonts";

const USAGE: &str = "\
Usage: typst <command> [options]

Commands:
  compile <file.typ>   Typeset a document into PDF or PNG
  fonts                List the fonts the command can see
  version              Print the version
  help                 Print this help

Run `typst compile --help` for the compile options.
";

const COMPILE_HELP: &str = "\
Usage: typst compile [options] <file.typ>

Options:
  -f, --format <pdf|png>   Output format (default: pdf)
  -o, --output <path>      Output path. For multi-page PNG, `{p}` is replaced
                           with the page number, otherwise `-<n>` is appended
      --ppi <number>       PNG resolution in pixels per inch (default: 144)
      --pages <ranges>     1-indexed page ranges, e.g. `1-3,5`, `2-`, `-2`
      --root <dir>         Root for includes and images (default: the input's dir)
      --font-path <dir>    Extra font directory (repeatable, comma separated)
      --pdf-standard <s>   PDF/A or PDF/UA conformance, e.g. `a-2b`, `ua-1`
  -h, --help               Print this help
";

// ---------------------------------------------------------------------------
// IEC 入口
// ---------------------------------------------------------------------------

/// IEC launcher 的入口（`writeSoLauncher(..., 'iec_typst_main', 2, 0)`）。
///
/// # Safety
///
/// `argv` 必须是 IEC 传进来的、`argc` 个以 NUL 结尾的字符串指针。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn iec_typst_main(argc: c_int, argv: *const *const c_char) -> c_int {
    // SAFETY: 由 IEC 的 exec 路径保证 argv 的形状；这里只读不改。
    let args = unsafe { collect_args(argc, argv) };
    match catch_unwind(AssertUnwindSafe(|| run(&args))) {
        Ok(code) => code,
        Err(payload) => {
            // 默认 hook 已经把 panic 信息打到 stderr 了；这里只补一句出处。
            eprintln!(
                "typst: internal error ({}), this is a bug",
                panic_message(&payload)
            );
            EXIT_PANIC
        }
    }
}

unsafe fn collect_args(argc: c_int, argv: *const *const c_char) -> Vec<String> {
    if argv.is_null() || argc <= 0 {
        return Vec::new();
    }
    let count = argc as usize;
    let mut args = Vec::with_capacity(count.saturating_sub(1));
    // argv[0] 是程序路径，与普通 CLI 一样跳过。
    for index in 1..count {
        // SAFETY: 调用方保证 argv 指向 count 个有效指针。
        let raw = unsafe { *argv.add(index) };
        if raw.is_null() {
            break;
        }
        // SAFETY: 每个指针都以 NUL 结尾（execve 的约定）。
        let text = unsafe { CStr::from_ptr(raw) };
        args.push(text.to_string_lossy().into_owned());
    }
    args
}

fn panic_message(payload: &Box<dyn std::any::Any + Send>) -> &str {
    if let Some(text) = payload.downcast_ref::<&str>() {
        text
    } else if let Some(text) = payload.downcast_ref::<String>() {
        text
    } else {
        "non-string panic"
    }
}

// ---------------------------------------------------------------------------
// 子命令分发
// ---------------------------------------------------------------------------

pub fn run(args: &[String]) -> i32 {
    let Some((command, rest)) = args.split_first() else {
        eprint!("{USAGE}");
        return EXIT_USAGE;
    };

    match command.as_str() {
        "compile" => {
            if wants_help(rest) {
                print!("{COMPILE_HELP}");
                return EXIT_OK;
            }
            compile(rest)
        }
        "fonts" => fonts(rest),
        "version" | "--version" | "-V" => {
            println!(
                "typst {} (mink-iec {})",
                env!("TYPST_COMPILER_VERSION"),
                env!("CARGO_PKG_VERSION")
            );
            EXIT_OK
        }
        "help" | "--help" | "-h" => {
            print!("{USAGE}");
            EXIT_OK
        }
        other => {
            eprintln!("typst: unknown command `{other}`");
            eprint!("{USAGE}");
            EXIT_USAGE
        }
    }
}

fn wants_help(args: &[String]) -> bool {
    args.iter().any(|arg| arg == "-h" || arg == "--help")
}

// ---------------------------------------------------------------------------
// compile
// ---------------------------------------------------------------------------

#[derive(Clone, Copy, PartialEq, Eq)]
enum Format {
    Pdf,
    Png,
}

struct CompileArgs {
    input: PathBuf,
    output: Option<PathBuf>,
    format: Format,
    ppi: f32,
    root: Option<PathBuf>,
    font_paths: Vec<PathBuf>,
    pages: Option<Vec<PageRange>>,
    standards: Vec<PdfStandard>,
}

impl CompileArgs {
    fn parse(args: &[String]) -> Result<Self, String> {
        let mut parsed = CompileArgs {
            input: PathBuf::new(),
            output: None,
            format: Format::Pdf,
            ppi: 144.0,
            root: None,
            font_paths: Vec::new(),
            pages: None,
            standards: Vec::new(),
        };
        let mut input: Option<PathBuf> = None;
        let mut positional_only = false;
        let mut index = 0;

        while index < args.len() {
            let raw = &args[index];
            if positional_only {
                set_input(&mut input, raw)?;
                index += 1;
                continue;
            }
            if raw == "--" {
                positional_only = true;
                index += 1;
                continue;
            }

            let (flag, inline) = split_flag(raw);
            match flag {
                "-f" | "--format" => {
                    let value = take_value(args, &mut index, inline, flag)?;
                    parsed.format = match value.as_str() {
                        "pdf" => Format::Pdf,
                        "png" => Format::Png,
                        other => return Err(format!("unsupported format `{other}` (pdf or png)")),
                    };
                }
                "-o" | "--output" => {
                    let value = take_value(args, &mut index, inline, flag)?;
                    parsed.output = Some(PathBuf::from(value));
                }
                "--ppi" => {
                    let value = take_value(args, &mut index, inline, flag)?;
                    let ppi: f32 = value
                        .parse()
                        .map_err(|_| format!("`--ppi` expects a number, got `{value}`"))?;
                    if !(1.0..=1200.0).contains(&ppi) {
                        return Err("`--ppi` must be between 1 and 1200".to_string());
                    }
                    parsed.ppi = ppi;
                }
                "--root" => {
                    let value = take_value(args, &mut index, inline, flag)?;
                    parsed.root = Some(PathBuf::from(value));
                }
                "--font-path" => {
                    let value = take_value(args, &mut index, inline, flag)?;
                    // 允许 `--font-path a,b`：模型经常把多个目录写成一行。
                    parsed.font_paths.extend(
                        value
                            .split(',')
                            .filter(|p| !p.is_empty())
                            .map(PathBuf::from),
                    );
                }
                "--pages" => {
                    let value = take_value(args, &mut index, inline, flag)?;
                    parsed.pages = Some(parse_pages(&value)?);
                }
                "--pdf-standard" => {
                    let value = take_value(args, &mut index, inline, flag)?;
                    for name in value.split(',').filter(|n| !n.is_empty()) {
                        let standard = pdf_standard(name)
                            .ok_or_else(|| format!("unknown PDF standard `{name}`"))?;
                        parsed.standards.push(standard);
                    }
                }
                _ if flag.starts_with('-') && flag != "-" => {
                    return Err(format!("unknown option `{flag}`"));
                }
                _ => set_input(&mut input, raw)?,
            }
            index += 1;
        }

        parsed.input = input.ok_or_else(|| "missing input file".to_string())?;
        Ok(parsed)
    }
}

fn set_input(slot: &mut Option<PathBuf>, raw: &str) -> Result<(), String> {
    if slot.is_some() {
        return Err(format!("unexpected extra argument `{raw}`"));
    }
    *slot = Some(PathBuf::from(raw));
    Ok(())
}

/// 支持 `--flag=value`；短选项（`-f pdf`）走下一个参数。
fn split_flag(raw: &str) -> (&str, Option<&str>) {
    if raw.starts_with("--")
        && let Some((flag, value)) = raw.split_once('=')
    {
        return (flag, Some(value));
    }
    (raw, None)
}

fn take_value(
    args: &[String],
    index: &mut usize,
    inline: Option<&str>,
    flag: &str,
) -> Result<String, String> {
    if let Some(value) = inline {
        return Ok(value.to_string());
    }
    *index += 1;
    args.get(*index)
        .cloned()
        .ok_or_else(|| format!("`{flag}` needs a value"))
}

fn compile(args: &[String]) -> i32 {
    let parsed = match CompileArgs::parse(args) {
        Ok(parsed) => parsed,
        Err(message) => {
            eprintln!("typst: {message}");
            eprint!("{COMPILE_HELP}");
            return EXIT_USAGE;
        }
    };

    let root = match parsed.root.clone() {
        Some(root) => root,
        None => parsed
            .input
            .parent()
            .filter(|parent| !parent.as_os_str().is_empty())
            .map(Path::to_path_buf)
            .unwrap_or_else(|| PathBuf::from(".")),
    };
    // 先把两个路径都规范化：`virtualize` 做的是**字面**前缀比较，`root=.` 配
    // `input=a.typ` 会被判成"不在根内"。
    let root = match std::fs::canonicalize(&root) {
        Ok(path) => path,
        Err(error) => {
            eprintln!("typst: cannot open root `{}`: {error}", root.display());
            return EXIT_ERROR;
        }
    };
    let input = match std::fs::canonicalize(&parsed.input) {
        Ok(path) => path,
        Err(error) => {
            eprintln!(
                "typst: cannot read input `{}`: {error}",
                parsed.input.display()
            );
            return EXIT_ERROR;
        }
    };

    let Ok(vpath) = VirtualPath::virtualize(&root, &input) else {
        eprintln!(
            "typst: `{}` is outside the root `{}`",
            input.display(),
            root.display()
        );
        return EXIT_ERROR;
    };
    let main_id = FileId::new(RootedPath::new(VirtualRoot::Project, vpath));

    let text = match std::fs::read_to_string(&input) {
        Ok(text) => text,
        Err(error) => {
            eprintln!("typst: cannot read input `{}`: {error}", input.display());
            return EXIT_ERROR;
        }
    };

    let dirs = font_dirs(&parsed.font_paths);
    let fonts = world::load_fonts(&dirs);
    if fonts.fonts.is_empty() {
        eprintln!(
            "typst: warning: no fonts found (searched {}), Chinese text will be blank",
            describe_dirs(&dirs)
        );
    }

    let world = TypstWorld::new(root, Source::new(main_id, text), fonts);

    let started = Instant::now();
    let compiled = typst::compile::<PagedDocument>(&world);
    for warning in &compiled.warnings {
        report(&world, warning);
    }
    let document = match compiled.output {
        Ok(document) => document,
        Err(errors) => {
            for error in &errors {
                report(&world, error);
            }
            return EXIT_ERROR;
        }
    };
    let elapsed = started.elapsed().as_millis();
    println!(
        "compiled {} page(s) in {elapsed} ms",
        document.pages().len()
    );

    match parsed.format {
        Format::Pdf => export_pdf(&world, &document, &parsed),
        Format::Png => export_png(&document, &parsed),
    }
}

/// 字体目录的优先级：显式 `--font-path` > `TYPST_FONT_PATHS` > 宿主注入的
/// `MINK_FONTS_DIR` > 设备兜底路径。显式指定时不掺随包字体——否则"我换了一份
/// 字体"会被旧字体悄悄抢走字形。
fn font_dirs(explicit: &[PathBuf]) -> Vec<PathBuf> {
    let mut dirs: Vec<PathBuf> = explicit.to_vec();
    if dirs.is_empty()
        && let Some(value) = std::env::var_os("TYPST_FONT_PATHS")
    {
        dirs.extend(std::env::split_paths(&value).filter(|path| !path.as_os_str().is_empty()));
    }
    if dirs.is_empty() {
        // 应用 filesDir 因渠道/签名不同会变（实测是
        // `/data/storage/el2/base/haps/entry/files`），所以先认宿主注入的路径，
        // 写死的 `DEVICE_FONT_DIR` 只当兑底。
        let injected = std::env::var_os("MINK_FONTS_DIR").map(PathBuf::from);
        for candidate in [injected, Some(PathBuf::from(DEVICE_FONT_DIR))]
            .into_iter()
            .flatten()
        {
            if candidate.is_dir() {
                dirs.push(candidate);
                break;
            }
        }
    }
    dirs.dedup();
    dirs
}

fn describe_dirs(dirs: &[PathBuf]) -> String {
    if dirs.is_empty() {
        return "none".to_string();
    }
    dirs.iter()
        .map(|dir| dir.display().to_string())
        .collect::<Vec<_>>()
        .join(", ")
}

// ---------------------------------------------------------------------------
// 导出
// ---------------------------------------------------------------------------

fn export_pdf(world: &TypstWorld, document: &PagedDocument, args: &CompileArgs) -> i32 {
    let standards = match PdfStandards::new(&args.standards) {
        Ok(standards) => standards,
        Err(error) => {
            eprintln!("typst: {}", error.message());
            for hint in error.hints() {
                eprintln!("  hint: {hint}");
            }
            return EXIT_USAGE;
        }
    };
    let options = PdfOptions {
        page_ranges: args.pages.clone().map(PageRanges::new),
        standards,
        // 页范围与 tagged PDF 互斥：typst 会报 "cannot enable tagged PDF and
        // export a page range"。选了页范围就自动关掉标签，而不是把命令变成不可用。
        tagged: args.pages.is_none(),
        // 不给时间戳，PDF/A 会直接报 "missing document date"。
        timestamp: world::local_now(0)
            .and_then(|(datetime, offset)| Timestamp::new_local(datetime, offset)),
        ..Default::default()
    };
    let bytes = match typst_pdf::pdf(document, &options) {
        Ok(bytes) => bytes,
        Err(errors) => {
            for error in &errors {
                report(world, error);
            }
            return EXIT_ERROR;
        }
    };

    let output = args
        .output
        .clone()
        .unwrap_or_else(|| args.input.with_extension("pdf"));
    if let Err(error) = std::fs::write(&output, &bytes) {
        eprintln!("typst: cannot write `{}`: {error}", output.display());
        return EXIT_ERROR;
    }
    println!("wrote {} ({})", output.display(), human_size(bytes.len()));
    EXIT_OK
}

fn export_png(document: &PagedDocument, args: &CompileArgs) -> i32 {
    let selector = args.pages.clone().map(PageRanges::new);
    let total = document.pages().len();
    let pixel_per_pt = f64::from(args.ppi) / 72.0;
    let mut written = 0usize;

    for (index, page) in document.pages().iter().enumerate() {
        if let Some(selector) = &selector
            && !selector.includes_page_index(index)
        {
            continue;
        }
        let output = png_path(args, index + 1, total);
        let pixmap = typst_render::render(
            page,
            &RenderOptions {
                pixel_per_pt: pixel_per_pt.into(),
                render_bleed: false,
            },
        );
        // 先补父目录：模型经常写 `-o out/page-{p}.png` 而目录还没建。
        if let Some(parent) = output.parent().filter(|p| !p.as_os_str().is_empty())
            && let Err(error) = std::fs::create_dir_all(parent)
        {
            eprintln!("typst: cannot create `{}`: {error}", parent.display());
            return EXIT_ERROR;
        }
        if let Err(error) = pixmap.save_png(&output) {
            eprintln!("typst: cannot write `{}`: {error}", output.display());
            return EXIT_ERROR;
        }
        println!(
            "wrote {} ({}x{})",
            output.display(),
            pixmap.width(),
            pixmap.height()
        );
        written += 1;
    }

    if written == 0 {
        eprintln!("typst: the page ranges selected no page");
        return EXIT_ERROR;
    }
    EXIT_OK
}

fn png_path(args: &CompileArgs, page: usize, total: usize) -> PathBuf {
    let base = args
        .output
        .clone()
        .unwrap_or_else(|| args.input.with_extension("png"));
    let text = base.to_string_lossy();
    if text.contains("{p}") {
        return PathBuf::from(text.replace("{p}", &page.to_string()));
    }
    if total <= 1 {
        return base;
    }
    // 多页又没有占位符：`out.png` → `out-1.png`，不覆盖上一页。
    let stem = base
        .file_stem()
        .map(|stem| stem.to_string_lossy().into_owned())
        .unwrap_or_else(|| "page".to_string());
    let extension = base
        .extension()
        .map(|ext| ext.to_string_lossy().into_owned())
        .unwrap_or_else(|| "png".to_string());
    base.with_file_name(format!("{stem}-{page}.{extension}"))
}

// ---------------------------------------------------------------------------
// 诊断与参数辅助
// ---------------------------------------------------------------------------

/// 把一条 typst 诊断打成 `path:line:col: error: message`，模型读起来最省事。
fn report(world: &TypstWorld, diagnostic: &SourceDiagnostic) {
    let location = location(world, diagnostic).map(|at| format!("{at}: "));
    let severity = match diagnostic.severity {
        typst::diag::Severity::Error => "error",
        typst::diag::Severity::Warning => "warning",
    };
    eprintln!(
        "{}{severity}: {}",
        location.unwrap_or_default(),
        diagnostic.message
    );
    for hint in &diagnostic.hints {
        eprintln!("  hint: {}", hint.v);
    }
}

fn location(world: &TypstWorld, diagnostic: &SourceDiagnostic) -> Option<String> {
    let id = diagnostic.span.id()?;
    let range = world.range(diagnostic.span)?;
    let source = world.source(id).ok()?;
    let (line, column) = source.lines().byte_to_line_column(range.start)?;
    Some(format!(
        "{}:{}:{}",
        id.get().vpath().get_with_slash(),
        line + 1,
        column + 1
    ))
}

/// `1-3,5` / `2-` / `-2`。索引从 1 开始，与 `typst compile --pages` 一致。
fn parse_pages(spec: &str) -> Result<Vec<PageRange>, String> {
    let mut ranges = Vec::new();
    for part in spec.split(',').map(str::trim).filter(|p| !p.is_empty()) {
        let (start, end) = match part.split_once('-') {
            Some((start, end)) => (start.trim(), end.trim()),
            None => (part, part),
        };
        let start = if start.is_empty() {
            None
        } else {
            Some(page_number(start)?)
        };
        let end = if end.is_empty() {
            None
        } else {
            Some(page_number(end)?)
        };
        ranges.push(start..=end);
    }
    if ranges.is_empty() {
        return Err("`--pages` is empty".to_string());
    }
    Ok(ranges)
}

fn page_number(text: &str) -> Result<NonZeroUsize, String> {
    let number: usize = text
        .parse()
        .map_err(|_| format!("`--pages` expects page numbers, got `{text}`"))?;
    NonZeroUsize::new(number)
        .ok_or_else(|| "`--pages` is 1-indexed, so 0 is not a page".to_string())
}

fn pdf_standard(name: &str) -> Option<PdfStandard> {
    Some(match name.to_ascii_lowercase().as_str() {
        "1.4" => PdfStandard::V_1_4,
        "1.5" => PdfStandard::V_1_5,
        "1.6" => PdfStandard::V_1_6,
        "1.7" => PdfStandard::V_1_7,
        "2.0" => PdfStandard::V_2_0,
        "a-1b" => PdfStandard::A_1b,
        "a-1a" => PdfStandard::A_1a,
        "a-2b" => PdfStandard::A_2b,
        "a-2u" => PdfStandard::A_2u,
        "a-2a" => PdfStandard::A_2a,
        "a-3b" => PdfStandard::A_3b,
        "a-3u" => PdfStandard::A_3u,
        "a-3a" => PdfStandard::A_3a,
        "a-4" => PdfStandard::A_4,
        "a-4f" => PdfStandard::A_4f,
        "a-4e" => PdfStandard::A_4e,
        "ua-1" => PdfStandard::Ua_1,
        _ => return None,
    })
}

fn human_size(bytes: usize) -> String {
    const KIB: f64 = 1024.0;
    let size = bytes as f64;
    if size < KIB {
        format!("{bytes} B")
    } else if size < KIB * KIB {
        format!("{:.1} KiB", size / KIB)
    } else {
        format!("{:.1} MiB", size / (KIB * KIB))
    }
}

// ---------------------------------------------------------------------------
// fonts
// ---------------------------------------------------------------------------

fn fonts(args: &[String]) -> i32 {
    let mut explicit = Vec::new();
    let mut index = 0;
    while index < args.len() {
        let (flag, inline) = split_flag(&args[index]);
        match flag {
            "--font-path" => match take_value(args, &mut index, inline, flag) {
                Ok(value) => explicit.extend(
                    value
                        .split(',')
                        .filter(|path| !path.is_empty())
                        .map(PathBuf::from),
                ),
                Err(message) => {
                    eprintln!("typst: {message}");
                    return EXIT_USAGE;
                }
            },
            other => {
                eprintln!("typst: unknown option `{other}`");
                return EXIT_USAGE;
            }
        }
        index += 1;
    }

    let dirs = font_dirs(&explicit);
    let fonts: FontSet = world::load_fonts(&dirs);
    if fonts.sources.is_empty() {
        println!("no fonts (searched {})", describe_dirs(&dirs));
        return EXIT_OK;
    }
    println!("fonts (searched {})", describe_dirs(&dirs));
    for (position, (path, first)) in fonts.sources.iter().enumerate() {
        let end = fonts
            .sources
            .get(position + 1)
            .map(|(_, next)| *next)
            .unwrap_or(fonts.fonts.len());
        let families: Vec<String> = fonts.fonts[*first..end]
            .iter()
            .map(|font| {
                let info = font.info();
                format!("{} ({:?})", info.family, info.variant.style)
            })
            .collect();
        println!("  {} — {}", path.display(), families.join(", "));
    }
    EXIT_OK
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn iec_entry_dispatches_like_the_desktop_bin() {
        // 设备上 IEC 就是这么调的：argv[0] 是程序名，后面是参数。
        let argv = [c"typst".as_ptr(), c"version".as_ptr()];
        // SAFETY: argv 里都是 `'static` 的 NUL 结尾字符串。
        let code = unsafe { iec_typst_main(argv.len() as c_int, argv.as_ptr()) };
        assert_eq!(code, EXIT_OK);
    }

    #[test]
    fn iec_entry_rejects_empty_argv() {
        // SAFETY: 传空指针 + 0，函数内部先判空。
        let code = unsafe { iec_typst_main(0, std::ptr::null()) };
        assert_eq!(code, EXIT_USAGE);
    }

    #[test]
    fn page_ranges_accept_closed_open_and_single() {
        let ranges = parse_pages("1-3,5,8-").unwrap();
        assert_eq!(ranges.len(), 3);
        let selector = PageRanges::new(ranges);
        // 1-indexed，与 `typst compile --pages` 一致。
        assert!(selector.includes_page(NonZeroUsize::new(1).unwrap()));
        assert!(selector.includes_page(NonZeroUsize::new(3).unwrap()));
        assert!(!selector.includes_page(NonZeroUsize::new(4).unwrap()));
        assert!(selector.includes_page(NonZeroUsize::new(5).unwrap()));
        assert!(selector.includes_page(NonZeroUsize::new(99).unwrap()));
    }

    #[test]
    fn page_zero_is_rejected() {
        assert!(parse_pages("0").is_err());
        assert!(parse_pages("x").is_err());
        assert!(parse_pages("").is_err());
    }

    #[test]
    fn png_paths_do_not_overwrite_pages() {
        let args = CompileArgs {
            input: PathBuf::from("doc.typ"),
            output: None,
            format: Format::Png,
            ppi: 144.0,
            root: None,
            font_paths: Vec::new(),
            pages: None,
            standards: Vec::new(),
        };
        assert_eq!(png_path(&args, 1, 1), PathBuf::from("doc.png"));
        assert_eq!(png_path(&args, 2, 3), PathBuf::from("doc-2.png"));

        let placeholder = CompileArgs {
            output: Some(PathBuf::from("out/p-{p}.png")),
            ..args
        };
        assert_eq!(png_path(&placeholder, 4, 9), PathBuf::from("out/p-4.png"));
    }

    #[test]
    fn flags_accept_inline_values() {
        assert_eq!(split_flag("--ppi=96"), ("--ppi", Some("96")));
        assert_eq!(split_flag("-f"), ("-f", None));
        assert_eq!(split_flag("doc.typ"), ("doc.typ", None));
    }

    #[test]
    fn pdf_standard_names_match_the_cli() {
        assert!(pdf_standard("a-2b").is_some());
        assert!(pdf_standard("ua-1").is_some());
        assert!(pdf_standard("A-2B").is_some());
        assert!(pdf_standard("nope").is_none());
    }
}
