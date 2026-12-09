# 交叉编译踩坑记录

> 面向：把第三方 Python 包 / C 扩展 / Rust 扩展 / 命令行工具编译进 OHOS（aarch64-musl）
> 并让它们在应用沙箱里真正能 `import`。
>
> 这份文档记录的都是**真机上验证过**的现象。很多坑不在编译期，而在产物落盘之后。

## 0. 环境速查

| 项 | 值 |
|---|---|
| 目标三元组 | `aarch64-unknown-linux-ohos` |
| NDK | `command-line-tools/sdk/default/openharmony/native` |
| C / C++ | `<NDK>/llvm/bin/aarch64-unknown-linux-ohos-clang{,++}` |
| sysroot | `<NDK>/sysroot` |
| 目标 Python 头 | `/Volumes/IECCS/py/pyheaders-rt/python-headers` |
| 解释器扩展后缀 | `.cpython-312-aarch64-linux-gnu.so`（注意是 `gnu`） |
| 应用 lib 目录 | `/data/storage/el1/bundle/libs/arm64/` |

编译任何东西的最小骨架：

```sh
TC=<NDK>
$TC/llvm/bin/aarch64-unknown-linux-ohos-clang \
  --sysroot=$TC/sysroot -O2 -fPIC -shared -fuse-ld=lld \
  -I<py-headers> src/*.c -o libfoo.so
```

---

## 1. 二进制契约（最容易翻车的一层）

这些在编译期全都不报错，只在真机运行/加载时才炸。

### 1.1 扩展 `.so` 必须声明 `DT_NEEDED libpython3.12.so`

**现象**

```
[dl] object table is full
[dlopen] .../numpy/random/_bounded_integers...so: system loader failed
  (Error relocating ...: PyModuleDef_Init: symbol not found); elf_dl could not load it either
```

**原因**：PyPI 的 wheel 里，扩展模块通常**不**链接 libpython（Linux 上靠 `RTLD_GLOBAL`
的全局符号就够了）。但在 OHOS 上，没有 `NEEDED` 的库会落到系统加载器的兜底路径
`elf_dl`，而它的**对象表很小**（实测加载到 30 多个扩展就满）。日志里
`symbol not found` 是对象表满之后的连带错误，不是真的缺符号。

**处理**：给每个扩展补 NEEDED：

```sh
patchelf --add-needed libpython3.12.so foo.cpython-312-aarch64-linux-gnu.so
```

**判定**：`llvm-readelf -d x.so | grep NEEDED` 必须出现 `libpython3.12.so`。
参考项目里 76 个扩展 100% 都有这一条，这是它们能用的关键之一。

### 1.2 `libc.musl-aarch64.so.1` 要改成 `libc.so`

**现象**：`Error loading shared library libc.musl-aarch64.so.1: No such file or directory`

**原因**：部分 musllinux wheel（cibuildwheel 默认）把 libc 写成
`libc.musl-aarch64.so.1`；OHOS 的 musl 就是 `libc.so`，没有这个别名。

**处理**：

```sh
patchelf --replace-needed libc.musl-aarch64.so.1 libc.so x.so
```

### 1.3 一个进程里只能有一套 C++ 运行库

**现象**：`import` 立刻 `Signal 11 (SIGSEGV)`，`EXIT=139`，没有任何 Python 栈。

**原因**：本应用已经带 LLVM 的 `libc++_shared.so`（numpy/pandas/scipy 都链它）。
如果再从 musllinux wheel 引入 GNU 的 `libstdc++`，两套都会导出 `_ZSt*` / `__cxa_*`，
先加载的那个抢到符号绑定，另一个的代码按错误 ABI 调用 → 段错误。

**处理**：C++ 扩展一律**从源码用 OHOS clang 编译**，让它只依赖 `libc++_shared.so`。

**判定**：

```sh
for f in *.so; do llvm-readelf -d $f | grep -c libstdc++; done   # 应全为 0
```

### 1.4 扩展文件名后缀必须和解释器一致

**现象**：`ModuleNotFoundError: No module named 'foo._cext'`（文件明明在）。

**原因**：解释器的 `EXTENSION_SUFFIXES` 来自它自己的 sysconfig，本仓库是
`-aarch64-linux-gnu.so`。而 musllinux wheel 里是 `-aarch64-linux-musl.so`，
meson 在 macOS 上交叉编译会产出 `-darwin.so`——都对不上。

**处理**：改名即可（后缀只是文件名约定，不影响 ELF 内容）：

```sh
mv _cext.cpython-312-aarch64-linux-musl.so _cext.cpython-312-aarch64-linux-gnu.so
```

### 1.5 只有 `.pyi` 的存根目录会遮蔽 libs 里的真扩展

**现象**：`ImportError: cannot import name 'exceptions' from 'cryptography.hazmat.bindings._rust' (unknown location)`

**原因**：`cryptography` 的 wheel/sdist 里除了 `_rust.abi3.so`，还有一个只装 `.pyi`
的 `_rust/` **目录**。`.py` 在 `extras/`、`.so` 在 `libs/`，于是 PathFinder 先在
`extras/` 看到一个没有 `__init__.py` 的目录 → 当成命名空间包 → 返回空模块，
永远走不到补 `.so` 的 finder。

**处理**：删掉那个存根目录。

```sh
rm -rf extras/cryptography/hazmat/bindings/_rust/
```

同理，任何"包目录里只有类型存根"的情况都要留意。

### 1.6 vendored `.libs/` 必须一起带

**现象**：`Error loading shared library libstdc++-85f2cd6d.so.6.0.33 (needed by libpdfium.so)`

**原因**：auditwheel 把依赖库改名后塞进 `<pkg>.libs/`（如 `pypdfium2.libs/`），
NEEDED 里写的是改名后的名字。只复制 `.so` 本体不够。

**处理**：把 `<pkg>.libs/*.so*` 一并放进 `libs/` 根目录。

---

## 2. Python 打包约定（决定 `.so` 放哪）

HarmonyOS 打包（hvigor）的硬规则：**`libs/` 里只保留 `.so`，`.py` 会被剔除**。

所以第三方包必须拆成两半：

| 放哪 | 内容 |
|---|---|
| `libs/arm64-v8a/<pkg>/**/*.so` | 只放 C 扩展 |
| `extras-<版本>/*.py` | 包本体（`.py` + 数据文件） |

然后用 `sitecustomize.py` 在 `sys.meta_path` 末尾挂一个只找扩展模块的 finder，
按完整模块名去 lib 目录里补。见 §5。

**另外两条秩序要求**：

- `extras` 必须排在 `libs` **之前**（先找到包本体，再补扩展）；
- `libs` 里**不能**放动态标准库扩展（`_ssl.cpython-312-*.so` 之类）：它们链
  `libpython3.12.so`，会在一个进程里载入第二份 CPython → SIGSEGV。
  本仓库的做法是把标准库扩展**静态链进 `libpython3.12.so`**。

---

## 3. C 扩展：meson 构建

适用于 matplotlib、contourpy、scipy。交叉文件模板：

```ini
[binaries]
c = '<NDK>/llvm/bin/aarch64-unknown-linux-ohos-clang'
cpp = '<NDK>/llvm/bin/aarch64-unknown-linux-ohos-clang++'
ar = '<NDK>/llvm/bin/llvm-ar'
ranlib = '<NDK>/llvm/bin/llvm-ranlib'
strip = '<NDK>/llvm/bin/llvm-strip'
pkgconfig = '/opt/homebrew/bin/pkg-config'
python = '<包装器，见下>'

[built-in options]
c_args = ['--sysroot=<NDK>/sysroot', '-O2', '-fPIC', '-I<py-headers>']
cpp_args = ['--sysroot=<NDK>/sysroot', '-O2', '-fPIC', '-I<py-headers>']
c_link_args = ['--sysroot=<NDK>/sysroot', '-fuse-ld=lld']
cpp_link_args = ['--sysroot=<NDK>/sysroot', '-fuse-ld=lld']

[properties]
needs_exe_wrapper = true

[host_machine]
system = 'linux'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
```

### 3.1 宿主 Python 的 `EXT_SUFFIX` 会污染产物名

meson 用 `import('python').find_installation()` 拿**运行 meson 的那个解释器**的
sysconfig。在 macOS 上它报 `-darwin.so`，产物名全错。

**处理**：用 `PYTHONPATH` 注入一个 `sitecustomize.py` 覆写 sysconfig，再 exec 真 python：

```python
import sysconfig as _sc
_OV = {
    'EXT_SUFFIX': '.cpython-312-aarch64-linux-gnu.so',
    'SOABI': 'cpython-312-aarch64-linux-gnu',
    'MULTIARCH': '',
}
_orig = _sc.get_config_var
_sc.get_config_var = lambda n, *a, **k: _OV.get(n, _orig(n, *a, **k))
_origvars = _sc.get_config_vars
def _get_config_vars(*args):
    if not args:
        d = dict(_origvars()); d.update(_OV); return d
    if len(args) == 1:
        return _OV.get(args[0], _origvars(args[0]))
    return tuple(_OV.get(n, _origvars(n)) for n in args)
_sc.get_config_vars = _get_config_vars
_sc.get_platform = lambda: 'linux-aarch64'
```

而且 **meson 自己也要跑在这个包装器里**（`find_installation()` 不带名字时用的是
运行 meson 的解释器），只改交叉文件里的 `python =` 不够。

### 3.2 `PYTHONPATH` 末尾的空项等于当前目录

包装器里如果写成 `PYTHONPATH="$WRAP:$PYTHONPATH"` 而 `PYTHONPATH` 为空，
结果是 `"$WRAP:"` —— **末尾空串被 Python 解释成 cwd**，于是 meson 在 `scipy/`
目录下跑 `f2py` 时，`import signal` 命中了源码树里的 `scipy/signal`：

```
ModuleNotFoundError: No module named 'scipy'
```

`-P` / `PYTHONSAFEPATH` 挡不住这个（它只去掉隐式 cwd，不去掉显式空项）。

**处理**：为空时不要留冒号：

```sh
if [ -n "$PYTHONPATH" ]; then PYTHONPATH="$WRAP:$PYTHONPATH"; else PYTHONPATH="$WRAP"; fi
```

### 3.3 pkg-config 要显式交叉

```sh
export PKG_CONFIG_ALLOW_CROSS=1
export PKG_CONFIG_LIBDIR=<只含目标 .pc 的目录>     # 用 LIBDIR 而不是 PATH，避免命中宿主库
```

找不到宿主的 `pybind11` / `numpy` 时，生成一个 `.pc` 指过去即可：

```ini
Name: numpy
Version: 2.5.5
Cflags: -I<numpy 的 include 目录>
```

`pybind11-config` 之类需要在 `PATH` 里能找到（把 venv 的 `bin` 放前面）。

### 3.4 子项目自动构建（好消息）

matplotlib 的 `subprojects/*.wrap` 会在 `--wrap-mode=forcefallback` 下把
`freetype 2.14.3 / harfbuzz / libraqm / qhull / sheenbidi` 全部用**目标工具链**
自动编出来并静态链入，不需要预先准备这些库。这是最省事的一类。

### 3.5 子包里用 `__has_include` 判平台会误判

OHOS 定义 `__linux__`，但缺 glibc 的扩展函数。典型：

```c
#if __has_include(<pthread.h>) && defined(__linux__) && defined(_GNU_SOURCE)
    pthread_getaffinity_np(...);   // OHOS 没有声明
#endif
```

**处理**：把该分支关掉（只用于探测硬件线程数，不影响正确性）。

---

## 4. C 扩展：setuptools 构建

macOS 上 setuptools/distutils 会强行给链接命令注入 Darwin 专用参数：

```
-bundle -undefined dynamic_lookup
```

lld 不认识，直接链接失败。

**处理**：绕开 setuptools，手工调 `clang++` 把 `.cpp` 一起编成一个 `.so`
（kiwisolver 就 7 个 `.cpp`）：

```sh
$CLANGXX --sysroot=$TC/sysroot -O2 -fPIC -shared -fuse-ld=lld \
  -I<py-headers> -I<cppy/include> -I<proj> -I<proj>/py/include -I<proj>/py/src \
  py/src/*.cpp -o _cext.cpython-312-aarch64-linux-gnu.so
```

小项目这么干比跟 distutils 搏斗快得多。

---

## 5. Rust 扩展（pyo3）

### 5.1 工具链本身不是障碍

`rustup target add aarch64-unknown-linux-ohos` 之后，在 `.cargo/config.toml` 里指定
链接器与 sysroot 即可：

```toml
[target.aarch64-unknown-linux-ohos]
linker = "<NDK>/llvm/bin/aarch64-unknown-linux-ohos-clang"
rustflags = [
  "-C", "link-arg=--sysroot=<NDK>/sysroot",
  "-C", "link-arg=-fuse-ld=lld",
  "-C", "link-arg=-L<含 libpython3.12.so 的目录>",
  "-C", "link-arg=-lpython3.12",
]
```

`unable to find library -lpython3.12` 就是少了后两行。

### 5.2 pyo3 交叉要显式声明

```sh
export PYO3_CROSS=1
export PYO3_CROSS_PYTHON_VERSION=3.12
export PYO3_PYTHON=<宿主 venv 的 python>   # 构建脚本要 import cffi 之类
```

构建脚本报 `No module named 'cffi'` 就是 `PYO3_PYTHON` 指到了没装 cffi 的解释器。

### 5.3 依赖 OpenSSL 的 crate 需要目标平台的 OpenSSL

`cryptography` 通过 `openssl` crate 绑定 OpenSSL 的 C API，因此**必须**先有目标平台的
OpenSSL 头文件与静态库：

```sh
export OPENSSL_LIB_DIR=<含 libssl.a / libcrypto.a 的目录>
export OPENSSL_INCLUDE_DIR=<含 openssl/*.h 的目录>
export CC_aarch64_unknown_linux_ohos=<NDK>/.../clang
export AR_aarch64_unknown_linux_ohos=<NDK>/.../llvm-ar
cargo build --release --target aarch64-unknown-linux-ohos
```

产物会 NEEDED `libssl.so.3` / `libcrypto.so.3`——应用里本来就有（git/curl 在用）。

> 参考数据：OpenSSL 3.0.15 交叉编译用
> `./Configure linux-aarch64 no-shared no-tests no-asm CC="<clang> --sysroot=..."`。
> `no-shared` 下仍会尝试编 `providers/legacy.so` 并失败，但 `libssl.a` / `libcrypto.a`
> 此时已经产出，可以直接用。

---

## 6. Fortran（scipy 这类）

OHOS 没有 Fortran 编译器。可行做法（参考项目验证过）：

1. macOS 上装 `messense/macos-cross-toolchains/aarch64-unknown-linux-gnu`，
   提供 `aarch64-linux-gnu-gfortran`（Linux 上是 `gfortran-aarch64-linux-gnu`）。
2. **编译用 gfortran、链接用 OHOS clang**，否则产物会 NEEDED glibc 版
   `libgfortran`，在 musl 上加载即失败。做法是写一个 `ohos-fc` 包装器：
   `-c` 时直接转发 gfortran，链接时把 `.o` 收齐交给 clang。
3. `libgfortran.so.5` / `libmvec.so.1` / `libgcc_s.so.1` 用最小替身库补齐
   （scipy 实际只用到个位数的 `_gfortran_*` 符号）。
4. glibc 的 `-fallow-argument-mismatch` 之类参数 clang 不认，包装器里要过滤掉。
5. `numpy` 的 `.pxd` 必须复制到 meson build 根，否则 `cimport numpy` 找不到。

---

## 7. OpenBLAS 专项（SIGSYS）

**现象**：加载 `libopenblas.so` 或调用任何 BLAS/LAPACK 时 `Signal 31 (SIGSYS)`。

**原因**：`common_linux.h` 的 NUMA 路径调 `syscall(SYS_mbind, ...)`。在 macOS 上
交叉编译时探测不到 Linux 特性，回落到了这个裸 `syscall` 分支，而设备沙箱把它拦掉。

**处理**：加 `-D__LSB_VERSION__`（该分支直接 `return 0`），并 `USE_THREAD=0`：

```sh
make OS=Linux TARGET=ARMV8 BINARY=64 USE_THREAD=0 \
  HOSTCC=clang \
  CC="<clang> --sysroot=<sysroot>" FC=<cross-gfortran> \
  CFLAGS="-O2 -fPIC -D__LSB_VERSION__" FFLAGS="-O2 -fPIC"
```

**判定**：链接出来的 `.so` 里不能有 `U syscall`：

```sh
llvm-nm -D -u libopenblas.so | grep syscall   # 必须为空
```

另外两条 macOS 特有的坑：

- 不指定 `HOSTCC` 时 `getarch` 会被用目标编译器编，导致 `make: *** [config.h] Error 126`
  （无法在宿主执行）。
- `uname -s` = Darwin 会走 Darwin 分支（加 `-undefined dynamic_lookup`、产 `.dylib`），
  必须显式 `OS=Linux`。
- `make tests` 阶段的 LAPACK 测试套件会失败，与库本身无关——只检查静态库是否产出。

---

## 8. musllinux wheel 能直接用吗？

**判据不是"是不是 musllinux"，而是它带的是哪套运行时。**

| 情况 | 例子 | 结论 |
|---|---|---|
| 纯 C，只依赖 `libc.so` | pypdfium2、cffi、`_cffi_backend` | ✅ 补 NEEDED + 改 libc 名即可 |
| Rust，只依赖 `libgcc_s` / `libc` | polars（abi3） | ✅ 可用 |
| C++，带 GNU `libstdc++` | contourpy、kiwisolver | ❌ 会与 `libc++_shared` 冲突 → 从源码编 |
| Rust + OpenSSL | cryptography | ❌ 实测加载即 SIGSEGV → 从源码编 |

---

## 9. 运行时装载：`sitecustomize.py`

`extras` 在 PYTHONPATH 上，所以 `site` 启动时会自动 import 它。它做三件事：

1. 在 `sys.path` 上找到应用 lib 目录（靠 `libpython3.12.so` / 扩展后缀识别），
   追加到末尾；
2. 在 `sys.meta_path` **末尾**挂 `_LibsExtensionFinder`：常规查找失败时，
   按 `完整模块名` 去 `<libdir>/a/b/c<suffix>` 找扩展；
3. 设几个环境变量：`PYTENSOR_FLAGS=cxx=,linker=py`（设备上没有编译器，
   pytensor 必须走纯 Python 回退）、`MPLCONFIGDIR`（matplotlib 缓存目录）。

注意 `os.environ.setdefault("MINK_PY_LIBDIR", ...)` 只对 ctypes 按路径加载的库有用
（如 pycryptodome）。

---

## 10. 收尾自检清单

对每个新加的扩展 `.so`：

```sh
# 1) 依赖齐全
llvm-readelf -d x.so | grep NEEDED          # 必须有 libpython3.12.so
# 2) 没有 GNU libstdc++
llvm-readelf -d x.so | grep -c libstdc++    # 必须 0
# 3) 没有 musl 风格的 libc 名
llvm-readelf -d x.so | grep musl-aarch64    # 必须为空
# 4) 文件名后缀对
ls x.so                                     # 必须是 -aarch64-linux-gnu.so
# 5) 包目录里没有 .pyi 存根遮蔽
ls <pkg>/__pycache__ <pkg>/**/_* 2>/dev/null
```

对每个新加的纯 Python 包：

```sh
# extras.zip 只装 .py / 数据，绝不带 .so
unzip -l extras.zip | grep -c '\.so$'       # 必须 0
```

最后别忘了：改了 `extras.zip` / `site-packages.zip` / `fonts.zip` 里**任何一个**，
都要递增 `app/entry/src/main/ets/pages/Index.ets` 里对应的版本号
（`EXTRAS_VERSION` / `FONTS_VERSION`），否则设备上已落地的旧副本永远不会被替换
——这是本项目踩过最久的一个坑。
