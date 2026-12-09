# native-build — 自建原生组件（可复刻）

这个目录是**“包里的每个二进制从哪来、怎么再编一遍”**的唯一入口。目标：只凭本目录
的脚本和文档，能把当前这个 hap 里的原生组件全部重建出来。

[build.md](../docs/build.md) 讲的是本仓库自身的构建；这里讲的是那些**上游没给鸿蒙
arm64 产物、必须自己交叉编译**的东西。

## 分册

| 文档 | 内容 |
|---|---|
| [cross-compile.md](./cross-compile.md) | 交叉编译总纲（二进制契约 → 打包约定 → meson/setuptools → Fortran → OpenBLAS → Rust → wheel 判据 → 运行时装载） |
| [iec.md](./iec.md) | IEC 执行核、shell 命令库、**CPython** |
| [openssl.md](./openssl.md) | OpenSSL 3.0.15 的**静态**与**共享**两份 |
| [python-packages.md](./python-packages.md) | 第三方 Python 包：路线判据、配方、拆包规则 |
| [requirements.lock.tsv](./requirements.lock.tsv) | 60 个包的精确版本 + 各自该走哪条路线 |

## 从零复刻的顺序

依赖关系是单向的，必须按这个顺序：

```
1. OpenSSL 3.0.15
   ├─ 静态 → 给后面所有 C/C++/Rust 组件链接
   └─ 共享 → 最终进包（_ssl / cryptography 运行时用）
        ↓
2. CPython 3.12.14 → libpython3.12.so      （需要静态 OpenSSL、ncurses）
        ↓
3. IEC 命令库（libiec_server / toybox / mksh / libarchive / curl / git / sftp …）
        ↓
4. 第三方 Python 包的 C 扩展
   ├─ numpy    → 需要 OpenBLAS 先编好
   ├─ OpenBLAS → 需要交叉 gfortran
   └─ scipy    → 需要 numpy + OpenBLAS
        ↓
5. MuPDF + PyMuPDF（见 scripts/build-pymupdf-ohos.sh，自带 8 步）
        ↓
6. typst（本仓库 rust/typst-cmd，make typst）
        ↓
7. 组装：extras.zip（.py）+ libs/arm64-v8a（.so）+ fonts.zip
        ↓
8. make build → hap
```

每一步对应哪份文档、哪个脚本（脚本都在 [scripts/](./scripts/)，**固定路径、无参数化**）：

| 步 | 文档 | 脚本 | 实测 |
|---|---|---|---|
| 1 | [openssl.md](./openssl.md) | `scripts/build-openssl-shared.sh`（共享版）；静态版用参考项目 `optional/build_openssl.sh` | ✅ 从零 125s |
| 2 | [iec.md](./iec.md) | 参考项目 `optional/build_python.sh` | 由 `build-iec.sh` 驱动 |
| 3 | [iec.md](./iec.md) | `scripts/build-iec.sh`（参考项目 `run-all-iec.sh` 原样复制，15 步） | ✅ 本次跑通 |
| 4 | [python-packages.md](./python-packages.md) | `build-numpy.sh`、`build-pandas.sh`、`build-scipy.sh` | ✅ numpy 26s / pandas 32s(45 扩展) / scipy 本次跑通 |
| 5 | [python-packages.md](./python-packages.md) | `build-pymupdf-ohos.sh`（自带 8 步） | ✅ 从零 72s |
| 6 | — | `make typst` | ✅ |
| 7 | [python-packages.md](./python-packages.md) 的「打包规则」 | `make so` / 手工 zip | 见文档 |
| 8 | [build.md](../docs/build.md) | `make build` | ✅ |

另四个 C/C++ 扩展包的实录脚本：

| 包 | 脚本 | 实测 |
|---|---|---|
| kiwisolver 1.5.1 | `build-kiwisolver.sh`（不用 setuptools，手工 clang++ 7 个 .cpp） | ✅ 170K，依赖只剩 `libc++_shared` |
| contourpy 1.4.0 | `build-contourpy.sh`（meson） | ✅ 6.5s，929K |
| matplotlib 3.11.2 | `build-matplotlib.sh`（meson + 5 个子项目） | ✅ 24s，8 个扩展，只依 `libc++_shared`+`libc` |
| lxml 6.2.1 | `build-lxml.sh`（先跑 `build-lxml-deps.sh`） | ✅ 21s，7 个扩展 |

**这些脚本是实录，不是框架**：路径、版本、开关都是当次实际跑通的值，写死在常量里。
换版本就改常量。其中 `build-iec.sh` 是参考项目脚本的原样复制，仍依赖那边的
`third_party/`（源码缓存）与 `build/`（构建树）目录布局——它有 15 步、二十多个
组件，改动后的维护成本高于直接去上游改。

## 组件清单

| 组件 | 版本 | 来源 | 产物 |
|---|---|---|---|
| CPython | 3.12.14 | 参考项目 `build_python.sh` 同构重建 | `libpython3.12.so`（标准库扩展**静态**链入） |
| IEC 执行核 | — | 参考项目 CMake | `libiec_server.so`、`libncploader.so` |
| shell 命令库 | — | 参考项目 `scripts/` | toybox / mksh / libarchive / curl / git / sftp / dropbear / jq / bc / node |
| OpenSSL | 3.0.15 | 上游源码 | 静态 `.a` + `libssl.so.3` / `libcrypto.so.3` |
| OpenBLAS | 0.3.28 | 上游源码 + 交叉 gfortran | `libopenblas.so` |
| MuPDF | 1.28.6 | 上游源码 | `libmupdf.so`（56 MB） |
| MuPDF C++ 封装 | 1.28.6 | `mupdfwrap.py -b 0` | `libmupdfcpp.so`（5.1 MB） |
| PyMuPDF | 2.2 | `swig src/extra.i` + 上游 SWIG 绑定 | `_extra…so`（198 KB）、`_mupdf…so`（13 MB） |
| typst 命令 | — | 本仓库 `rust/typst-cmd` | `libtypst.so` |
| 第三方 Python 包 | 见 lock 文件 | PyPI 轮子 / 源码 | 10 个带 C 扩展 + 48 个纯 Python |

## 三条平台约束（决定了为什么必须这么干）

| 约束 | 后果 |
|---|---|
| 设备上没有 `execve`、没有编译器、没有 `pip` | 一切二进制必须在开发机交叉编译好 |
| hvigor 打包只保留 `libs/` 下的 `.so`，**丢弃 `.py`** | 带 C 扩展的包必须拆成两半 |
| `libs/` 是唯一允许 `dlopen` 的目录 | 扩展加载路径不能想当然 |

## 踩过的坑（按后果分级）

### 会让程序静默出错的

**1. `libmupdf` 必须是共享库**

`pdf_document_from_fz_document()`（`source/pdf/pdf-xref.c:3664`）用**函数指针相等**
判定文档是不是 PDF：

```c
return (pdf_document *)((ptr && ptr->count_pages == pdf_count_pages_imp) ? ptr : NULL);
```

把 `libmupdf.a` 分别静态链进 `_extra.so` 和 `_mupdf.so`，进程里就有两份
`pdf_count_pages_imp`；文档由 `_mupdf.so` 创建，`extra._newPage()` 在 `_extra.so` 里
比较 → 永不相等 → `is no PDF`。

**2. `extras/` 目录不能带版本号后缀**

早期用 `extras-N/` 做“投放新包时强制重解”，结果每投一次包就在设备上多留一份完整副本
（单份 ~100 MB），实测沙箱膨胀到数 GB。现在固定 `extras/`，是否重解只看
`.ready-<版本>` 标记。

**3. hvigor 丢掉 `libs/` 下的 `.py`，且 `.so` 不能同时出现在 extras**

实测 hap 内 `libs/arm64-v8a/pandas/` 是 45 个 `.so`、0 个 `.py`。所以 `.py` 进
`extras/`、`.so` 进 `libs/`，由 `sitecustomize.py` 的 `_LibsExtensionFinder` 拼起来。
`.so` 若同时进 `extras.zip` 会被加载两次 → `[dl] object table is full`。

**4. 绘图里的中文要显式登记给 matplotlib**

`fonts/` 里有 `SourceHanSansSC-Regular.otf`，typst 渲染中文正常，但 matplotlib 的
`font_manager` **只扫系统字体目录**，不会去看 `MINK_FONTS_DIR`，于是图里中文全是方框。

`sitecustomize.py` 的 `_FontSetupFinder` 在 `import matplotlib` 完成后登记中文字体并
插到 `font.sans-serif` 首位。只挑中文字体（按 `sourcehan` / `cjk` / `noto sans sc` 等
文件名特征），**不要把 typst 的 `NewComputerModern` 也加进去**——那会把英文图表的
默认字形从 DejaVu 换掉，属于意料之外的副作用。

判据：`rcParams['font.sans-serif'][0]` 应为 `Source Han Sans SC`，
`findfont(FontProperties(family=['sans-serif']))` 应返回 `SourceHanSansSC-Regular.otf`。

**5. 改了运行时归档，必须让设备真的重解压**

`zlib.decompressFile` 是**合并**语义：只覆盖同名文件，不删新包里没有的旧文件。
叠加“只在 `versionCode` 变化时才重解”的标记，设备会长期跑旧 `.py` 配新 `.so`，
症状是「同一份 hap 在 A 机器正常、B 机器崩」。现在 `unpackStamp()` 已把三个归档的
字节数并进标记，并且解压前先 `removeTree`，两边都不再依赖人记得改版本号。

### 会让编译失败的

| 现象 | 原因 | 处理 |
|---|---|---|
| `xcrun: command not found` / 产出 `.dylib` | MuPDF 在 Darwin 分支硬编码 `CC` | `make ... OS=Linux` |
| `unsupported option '-b'` | `ld -r -b binary` 被交给 clang | `LD=ld.lld` |
| `target emulation unknown` | lld 的 `-b binary` 需要显式目标 | `LD="ld.lld -m aarch64linux"` |
| `Expecting "-release-" or "-debug-"` | `mupdfwrap.py -d` 的目录名必须含之一 | `-d build/wrapgen-release` |
| `No module name specified` | `extra.i` 没有 `%module` | `swig -module extra` |
| `duplicate symbol: ll_fz_buffer_to_bytes_internal` | `mupdf.intermediate.cpp` 与 `mupdfcpp_swig.i.cpp` 同内容 | 只链一份 |
| OpenBLAS `Error 126` | `getarch` 被用 OHOS 编译器编译，macOS 上跑不起来 | `HOSTCC=clang` |
| `sh: vite: command not found` | cargo 的 git checkout 里没有 `node_modules`（`mink-server/build.rs` 会跑 `npm run build`） | 软链本地 `apps/web/node_modules` 进 `~/.cargo/git/checkouts/mink-*/<rev>/apps/web/` |

### 会让异常逃逸成 SIGABRT 的

MuPDF 的错误走 `fz_throw`，C++ 层转成异常。C 目标没有 unwind 表时异常穿不过 C 帧，
`catch` 接不到 → `std::terminate`。

- MuPDF 的 C 代码必须加 `-funwind-tables`（默认**不产** `.eh_frame`）
- 判断：`llvm-readelf -S <obj> | grep eh_frame`

本轮还修了两处**上游语义缺陷**（补丁在 `patches/mupdf-1.28.6/`）：

- `extra.cpp` 把“元数据键不存在”当错误抛异常，而 `Document._getMetadata()` 对每个键
  都会探测一次，新建 PDF 时 `info:*` 全部缺失 → 每建一个文档触发十几个 C++ 异常
- `pdf_create_document()` 把 `Info` 写进 Catalog，而 `pdf_lookup_metadata()` 和
  `pdf_set_metadata()` 从 trailer 找 → 新建文档连自己写的 `Producer` 都读不到

### 运行时会崩的

| 现象 | 原因 | 处理 |
|---|---|---|
| `kiwisolver` / `contourpy` / `matplotlib` 导入 SIGSEGV | musllinux 轮子自带 GNU `libstdc++`，与本应用 `libc++_shared` 冲突 | 全部改用 OHOS clang 源码编译 |
| `import matplotlib` 直接 SIGABRT：`pybind11::attribute_error: module 'matplotlib.ft2font' has no attribute '__path__'` | **交叉文件的链接参数少了 `-lpython3.12`**。matplotlib 3.11 的 `ft2font` 注册了会抛 C++ 异常的模块级 `__getattr__`（`src/ft2font_wrapper.cpp:1958` / `:1658`），而 CPython 的 `_handle_fromlist` 执行 `from .ft2font import X` 时会先探 `__path__`。少了 `libpython3.12.so` 这个 NEEDED，异常没被翻译就直接 terminate | 交叉文件 `c_link_args` / `cpp_link_args` 加 `-L<libs> -lpython3.12`。判据：产物 `NEEDED` 必须含 `libpython3.12.so`；`.text` 应与 T99 的 hap 一致（差 <2 字节） |
| `cryptography` 加载即段错误 | Rust 轮子的运行时混搭 | 源码交叉编译 + 静态 OpenSSL |
| `scipy` 一 import 就 SIGSYS(159) | OpenBLAS 初始化调 `syscall(SYS_mbind)`（NUMA），被沙箱拦截 | `USE_THREAD=0` + `-D__LSB_VERSION__` |
| `import ssl` 段错误 | `libs/` 里出现了**动态**标准库扩展，加载了第二份 CPython | 标准库扩展静态链进 `libpython3.12.so` |
| `python3: No such file or directory`，但 `MINK_ENABLED_TOOLS` 里有 `Python` | `IecRuntime.ets` 的启动器门控是 `hasSo('libpython3.12.so')`，文件名不匹配就不写启动器 | 包里的 `.so` 必须叫 `libpython3.12.so` |
| matplotlib 每次启动报 `mkdir /.matplotlib Permission denied` | `MPLCONFIGDIR` 没设，`$HOME` 不可写 | `sitecustomize.py` 里指向应用 cache 目录 |

## 资产与构建边界

三方分工，不要混：

| 谁 | 做什么 | 产物去哪 |
|---|---|---|
| `native-build/scripts/*.sh` | 交叉编译原生库与第三方包 | 直接写回 `app/entry/libs/arm64-v8a/` |
| 各自的“收集”步骤 | 纯 Python 部分与 mpl-data/fonts 等 | 暂存目录（如 `/Volumes/IECCS/extra2`），打包进 `rawfile/*.zip` |
| `make build`（仓库根） | `sync`（三个 Rust `.so`）+ `devecocli build` 打包 hap | `app/entry/build/default/outputs/` |

也就是说 **`make build` 不会重编这里任何东西**，它只是把 `libs/` 与 `rawfile/` 已有的
文件打包。要重编某一包，单独跑对应脚本，再回仓库根 `make build`。

二进制资产（`app/entry/libs/arm64-v8a/**`、`rawfile/*.zip`）走 **Git LFS**，
`.gitattributes` 已覆盖；clone 即得可运行版本，不需要先跑这些脚本。

## 构建入口

```bash
cd native-build/scripts
./build-all.sh            # 用已有源码树，增量（约 6 分钟）
./build-all.sh --clean    # 先删各包 build 目录再从零编（默认发布前的做法）
```

失败不中断，逐包记录耗时，汇总在 `$LOG/summary.txt`（默认 `/tmp/ohos-build-all-<时间戳>/`），
每包的完整日志在同名 `.log` 里。

### IEC：不 vendor 源码，按版本号拉取

IEC（执行核 + shell 命令库 + CPython）**不把源码入库**，只固化版本号：

| 项 | 值 |
|---|---|
| 上游 | `https://github.com/zhubowen-bot/Guncat-Work-for-hmos` |
| 钉版 | `58d90582fa9f9af9e9b58b3b84d6a5495c078b7f`（2026-11-15） |
| 子目录 | `third_party/bettersh/iec` |
| 拉取位置 | `~/ohos-build/iec-src`（首次约 1.1G） |

```bash
./build-iec.sh                  # 拉上游 + 跑 15 步
IEC_REF=<sha> ./build-iec.sh    # 换版本
```

上游仓库自带 `thirdparty/`（源码缓存），所以 clone 就能编，不需要单独下载。
其中各组件的版本由上游钉死，当前为：

| 组件 | 版本 |
|---|---|
| node | v22.19.0 |
| Python | 3.12.14 |
| OpenSSL | 3.0.22 |
| curl | 8.22.0 |
| libarchive | 3.7.7 |
| openssh | 9.9p2 |
| bc | 1.07.1 |
| git / ncurses / pcre2 / libffi / mksh / dropbear | 跟上游子模块 |

### 源码树放哪里

**全部在 `$HOME/ohos-build/`**（不再用 `/tmp`，那里会被系统清理）：

```
~/ohos-build/
  mupdfsrc/mupdf-1.28.6-source   MuPDF 源码（含 build/）
  mupdf/pymupdf-2.2              PyMuPDF sdist
  crys/cryptography-46.0.7       cryptography sdist（含 cargo target/）
  cks/contourpy-1.4.0            contourpy 源码
  cks/kiwisolver-1.5.1           kiwisolver 源码
  mpl/matplotlib-3.11.2          matplotlib 源码
  mplb/cross.txt                 matplotlib/contourpy 共用的 meson 交叉文件
```

另有三个不在家目录、但同样稳定的位置：

| 路径 | 内容 |
|---|---|
| `/Volumes/IECCS/np/` | numpy 源码 + `cross-np.txt` + 宿主 venv（带 cython/cffi/meson） |
| `/Volumes/IECCS/pd/` | pandas 源码 |
| `/Volumes/IECCS/img/` | Pillow 源码 + jpeg/png/freetype 静态依赖 + `ccwrap.sh` |
| `/Volumes/IECCS/lxml/` | lxml 源码 + libxml2/libxslt 静态依赖 |
| `$HOME/ohos-py-scipy-mac/` | scipy 源码 + OpenBLAS + gfortran 替身库 |

### 产物去哪

```
app/entry/libs/arm64-v8a/
  libmupdf.so  libmupdfcpp.so  libssl.so.3  libcrypto.so.3  libopenblas.so  ...
  {PIL,contourpy,kiwisolver,lxml,matplotlib,numpy,pandas,pymupdf,scipy,cryptography}/*.so
/Volumes/IECCS/extra2/          ← 纯 Python 部分暂存区
```

`.so` 归 `libs/`，`.py` 归 `extras.zip`，两边都需要重打才能进 hap。

## 已知缺口

0. **个别宿主依赖不在本仓库**。脚本里的固定路径指向 `/Volumes/IECCS/*`、
   `~/ohos-py-scipy-mac`、`guncat-build/` 三处。换一台机器要先把这些目录放到位，
   或在脚本头部改常量。备份快照在 `/Users/xialuyu/ohos-backup/20261209-1137/`。

1. **其他 MuPDF 错误路径未验证**：`extra.cpp` 里还有 `fz_highlight_selection() failed`、
   `Incorrect fmt ...` 等 `fz_throw`。被触发时能否正常转成 Python 异常没有测过——
   “异常能被 SWIG 接住”这一点始终没有正面证伪，只是把已知会触发它的入口改掉了。
2. **全部 C/C++ 扩展包均有实录脚本**（numpy / pandas / scipy / matplotlib /
   contourpy / kiwisolver / lxml / Pillow / pymupdf / cryptography）。
   `cryptography` 最麻烦：必须用共享版 OpenSSL（产物 NEEDED 里就是
   `libssl.so.3` / `libcrypto.so.3`），且 **不能**给 PyO3 提供 `_sysconfigdata`
   ——目标 CPython 是按静态库编的，那份配置会让 PyO3 去找不存在的 `libpython3.12.a`。
3. **`_ttconv.so` 是死文件**：matplotlib 3.9 时代有，3.11 已从源码树删除，
   3.11.2 的 Python 代码也不引用它。包里那份是残留，可以从 `libs/arm64-v8a/matplotlib/` 删掉。
4. **`fonts.zip` 的构建方式未记录**：只知道最终是 14 个字体的集合（含
   `NewComputerModern Math` 等数学字体），来源和裁剪规则待补。
5. **`build-iec.sh` 依赖参考项目**：它是那边 `run-all-iec.sh` 的原样复制，需要
   `guncat-build/` 整棵树在位才能跑。
