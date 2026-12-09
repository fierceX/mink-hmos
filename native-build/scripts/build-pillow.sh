#!/usr/bin/env bash
#
# 交叉编译 Pillow 13.0.0（OHOS arm64）。
#
# 前置：先跑 build-pillow-deps.sh（静态 libjpeg-turbo / libpng / freetype）。
#
# 这是**实录脚本**：CC/LDSHARED 用 ccwrap.sh 包一层，剔掉 distutils 在 darwin 上
# 无条件追加的 `-isysroot <SDK>` 和 `-I<SDK>/usr/include`（目标 clang 读到宿主
# SDK 的 sys/cdefs.h 会报 "Unsupported architecture"）。
#
# 依赖发现靠 CPATH / LIBRARY_PATH：Pillow 的 setup.py 用
# `self.compiler.library_dirs` 找库，而 distutils 会把这两个变量并进去。
#
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)

# ---- 固定常量（实录值）-----------------------------------------------------
SDK=/Users/xialuyu/Downloads/command-line-tools/sdk/default/openharmony/native
W=/Volumes/IECCS/img
PREFIX=$W/prefix
SRC=$W/pillow-src
PY=/Volumes/IECCS/np/venv/bin/python
PYLIB=$REPO/app/entry/libs/arm64-v8a
OUT=$PYLIB/PIL
VER=13.0.0

CLANG=$SDK/llvm/bin/aarch64-unknown-linux-ohos-clang
WRAP=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ccwrap.sh
SYS="--sysroot=$SDK/sysroot"

step() { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }

step "1/4 检查静态依赖"
if [ ! -f "$PREFIX/lib/libjpeg.a" ] || [ ! -f "$PREFIX/lib/libfreetype.a" ]; then
    echo "  缺静态库，先跑 build-pillow-deps.sh"
    "$(dirname "${BASH_SOURCE[0]}")/build-pillow-deps.sh"
fi

step "2/4 取源码"
if [ ! -d "$SRC" ]; then
    cd "$W"
    curl -sL --fail -o pil.tar.gz \
        "https://files.pythonhosted.org/packages/source/p/pillow/pillow-${VER}.tar.gz"
    tar xzf pil.tar.gz && mv "pillow-${VER}" pillow-src
fi

step "3/4 编译扩展"
cd "$SRC"
rm -rf build
export CC="$WRAP $CLANG $SYS -O2 -fPIC"
export LDSHARED="$WRAP $CLANG $SYS -shared -L$PREFIX/lib -L$PYLIB -lpython3.12 -I$PREFIX/include -I$PREFIX/include/freetype2"
export CPATH="$PREFIX/include:$PREFIX/include/freetype2"
export LIBRARY_PATH="$PREFIX/lib:$PYLIB"
# 关键：不让 pkg-config 看到 Homebrew 的 .pc，否则会把 libtiff / openjpeg /
# imagequant / xcb 这些宿主库链进来（已部署的 _imaging 只依 libz + libc）。
export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig"
export PKG_CONFIG_PATH=""
# build_clib 会把 libImaging 打成一个静态库，build_ext 链它；单独 build_ext 不会代跑。
"$PY" setup.py build_clib build_ext --inplace \
    --disable-avif --disable-webp --disable-lcms --disable-raqm \
    --disable-tiff --disable-jpeg2000 --disable-imagequant --disable-xcb

step "4/4 收集"
rm -rf "$OUT"; mkdir -p "$OUT"
n=0
while IFS= read -r f; do
    base=$(basename "$f")
    base=${base/.cpython-312-darwin.so/.cpython-312-aarch64-linux-gnu.so}
    install -m 755 "$f" "$OUT/$base"
    n=$((n + 1))
done < <(find src/PIL -name '*.cpython-312-darwin.so')
echo "  收集 $n 个扩展"
ls -1 "$OUT"
