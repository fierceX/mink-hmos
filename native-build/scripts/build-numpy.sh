#!/usr/bin/env bash
#
# 交叉编译 numpy 2.5.5（OHOS arm64）。
#
# 这是**实录脚本**：meson 的选项与交叉文件取自实际跑通的
# `builddir/meson-private/cmd_line.txt` 和 `/Volumes/IECCS/np/cross-np.txt`。
#
# 关键点：
#   * 不链 BLAS（`-Dallow-noblas=true`）：手机侧只用到 ndarray 本身，
#     scipy 才需要 BLAS。
#   * meson 不认 cross file 里的 `cython` 键，必须在 PATH 里能找到 cython，
#     所以 venv 的 bin 放最前。
#   * 产物后缀是宿主的 `cpython-312-darwin.so`，设备要 `aarch64-linux-gnu`，
#     安装后统一改名。
#
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)

# ---- 固定常量（实录值）-----------------------------------------------------
NP=/Volumes/IECCS/np
PY=$NP/venv/bin/python
SRC=$NP/numpy-2.5.5
STAGE=$NP/stage
CROSS=$NP/cross-np.txt
VER=2.5.5

export PATH="$NP/venv/bin:/opt/homebrew/bin:$PATH"

step() { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }

step "1/4 取源码"
if [ ! -d "$SRC" ]; then
    cd "$NP"
    curl -sL --fail -o numpy.tar.gz \
        "https://files.pythonhosted.org/packages/source/n/numpy/numpy-${VER}.tar.gz"
    tar xzf numpy.tar.gz
fi

step "2/4 meson setup"
cd "$SRC"
rm -rf builddir
"$PY" vendored-meson/meson/meson.py setup builddir \
    --cross-file "$CROSS" \
    --buildtype release \
    -Dallow-noblas=true

step "3/4 编译"
ninja -C builddir

step "4/4 安装并改后缀"
rm -rf "$STAGE"
DESTDIR="$STAGE" "$PY" vendored-meson/meson/meson.py install -C builddir

n=0
while IFS= read -r f; do
    mv "$f" "${f%.cpython-312-darwin.so}.cpython-312-aarch64-linux-gnu.so"
    n=$((n + 1))
done < <(find "$STAGE" -name '*.cpython-312-darwin.so')
echo "  改名 $n 个扩展"

step "产物"
find "$STAGE" -name '*.so' | head -5
echo "  $(find "$STAGE" -name '*.so' | wc -l | tr -d ' ') 个扩展，$(du -sh "$STAGE" | cut -f1)"
echo
echo "下一步：把 $STAGE/usr/local/lib/python3.12/site-packages/numpy 拷进 extras 暂存目录"
