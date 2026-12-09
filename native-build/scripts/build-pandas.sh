#!/usr/bin/env bash
#
# 交叉编译 pandas 3.1.2（OHOS arm64）。
#
# 这是**实录脚本**：meson 选项与交叉文件取自实际构建目录的
# `builddir/meson-private/cmd_line.txt`（buildtype=release）与 `/Volumes/IECCS/np/cross-np.txt`。
#
# pandas 3.x 用 meson-python + Cython 生成 C 源码，产物有 40 多个扩展。
#
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)

# ---- 固定常量（实录值）-----------------------------------------------------
NP=/Volumes/IECCS/np
PY=$NP/venv/bin/python
WORK=/Volumes/IECCS/pd
SRC=$WORK/pandas-3.1.2
STAGE=$WORK/stage
CROSS=$NP/cross-np.txt
VER=3.1.2

export PATH="$NP/venv/bin:/opt/homebrew/bin:$PATH"

step() { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }

step "1/4 取源码"
if [ ! -d "$SRC" ]; then
    mkdir -p "$WORK"
    cd "$WORK"
    curl -sL --fail -o pd.tar.gz \
        "https://files.pythonhosted.org/packages/source/p/pandas/pandas-${VER}.tar.gz"
    tar xzf pd.tar.gz
fi

step "2/4 meson setup"
cd "$SRC"
rm -rf builddir
"$PY" -m mesonbuild.mesonmain setup builddir \
    --cross-file "$CROSS" --buildtype release

step "3/4 编译"
ninja -C builddir

step "4/4 安装并改后缀"
rm -rf "$STAGE"
DESTDIR="$STAGE" "$PY" -m mesonbuild.mesonmain install -C builddir

n=0
while IFS= read -r f; do
    mv "$f" "${f%.cpython-312-darwin.so}.cpython-312-aarch64-linux-gnu.so"
    n=$((n + 1))
done < <(find "$STAGE" -name '*.cpython-312-darwin.so')
echo "  改名 $n 个扩展"

step "产物"
echo "  $(find "$STAGE" -name '*.so' | wc -l | tr -d ' ') 个扩展，$(du -sh "$STAGE" | cut -f1)"
echo
echo "下一步：把 $STAGE/usr/local/lib/python3.12/site-packages/pandas 拷进 extras 暂存目录"
