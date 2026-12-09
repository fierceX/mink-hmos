#!/usr/bin/env bash
#
# 交叉编译 kiwisolver 1.5.1（OHOS arm64）。
#
# 这是**实录脚本**：不用 setuptools。原因是 setuptools 在 macOS 宿主上会把
# `-bundle -undefined dynamic_lookup` 这些 Darwin 链接参数硬塞进来，产物链不上
# OHOS 的 libc。所以这里手工 clang++ 编 7 个 .cpp 再 -shared 链。
#
# 为什么必须从源码编：musllinux 轮子自带 GNU 的 libstdc++，和本应用的
# libc++_shared 同进程混用会 SIGSEGV（matplotlib 导入即崩就是这么来的）。
#
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)

# ---- 固定常量（实录值）-----------------------------------------------------
SDK=/Users/xialuyu/Downloads/command-line-tools/sdk/default/openharmony/native
WORK=$HOME/ohos-build/cks
SRC=$WORK/kiwisolver-1.5.1
PYH=/Volumes/IECCS/py/pyheaders-rt/python-headers
# kiwisolver 的 py 绑定 include <cppy/cppy.h>。cppy 是纯头文件包，
# 从宿主 venv 的 site-packages 里取即可。
SITE=/Volumes/IECCS/np/venv/lib/python3.12/site-packages/cppy/include
PYLIB=$REPO/app/entry/libs/arm64-v8a
OUT=$REPO/app/entry/libs/arm64-v8a/kiwisolver
VER=1.5.1
EXT="cpython-312-aarch64-linux-gnu.so"

CXX=$SDK/llvm/bin/aarch64-unknown-linux-ohos-clang++
STRIP=$SDK/llvm/bin/llvm-strip
SYS="--sysroot=$SDK/sysroot"

step() { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }

step "1/3 取源码"
if [ ! -d "$SRC" ]; then
    mkdir -p "$WORK"
    cd "$WORK"
    curl -sL --fail -o kiwisolver.tar.gz \
        "https://files.pythonhosted.org/packages/source/k/kiwisolver/kiwisolver-${VER}.tar.gz"
    tar xzf kiwisolver.tar.gz
fi

step "2/3 编译 7 个 .cpp"
# 头文件在 py/src（绑定层）与 kiwi/（求解器本体）两处。
cd "$SRC"
OBJ=$WORK/obj
rm -rf "$OBJ"; mkdir -p "$OBJ"
for f in strength constraint term variable kiwisolver expression solver; do
    $CXX $SYS -O2 -fPIC -std=c++17 -Ipy/src -I. -I"$PYH" -I"$SITE" \
        -c "py/src/$f.cpp" -o "$OBJ/$f.o"
done

step "3/3 链接"
# 依赖应当是 libpython3.12.so + libc++_shared.so + libc.so，不应出现 libstdc++。
$CXX $SYS -shared -fPIC -o "$OBJ/_cext.$EXT" "$OBJ"/*.o \
    -L"$PYLIB" -lpython3.12 -lc++_shared -lm
$STRIP --strip-unneeded "$OBJ/_cext.$EXT"

mkdir -p "$OUT"
install -m 755 "$OBJ/_cext.$EXT" "$OUT/"

step "产物与依赖"
ls -lh "$OUT/_cext.$EXT"
$SDK/llvm/bin/llvm-readelf -d "$OUT/_cext.$EXT" | grep NEEDED
