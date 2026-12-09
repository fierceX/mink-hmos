#!/usr/bin/env bash
#
# 交叉编译 matplotlib 3.11.2（OHOS arm64）。
#
# 这是**实录脚本**：meson 选项与交叉文件取自实际构建目录的
# `builddir/meson-private/cmd_line.txt` 与 `$HOME/ohos-build/mplb/cross.txt`。
#
# 两个关键开关：
#   * `--wrap-mode=forcefallback`：强制用源码树里的 subprojects，不走网络下载。
#     freetype / harfbuzz / qhull / libraqm / sheenbidi 全由 meson 子项目自动构建，
#     所以不需要额外准备这些库。
#   * `MPLCONFIGDIR` 在**运行期**才需要（设备上设到应用缓存目录），构建期无关。
#
# 产物是 8 个扩展（含 backends/ 下两个），全部静态链 freetype 等，
# 只依赖 libc++_shared + libc。
#
# 注意：matplotlib 3.9 时代的 `_ttconv` 扩展在 3.11 已从源码树删除，构建不会再产出。
# 包里如果还留着旧的 `_ttconv*.so`，是 3.9 的残留，可以删。
#
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)

# ---- 固定常量（实录值）-----------------------------------------------------
SDK=/Users/xialuyu/Downloads/command-line-tools/sdk/default/openharmony/native
WORK=$HOME/ohos-build/mpl
SRC=$WORK/matplotlib-3.11.2
PYH=/Volumes/IECCS/py/pyheaders-rt/python-headers
PY=/Volumes/IECCS/np/venv/bin/python
CROSS=$HOME/ohos-build/mplb/cross.txt
VER=3.11.2

export PATH="/Volumes/IECCS/np/venv/bin:/opt/homebrew/bin:$PATH"

# ---- pybind11 版本（仅记录，不设限）-----------------------------------------
# 曾经以为 2.x 编出的 ft2font 必崩，后来用 T99 的 hap 反向对齐才发现：
# 真正的变量是链接参数（见下面 c_link_args 的 `-lpython3.12`），两个
# pybind11 版本都能用。所以这里只打印版本，不做门禁。
_pb=$("$PY" -c 'import pybind11; print(pybind11.__version__)' 2>/dev/null || echo "missing")
export MPL_PYBIND11=$_pb

step() { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }

step "0/4 检查 pybind11"
echo "  pybind11 ${_pb}"

step "1/4 取源码"
if [ ! -d "$SRC" ]; then
    mkdir -p "$WORK"
    cd "$WORK"
    curl -sL --fail -o mpl.tar.gz \
        "https://files.pythonhosted.org/packages/source/m/matplotlib/matplotlib-${VER}.tar.gz"
    tar xzf mpl.tar.gz
fi

step "2/4 交叉文件"
mkdir -p "$(dirname "$CROSS")"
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
c_link_args = ['--sysroot=$SDK/sysroot', '-fuse-ld=lld', '-L$REPO/app/entry/libs/arm64-v8a', '-lpython3.12']
cpp_link_args = ['--sysroot=$SDK/sysroot', '-fuse-ld=lld', '-L$REPO/app/entry/libs/arm64-v8a', '-lpython3.12']

[properties]
needs_exe_wrapper = true

[host_machine]
system = 'linux'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
EOF

step "3/4 meson setup + ninja（含 5 个子项目）"
cd "$SRC"
rm -rf builddir
"$PY" -m mesonbuild.mesonmain setup builddir \
    --cross-file "$CROSS" --buildtype release --wrap-mode=forcefallback
ninja -C builddir

step "4/4 收集"
OUT=$REPO/app/entry/libs/arm64-v8a/matplotlib
rm -rf "$OUT"; mkdir -p "$OUT"
n=0
while IFS= read -r f; do
    base=$(basename "$f")
    base=${base/.cpython-312-darwin.so/.cpython-312-aarch64-linux-gnu.so}
    # 这两个在 matplotlib 里属于子包 matplotlib.backends，其余在顶层。
    case "$base" in
        _backend_agg.*|_tkagg.*) sub=backends ;;
        *)                       sub=.        ;;
    esac
    mkdir -p "$OUT/$sub"
    install -m 755 "$f" "$OUT/$sub/$base"
    n=$((n + 1))
done < <(find builddir -name '*.cpython-312-darwin.so')
echo "  收集 $n 个扩展"
find "$OUT" -name '*.so' | sed "s|$OUT/||" | sort
echo
echo "下一步：纯 Python 部分 + mpl-data 进 extras，.so 进 libs，"
echo "        运行期需设 MPLCONFIGDIR（sitecustomize.py 里已 setdefault）"
