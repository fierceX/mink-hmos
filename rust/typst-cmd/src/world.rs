//! `World`：typst 编译器需要的那一份文件与字体视图。
//!
//! 设备上没有第二个进程能帮忙，所以这里直接读宿主文件系统：
//!
//! * 主文档与 `#include` / 图片都相对 `--root` 解析（默认是输入文件所在目录）；
//! * 只认项目根，不认包（`@preview/...` 需要联网 + 包缓存，手机端不做）；
//! * 字体只在启动时扫一遍目录，结果常驻 —— 一次编译里 `font()` 会被调用很多次。

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use typst::diag::{FileError, FileResult};
use typst::foundations::{Bytes, Datetime, Dict, Duration};
use typst::syntax::{FileId, Source, VirtualRoot};
use typst::text::{Font, FontBook};
use typst::utils::LazyHash;
use typst::{Feature, Library, LibraryExt, World};

/// 一次扫描得到的字体集合。
pub struct FontSet {
    pub fonts: Vec<Font>,
    pub book: FontBook,
    /// `(字体文件, 该文件第一个字形在 `fonts` 里的下标)`。`typst fonts` 靠它
    /// 把字形名归回文件，而不必再读一遍盘。
    pub sources: Vec<(PathBuf, usize)>,
}

/// 递归扫描目录里的字体文件。目录不存在时静默跳过 —— 设备上字体是可选的，
/// 缺了照样能排版（只是中文变豆腐），不该让命令直接失败。
pub fn load_fonts(dirs: &[PathBuf]) -> FontSet {
    let mut files = Vec::new();
    for dir in dirs {
        walk(dir, 0, &mut files);
    }
    files.sort();
    files.dedup();

    let mut fonts = Vec::new();
    let mut sources = Vec::new();
    for path in &files {
        let Ok(bytes) = std::fs::read(path) else {
            continue;
        };
        let first = fonts.len();
        // `.ttc` 里有多套字形，`Font::iter` 会逐个交给 typst。
        fonts.extend(Font::iter(Bytes::new(bytes)));
        if fonts.len() > first {
            sources.push((path.clone(), first));
        }
    }

    let mut book = FontBook::new();
    for font in &fonts {
        book.push(font.info().clone());
    }

    FontSet {
        fonts,
        book,
        sources,
    }
}

fn walk(dir: &Path, depth: usize, out: &mut Vec<PathBuf>) {
    // 深度上限：防止不小心把 `--font-path /` 变成全盘遍历。
    if depth > 6 {
        return;
    }
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let Ok(kind) = entry.file_type() else {
            continue;
        };
        // 用 `file_type` 而不是 `metadata`：不跟随符号链接，避免环路。
        if kind.is_dir() {
            walk(&entry.path(), depth + 1, out);
        } else if kind.is_file() && is_font(&entry.path()) {
            out.push(entry.path());
        }
    }
}

fn is_font(path: &Path) -> bool {
    path.extension()
        .and_then(|ext| ext.to_str())
        .map(|ext| {
            matches!(
                ext.to_ascii_lowercase().as_str(),
                "ttf" | "otf" | "ttc" | "otc"
            )
        })
        .unwrap_or(false)
}

pub struct TypstWorld {
    root: PathBuf,
    main: Source,
    library: LazyHash<Library>,
    book: LazyHash<FontBook>,
    fonts: Vec<Font>,
    /// 同一次编译里同一个附件可能被读多次（图片、`#include`），缓存命中率不低。
    files: Mutex<HashMap<FileId, Bytes>>,
    /// 本次编译读取过的真实路径（`--deps` 用）。
    accessed: Mutex<std::collections::BTreeSet<PathBuf>>,
}

impl TypstWorld {
    pub fn new(root: PathBuf, main: Source, fonts: FontSet, inputs: Dict) -> Self {
        Self {
            root,
            main,
            // HTML 导出是 typst 0.15 的 **feature gate**：不开这个特性
            // `-f html` 会直接报错。它只放行导出目标，不影响 PDF/PNG。
            library: LazyHash::new(
                Library::builder()
                    .with_features([Feature::Html].into_iter().collect())
                    // `sys.inputs` 在 0.15 由 **Library** 提供（不再是 World 的
                    // 方法），所以 `--input k=v` 走这里。
                    .with_inputs(inputs)
                    .build(),
            ),
            book: LazyHash::new(fonts.book),
            fonts: fonts.fonts,
            files: Mutex::new(HashMap::new()),
            accessed: Mutex::new(std::collections::BTreeSet::new()),
        }
    }

    /// 把虚路径落到宿主路径。包（`@preview/...`）一律当作不存在。
    fn realize(&self, id: FileId) -> FileResult<PathBuf> {
        let vpath = id.get().vpath();
        match id.get().root() {
            VirtualRoot::Project => vpath.realize(&self.root).map_err(|_| not_found(vpath)),
            _ => Err(not_found(vpath)),
        }
    }

    fn read(&self, id: FileId) -> FileResult<Bytes> {
        if let Ok(files) = self.files.lock()
            && let Some(bytes) = files.get(&id)
        {
            return Ok(bytes.clone());
        }
        let path = self.realize(id)?;
        if let Ok(mut accessed) = self.accessed.lock() {
            accessed.insert(path.clone());
        }
        let bytes = std::fs::read(&path).map_err(|error| FileError::from_io(error, &path))?;
        let bytes = Bytes::new(bytes);
        if let Ok(mut files) = self.files.lock() {
            files.insert(id, bytes.clone());
        }
        Ok(bytes)
    }
}

fn not_found(vpath: &typst::syntax::VirtualPath) -> FileError {
    FileError::NotFound(PathBuf::from(vpath.get_with_slash()))
}

impl World for TypstWorld {
    fn library(&self) -> &LazyHash<Library> {
        &self.library
    }

    fn book(&self) -> &LazyHash<FontBook> {
        &self.book
    }

    fn main(&self) -> FileId {
        self.main.id()
    }

    fn source(&self, id: FileId) -> FileResult<Source> {
        if id == self.main.id() {
            if let Ok(path) = self.realize(id)
                && let Ok(mut accessed) = self.accessed.lock()
            {
                accessed.insert(path);
            }
            return Ok(self.main.clone());
        }
        let text = self.read(id)?;
        // 非 UTF-8 在这里变成可读错误，而不是 panic。
        let vpath = id.get().vpath();
        let text = std::str::from_utf8(&text)
            .map_err(|_| FileError::from_io(invalid_utf8(), Path::new(vpath.get_with_slash())))?;
        Ok(Source::new(id, text.to_owned()))
    }

    fn file(&self, id: FileId) -> FileResult<Bytes> {
        self.read(id)
    }

    // 注：typst 0.15 的 `World` 已没有 `inputs()`——`sys.inputs` 走 Engine，
    // 所以 `--input` 需要另建 Engine 才能支持（见 README 的说明）。

    fn font(&self, index: usize) -> Option<Font> {
        self.fonts.get(index).cloned()
    }

    fn today(&self, offset: Option<Duration>) -> Option<Datetime> {
        // 文档里的 `datetime.today()` 依赖这个值：返回 `None` 会让 PDF/A 直接
        // 报 "missing document date"，也会让日报印成空白日期。
        let minutes = offset
            .map(|offset| offset.minutes().round() as i64)
            .unwrap_or(0);
        local_now(minutes).map(|(datetime, _)| datetime)
    }
}

/// 本地时间：`(年月日时分秒, 时区偏移分钟)`。
///
/// `offset` 是文档给的分钟数偏移（`datetime.today(offset: ...)`）。走 libc 的
/// `localtime_r` 而不是自己拼日期：设备的时区、夏令时都在 libc 里，stdlib 的
/// `SystemTime` 只有 UTC。
pub fn local_now(offset_minutes: i64) -> Option<(Datetime, i32)> {
    let since_epoch = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .ok()?
        .as_secs() as i64;
    // `time_t` 在 musl 1.2+ 与 macOS 上都是 64 位（类型别名，直接用 i64 即可）。
    // 不用 `libc::time_t` 是因为它在 musl 目标上已被标为 deprecated。
    let stamp: i64 = since_epoch + offset_minutes * 60;

    // SAFETY: `tm` 是 POD，全零就是 libc 认可的初值；`localtime_r` 会写满它。
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    let filled = unsafe { libc::localtime_r(&stamp, &mut tm) };
    if filled.is_null() {
        return None;
    }

    let datetime = Datetime::from_ymd_hms(
        tm.tm_year + 1900,
        u8::try_from(tm.tm_mon + 1).ok()?,
        u8::try_from(tm.tm_mday).ok()?,
        u8::try_from(tm.tm_hour).ok()?,
        u8::try_from(tm.tm_min).ok()?,
        u8::try_from(tm.tm_sec).ok()?,
    )?;
    let timezone = i32::try_from(tm.tm_gmtoff / 60).ok()?;
    Some((datetime, timezone))
}

fn invalid_utf8() -> std::io::Error {
    std::io::Error::new(std::io::ErrorKind::InvalidData, "file is not valid UTF-8")
}

impl TypstWorld {
    /// 本次编译读取过的真实路径（`--deps` 输出用）。
    pub fn accessed_files(&self) -> Vec<PathBuf> {
        self.accessed
            .lock()
            .map(|set| set.iter().cloned().collect())
            .unwrap_or_default()
    }
}
