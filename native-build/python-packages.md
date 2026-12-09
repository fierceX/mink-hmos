# 第三方 Python 包

钉版清单见 [requirements.lock.tsv](./requirements.lock.tsv)（60 个包，版本取自**设备上
实际投放**的产物，不是“计划安装”的版本）。

## 路线选择：只有一个可靠判据

不要按“有没有 musllinux 轮子”来判断能不能直接用。真正的判据是**它带的是哪套运行时**：

```bash
# 对包里每一个 .so 跑这个
llvm-readelf -d <pkg>/<ext>.so | grep NEEDED
```

| NEEDED 里出现 | 能用吗 | 说明 |
|---|---|---|
| 只有 `libc.so` | ✅ | 纯 C，无冲突 |
| `libc++_shared.so` | ✅ | 与本应用同一套 C++ 运行时 |
| `libstdc++.so.6`（含被改名打包的 `libstdc++-<hash>.so.6`） | ❌ | GNU C++ 运行时，与本应用 `libc++_shared` 同进程 → **SIGSEGV** |
| 无（Rust 扩展静态链） | ✅ | 但要注意它静态链进来的是不是 musl/glibc 混搭 |

实测结论：

- **能用**：`cffi`、`pypdfium2` 的 musllinux 轮子（纯 C）
- **不能用**：`contourpy`、`kiwisolver` 的 musllinux 轮子（自带 GNU `libstdc++`）；
  `cryptography` 的 Rust 轮子加载即段错误

后者全部改为 **OHOS clang 从源码编译**。当前投放的 10 个 C 扩展包，NEEDED 全部是
`libc++_shared.so` + `libpython3.12.so`（无 `libstdc++`），这是有意为之。

## 当前 C 扩展包的分布

| 包 | 扩展数 | 路线 | 额外依赖 |
|---|---|---|---|
| `scipy` 1.18.1 | 106 | src-meson + Fortran | `libopenblas.so`、`libgfortran.so.5`、`libgcc_s.so.1` |
| `pandas` 3.1.2 | 45 | src-meson | — |
| `numpy` 2.5.5 | 19 | src-meson（vendored） | 外部 `libopenblas.so` |
| `matplotlib` 3.11.2 | 8 | src-meson | freetype/harfbuzz/libraqm/qhull/sheenbidi 走子项目 |
| `lxml` 6.2.1 | 7 | src-setuptools | `libz.so` |
| `PIL`（Pillow）13.0.0 | 5 | src-setuptools | — |
| `contourpy` 1.4.0 | 1 | src-meson | — |
| `kiwisolver` 1.5.1 | 1 | src-setuptools（手工 clang++） | — |
| `cryptography` 46.0.7 | 1 | src-rust | `libssl.so.3`、`libcrypto.so.3`（共享） |
| `pymupdf` 2.2 | 2 | self | `libmupdf.so`、`libmupdfcpp.so`（见 `scripts/build-pymupdf-ohos.sh`） |

其余 48 个是纯 Python，直接解 wheel。

## 配方

### A. 纯 Python / musllinux 轮子

```bash
D=$(mktemp -d)
python3 -m pip download --quiet --no-deps --dest "$D" \
    --platform musllinux_1_2_aarch64 --python-version 3.12 --only-binary=:all: <pkg>
cd "$D" && unzip -q <pkg>-*.whl -d unpacked
```

解出来的树里同时有 `.py` 和 `.so`，**必须拆开**（见下方打包规则）。

### B. meson（numpy / scipy / pandas / matplotlib / contourpy）

meson 交叉文件的关键项：

```ini
[binaries]
c    = '<SDK>/llvm/bin/aarch64-unknown-linux-ohos-clang'
cpp  = '<SDK>/llvm/bin/aarch64-unknown-linux-ohos-clang++'
ar   = '<SDK>/llvm/bin/llvm-ar'
strip= '<SDK>/llvm/bin/llvm-strip'
pkgconfig = '<venv>/bin/pkg-config'

[host_machine]
system = 'linux'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'

[properties]
needs_exe_wrapper = true
```

- **numpy** 用源码树自带的 `vendored-meson`：`python vendored-meson/meson/meson.py setup builddir ...`
- **scipy** 的 Fortran 需要 `aarch64-unknown-linux-gnu-gfortran`（宿主 brew 安装），
  LAPACK/BLAS 指向自编的 OpenBLAS：`PKG_CONFIG_LIBDIR=<openblas-prefix>/lib/pkgconfig`
- **matplotlib** 的 freetype/harfbuzz/libraqm/qhull/sheenbidi 全部作为 meson 子项目自动构建，
  最终只依赖 `libc++_shared` + `libc`

### C. setuptools（kiwisolver / lxml / Pillow）

macOS 上 setuptools 会给 C++ 扩展强行注入 `-bundle -undefined dynamic_lookup`，lld 不认。
kiwisolver 因此改为**手工用 clang++ 编译** `.cpp`，再自己链接。

### D. Rust（cryptography）

pyo3 交叉编译，`OPENSSL_DIR` 指向静态 OpenSSL 3.0.15，产物只依赖
`libssl.so.3` / `libcrypto.so.3`（共享版，见 [openssl.md](./openssl.md)）。

### E. Fortran + OpenBLAS（scipy 的前置）

OpenBLAS 0.3.28 由本机交叉编译，三个必须的开关：

```bash
make OS=Linux TARGET=ARMV8x2 USE_THREAD=0 CFLAGS="-D__LSB_VERSION__" HOSTCC=clang
```

| 开关 | 不加的后果 |
|---|---|
| `HOSTCC=clang` | `getarch` 被用 OHOS 编译器编译，在 macOS 上跑不起来（`Error 126`） |
| `OS=Linux` | 走 Darwin 分支；`uname -s` 判断压不住 |
| `USE_THREAD=0` + `-D__LSB_VERSION__` | 初始化时调 `syscall(SYS_mbind)`（NUMA 路径），被设备沙箱拦截 → **SIGSYS(159)** |

链接时用 OHOS clang，编译时用 gfortran——两者不能混。

## 打包规则（会踩坑的地方）

1. **`.py` 进 `extras.zip`，`.so` 进 `libs/arm64-v8a/<pkg>/`**
   hvigor 打包时会把 `libs/` 下的 `.py` 删掉（实测 pandas 在 hap 里是 45 个 `.so`、0 个 `.py`）。
2. **`.so` 绝对不能再放进 `extras.zip`**——会被加载两次，撞 `[dl] object table is full`。
3. **不在任何包目录下的独立 `.so`** 放 `libs/arm64-v8a/` 根，例如 `pypdfium2` 的
   `libpdfium.so`、`scipy` 的 `libopenblas.so` / `libgfortran.so.5` / `libgcc_s.so.1`。
4. **扩展文件名后缀必须是 `cpython-312-aarch64-linux-gnu.so`**，与 `libpython3.12.so`
   的 `EXTENSION_SUFFIXES` 一致（它按 `-gnu` 平台标签编的）。源码构建后通常要改名。
5. 跨目录拼装由 `extras/sitecustomize.py` 的 `_LibsExtensionFinder` 完成：
   `numpy/__init__` 来自 extras，`numpy._core._multiarray_umath` 从 libs 补。

## 验收自检

```bash
# 1. 没有 GNU C++ 运行时
for f in $(find libs/arm64-v8a -name '*.so'); do
  llvm-readelf -d "$f" | grep -q libstdc++ && echo "BAD: $f"
done

# 2. 每个扩展都能找到 libpython3.12.so
llvm-readelf -d libs/arm64-v8a/pandas/_libs/tslib*.so | grep NEEDED

# 3. 真机：逐个 import 并打印版本
```

真机上跑 `import numpy, pandas, scipy, matplotlib, pdfplumber, docx, reportlab, pymupdf`
并打印版本，是最省事的回归。

## 已知缺口

- `pytensor` 在设备上没有 C 编译器，必须设 `PYTENSOR_FLAGS=cxx=` 走纯 Python 回退
  （已在 `sitecustomize.py` 里设），否则 `import pymc` 会尝试编译生成 C 代码。
- 只有轮子路径和 `libpdfium.so` / `libopenblas.so` 这类独立库是脚本化的；
  meson/setuptools/Rust 三条源码路线目前**只有配方文档**，没有可执行脚本——
  每个包的交叉参数差异较大，一次性脚本容易失效。
