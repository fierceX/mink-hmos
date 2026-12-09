#!/usr/bin/env bash
#
# 交叉编译 contourpy 1.4.0（OHOS arm64）。
#
# 这是**实录脚本**：meson 选项与交叉文件取自实际构建目录的
# `builddir/meson-private/cmd_line.txt` 与 `$HOME/ohos-build/mplb/cross.txt`。
#
# 为什么必须从源码编：musllinux 轮子自带 GNU libstdc++，与 libc++_shared 冲突。
#
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)

# ---- 固定常量（实录值）-----------------------------------------------------
SDK=/Users/xialuyu/Downloads/command-line-tools/sdk/default/openharmony/native
WORK=$HOME/ohos-build/cks
SRC=$WORK/contourpy-1.4.0
PYH=/Volumes/IECCS/py/pyheaders-rt/python-headers
PYLIB=$REPO/app/entry/libs/arm64-v8a
PY=/Volumes/IECCS/np/venv/bin/python
CROSS=$WORK/contourpy-cross.txt
VER=1.4.0

export PATH="/Volumes/IECCS/np/venv/bin:/opt/homebrew/bin:$PATH"

step() { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }

step "1/4 取源码"
if [ ! -d "$SRC" ]; then
    mkdir -p "$WORK"
    cd "$WORK"
    curl -sL --fail -o contourpy.tar.gz \
        "https://files.pythonhosted.org/packages/source/c/contourpy/contourpy-${VER}.tar.gz"
    tar xzf contourpy.tar.gz
fi

step "2/4 交叉文件"
cat > "$CROSS" <<EOF
[binaries]
c = '$SDK/llvm/bin/aarch64-unknown-linux-ohos-clang'
cpp = '$SDK/llvm/bin/aarch64-unknown-linux-ohos-clang++'
ar = '$SDK/llvm/bin/llvm-ar'
ranlib = '$SDK/llvm/bin/llvm-ranlib'
strip = '$SDK/llvm/bin/llvm-strip'
pkgconfig = '/opt/homebrew/bin/pkg-config'
python = '$PY'

[built-in options]
c_args = ['--sysroot=$SDK/sysroot', '-O2', '-fPIC', '-I$PYH']
cpp_args = ['--sysroot=$SDK/sysroot', '-O2', '-fPIC', '-I$PYH']
c_link_args = ['--sysroot=$SDK/sysroot', '-fuse-ld=lld']
cpp_link_args = ['--sysroot=$SDK/sysroot', '-fuse-ld=lld']

[properties]
needs_exe_wrapper = true

[host_machine]
system = 'linux'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
EOF

step "3/4 meson setup + ninja"
cd "$SRC"
rm -rf builddir
"$PY" -m mesonbuild.mesonmain setup builddir \
    --cross-file "$CROSS" --buildtype release
ninja -C builddir

step "4/4 收集"
OUT=$REPO/app/entry/libs/arm64-v8a/contourpy
rm -rf "$OUT"; mkdir -p "$OUT"
# meson 产物名带宿主后缀，统一改成设备期望的 aarch64-linux-gnu。
n=0
while IFS= read -r f; do
    base=$(basename "$f")
    base=${base/.cpython-312-darwin.so/.cpython-312-aarch64-linux-gnu.so}
    install -m 755 "$f" "$OUT/$base"
    n=$((n + 1))
done < <(find builddir -name '_contourpy*.so' -o -name '*.cpython-312-*.so')
echo "  收集 $n 个扩展"
ls -lh "$OUT"
