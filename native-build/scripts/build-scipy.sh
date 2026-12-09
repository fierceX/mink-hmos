#!/usr/bin/env bash
# scipy 交叉编译（macOS 宿主）—— 由参考项目 tooling/python/build-scipy-ohos.sh 改写。
#
# 与 Linux 版的差异：
#   1. 交叉 Fortran 用 Homebrew 的 aarch64-unknown-linux-gnu-gfortran（Linux 上是
#      /usr/bin/aarch64-linux-gnu-gfortran）；
#   2. 没有 qemu，不能在构建期跑 aarch64 python，所以 meson 里的 `python` 指向
#      **宿主** venv（带 numpy/cython/pythran），只用来做代码生成；
#   3. OpenBLAS 的 Makefile 会按 `uname -s` 走 Darwin 分支（加 -undefined dynamic_lookup、
#      产 .dylib），必须显式 `OS=Linux` 压掉。
set -euo pipefail

TC="${TC:-/Users/xialuyu/Downloads/command-line-tools/sdk/default/openharmony/native}"
CLANG="$TC/llvm/bin/aarch64-unknown-linux-ohos-clang"
CXX="$TC/llvm/bin/aarch64-unknown-linux-ohos-clang++"
STRIP="$TC/llvm/bin/llvm-strip"
AR="$TC/llvm/bin/llvm-ar"
RANLIB="$TC/llvm/bin/llvm-ranlib"
GF="${GF:-/opt/homebrew/bin/aarch64-linux-gnu-gfortran}"
PYINC="${PYINC:-/Volumes/IECCS/py/pyheaders-rt/python-headers}"
PYLIB="${PYLIB:-/Users/xialuyu/Documents/code/mink-hmos/app/entry/libs/arm64-v8a}"
HOSTPY="${HOSTPY:-/Volumes/IECCS/np/venv/bin/python}"
WORK="${WORK:-$HOME/ohos-py-scipy-mac}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SHIM="${SHIM:-/Users/xialuyu/Documents/code/guncat-build/tooling/python}"
VER="1.18.1"
OPENBLAS="$WORK/openblas-prefix"
JOBS="$(sysctl -n hw.ncpu)"

mkdir -p "$WORK" "$WORK/bin"
export PATH="$WORK/bin:$(dirname "$HOSTPY"):$PATH"
export PKG_CONFIG_ALLOW_CROSS=1
export PKG_CONFIG_LIBDIR="$OPENBLAS/lib/pkgconfig"
echo "== WORK=$WORK  jobs=$JOBS"

# ---------- 1) OpenBLAS（含 LAPACK）----------
if [ ! -f "$OPENBLAS/lib/libopenblas.so" ]; then
  cd "$WORK"
  [ -f ob.tar.gz ] || curl -sL -o ob.tar.gz \
    "https://codeload.github.com/OpenMathLib/OpenBLAS/tar.gz/refs/tags/v0.3.28"
  [ -d OpenBLAS-0.3.28 ] || tar xzf ob.tar.gz
  cd OpenBLAS-0.3.28
  echo "== 编译 OpenBLAS"
  make -j"$JOBS" OS=Linux TARGET=ARMV8 BINARY=64 NOFORTRAN=0 NO_LAPACK=0 \
    NO_SHARED=1 BUILD_WITHOUT_LAPACKE=1 \
    HOSTCC="clang" HOSTFC="$GF" \
    CC="$CLANG --sysroot=$TC/sysroot" FC="$GF" \
    AR="$AR" RANLIB="$RANLIB" \
    CFLAGS="-O2 -fPIC" FFLAGS="-O2 -fPIC" > "$WORK/openblas.log" 2>&1 || true
  # 只关心静态库是否产出：`make tests` 阶段 LAPACK 测试套件在 clang/gfortran 组合下会报错，
  # 但那与我们要的 libopenblas 无关（参考脚本也是 `|| true` 吞掉的）。
  if [ ! -f libopenblas_armv8p-r0.3.28.a ]; then
    echo "OpenBLAS 未产出静态库，见 $WORK/openblas.log"; tail -20 "$WORK/openblas.log"; exit 3
  fi
  "$CLANG" --sysroot="$TC/sysroot" -c -O2 -fPIC -o "$WORK/gfortran-shim.o" "$SHIM/gfortran-shim.c"
  "$CLANG" --sysroot="$TC/sysroot" -shared -fuse-ld=lld -o libopenblas.so \
    -Wl,--whole-archive libopenblas_armv8p-r0.3.28.a -Wl,--no-whole-archive \
    "$WORK/gfortran-shim.o" -lm -Wl,-soname,libopenblas.so
  mkdir -p "$OPENBLAS/lib/pkgconfig" "$OPENBLAS/include"
  cp -f libopenblas.so "$OPENBLAS/lib/"
  cp -f cblas.h "$OPENBLAS/include/" 2>/dev/null || true
  cat > "$OPENBLAS/lib/pkgconfig/openblas.pc" <<EOF
prefix=$OPENBLAS
libdir=\${prefix}/lib
includedir=\${prefix}/include
Name: openblas
Description: OpenBLAS (cross-built for OpenHarmony)
Version: 0.3.28
Libs: -L\${libdir} -lopenblas
Cflags: -I\${includedir}
EOF
  cp -f "$OPENBLAS/lib/pkgconfig/openblas.pc" "$OPENBLAS/lib/pkgconfig/blas.pc"
  sed 's/Name: openblas/Name: lapack/' "$OPENBLAS/lib/pkgconfig/openblas.pc" \
    > "$OPENBLAS/lib/pkgconfig/lapack.pc"
  echo "== OpenBLAS ok"
fi

# ---------- 2) 运行期替身库 ----------
build_stubs() {
  "$CLANG" --sysroot="$TC/sysroot" -c -O2 -fPIC -o "$WORK/gfortran-rt-stub.o" "$SHIM/gfortran-rt-stub.c"
  "$CLANG" --sysroot="$TC/sysroot" -shared -fuse-ld=lld -o "$WORK/libgfortran.so.5" \
    -Wl,--whole-archive "$WORK/gfortran-rt-stub.o" -Wl,--no-whole-archive \
    -Wl,-soname,libgfortran.so.5 -lm
  "$CLANG" --sysroot="$TC/sysroot" -shared -fuse-ld=lld -O2 -fPIC -o "$WORK/libmvec.so.1" \
    "$SHIM/libmvec-stub.c" -lm -Wl,-soname,libmvec.so.1
}
build_stubs
echo "== stubs ok"

# ---------- 3) 工具包装器 ----------
cat > "$WORK/bin/ohos-fc" <<EOS
#!/bin/bash
# 编译用交叉 gfortran，链接用 OHOS clang（否则会 DT_NEEDED glibc 版 libgfortran）
TC=$TC
GF=$GF
CLANG=$CLANG
RTSTUB=$WORK/gfortran-rt-stub.o
compile_only=0; srcs=(); others=()
for a in "\$@"; do
  case "\$a" in
    -c|-S|-E|-fsyntax-only) compile_only=1; others+=("\$a") ;;
    -fallow-argument-mismatch|-fno-second-underscore|-frecursive|-fimplicit-none) ;;
    *.f|*.f90|*.f95|*.f03|*.f08|*.F|*.F90|*.for) srcs+=("\$a") ;;
    *) others+=("\$a") ;;
  esac
done
if [ "\$compile_only" = "1" ] || [ \${#srcs[@]} -eq 0 ]; then exec "\$GF" "\$@"; fi
tmp=\$(mktemp -d); objs=()
for s in "\${srcs[@]}"; do
  o="\$tmp/\$(basename "\$s").o"
  "\$GF" -c -fPIC -fallow-argument-mismatch "\$s" -o "\$o" || exit 1
  objs+=("\$o")
done
exec "\$CLANG" --sysroot="\$TC/sysroot" -fuse-ld=lld -Wl,--allow-shlib-undefined \
  "\${others[@]}" "\${objs[@]}" "\$RTSTUB" -lm
EOS
chmod +x "$WORK/bin/ohos-fc"
printf '#!/bin/sh\nexec "%s" -P -m numpy.f2py "$@"\n' "$HOSTPY" > "$WORK/bin/f2py"
chmod +x "$WORK/bin/f2py"

# ---------- 3b) 目标平台 python 包装器 ----------
# meson 用 `python` 的 sysconfig 推导扩展名。宿主 python 报的是 darwin，产物会变成
# `*.cpython-312-darwin.so`，跟目标解释器的 `-gnu` 后缀对不上。这里用 sitecustomize
# 把几个关键项覆写成目标值，再 exec 真 python。
mkdir -p "$WORK/pywrap"
cat > "$WORK/pywrap/sitecustomize.py" <<'EOP'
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
        d = dict(_origvars())
        d.update(_OV)
        return d
    if len(args) == 1:
        return _OV.get(args[0], _origvars(args[0]))
    return tuple(_OV.get(n, _origvars(n)) for n in args)


_sc.get_config_vars = _get_config_vars
_sc.get_platform = lambda: 'linux-aarch64'
EOP
cat > "$WORK/bin/target-python" <<EOS
#!/bin/sh
# 注意：PYTHONPATH 末尾不能留空项（"a:" 里的空串等于 cwd），
# 否则 meson 在 scipy/ 目录下调 f2py 时 `import signal` 会命中源码树。
if [ -n "\$PYTHONPATH" ]; then
  PYTHONPATH="$WORK/pywrap:\$PYTHONPATH"
else
  PYTHONPATH="$WORK/pywrap"
fi
export PYTHONPATH
exec "$HOSTPY" "\$@"
EOS
chmod +x "$WORK/bin/target-python"
# meson 是通过 `find_installation('python3')` 找解释器的，光有 target-python 不够，
# 还得把 `python` / `python3` 都指向包装器，并把 $WORK/bin 放到 PATH 最前面。
cp -f "$WORK/bin/target-python" "$WORK/bin/python3"
cp -f "$WORK/bin/target-python" "$WORK/bin/python"
chmod +x "$WORK/bin/python3" "$WORK/bin/python"

# ---------- 4) scipy ----------
cd "$WORK"
if [ ! -d "scipy-$VER" ]; then
  URL=$(curl -s "https://pypi.org/pypi/scipy/$VER/json" | \
    $HOSTPY -c "import sys,json;d=json.load(sys.stdin);print([u['url'] for u in d['urls'] if u['packagetype']=='sdist'][0])")
  curl -sL -o "scipy.tar.gz" "$URL"; tar xzf scipy.tar.gz
fi
cd "scipy-$VER"
cat > "$WORK/scipy-cross.txt" <<EOF
[binaries]
c = '$CLANG'
cpp = '$CXX'
ar = '$AR'
ranlib = '$RANLIB'
strip = '$STRIP'
fortran = '$WORK/bin/ohos-fc'
fc = '$WORK/bin/ohos-fc'
pkgconfig = 'pkg-config'
python = '$WORK/bin/target-python'

[built-in options]
c_args = ['--sysroot=$TC/sysroot', '-O2', '-fPIC', '-I$PYINC', '-I$OPENBLAS/include']
cpp_args = ['--sysroot=$TC/sysroot', '-O2', '-fPIC', '-I$PYINC', '-I$OPENBLAS/include']
fortran_args = ['-fPIC', '-fallow-argument-mismatch', '-fno-strict-aliasing']
c_link_args = ['--sysroot=$TC/sysroot', '-fuse-ld=lld', '-L$PYLIB', '-L$OPENBLAS/lib', '-Wl,--allow-shlib-undefined']
cpp_link_args = ['--sysroot=$TC/sysroot', '-fuse-ld=lld', '-L$PYLIB', '-L$OPENBLAS/lib', '-Wl,--allow-shlib-undefined']
fortran_link_args = ['-L$PYLIB', '-L$OPENBLAS/lib', '-lopenblas', '-lm', '-Wl,--allow-shlib-undefined']

[properties]
needs_exe_wrapper = true

[host_machine]
system = 'linux'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
EOF

rm -rf builddir scipy-dest
PATH="$WORK/bin:$PATH" PKG_CONFIG_ALLOW_CROSS=1 \
  "$WORK/bin/target-python" -m mesonbuild.mesonmain setup builddir --cross-file "$WORK/scipy-cross.txt" \
  --prefix="$WORK/scipy-prefix" -Dbuildtype=release -Doptimization=2 -Dfortran_std=none \
  -Dblas=openblas -Dlapack=openblas > "$WORK/meson-setup.log" 2>&1 || {
    echo "meson setup 失败"; tail -40 "$WORK/meson-setup.log"; exit 4; }
# numpy 的 pxd 必须在 build 根，否则 cimport numpy 找不到
NPDIR=$($HOSTPY -c 'import numpy,os;print(os.path.dirname(numpy.__file__))')
mkdir -p builddir/numpy
( cd "$NPDIR" && find . -name '*.pxd' | while read -r f; do
    mkdir -p "$WORK/scipy-$VER/builddir/numpy/$(dirname "$f")"
    cp -f "$NPDIR/$f" "$WORK/scipy-$VER/builddir/numpy/$f"; done )
PATH="$WORK/bin:$PATH" ninja -C builddir -j"$JOBS" > "$WORK/ninja.log" 2>&1 || {
    echo "编译失败"; tail -40 "$WORK/ninja.log"; exit 5; }
PATH="$WORK/bin:$PATH" DESTDIR="$WORK/scipy-dest" \
  "$WORK/bin/target-python" -m mesonbuild.mesonmain install -C builddir > "$WORK/install.log" 2>&1

echo "== scipy 构建完成"
find "$WORK/scipy-dest" -name '*.so' | wc -l
