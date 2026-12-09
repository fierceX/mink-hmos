#!/usr/bin/env bash
#
# 全量重建：按依赖顺序跑完 native-build/scripts/ 下的所有构建脚本。
#
# 用法：
#   ./build-all.sh              # 用已有源码树（快）
#   ./build-all.sh --clean      # 先删各包的 build 目录，从零编（慢，但才是真复现）
#
# 失败不中断，最后汇总。
#
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG=${LOG:-/tmp/ohos-build-all-$(date +%Y%m%d-%H%M%S)}
mkdir -p "$LOG"

CLEAN=0
[ "${1:-}" = "--clean" ] && CLEAN=1

if [ "$CLEAN" = "1" ]; then
    echo "== 清理构建产物（保留源码）=="
    for d in \
        "$HOME/ohos-build/mupdfsrc/mupdf-1.28.6-source/build" \
        "$HOME/ohos-build/mupdf/pymupdf-2.2/src/build" \
        "$HOME/ohos-build/crys/cryptography-46.0.7/target" \
        "$HOME/ohos-build/crys/cryptography-46.0.7/src/rust/target" \
        "/Volumes/IECCS/np/numpy-2.5.5/builddir" \
        "/Volumes/IECCS/pd/pandas-3.1.2/builddir" \
        "$HOME/ohos-py-scipy-mac/scipy-1.18.1/builddir" \
        "$HOME/ohos-build/cks/contourpy-1.4.0/builddir" \
        "$HOME/ohos-build/mpl/matplotlib-3.11.2/builddir" \
        "/Volumes/IECCS/lxml/lxml-6.2.1/build" \
        "/Volumes/IECCS/img/pillow-src/build" \
        "$HOME/ohos-build/iec-src/third_party/bettersh/iec/build" \
        ; do
        [ -e "$d" ] && rm -rf "$d" && echo "  清 $d"
    done
fi

# ---- 前置校验：只查**真正拉不到**的东西 ----
# 前置：宿主工具链 + 目标 Python 头文件，这三样没有上游可下。
# （ccwrap.sh 已入库到 native-build/scripts/，不再依赖外置卷）
REQUIRED=(
    "/Volumes/IECCS/np/venv/bin/python"
    "/Volumes/IECCS/np/cross-np.txt"
    "/Volumes/IECCS/py/pyheaders-rt/python-headers/Python.h"
)
missing=()
for p in "${REQUIRED[@]}"; do [ -e "$p" ] || missing+=("$p"); done
if [ ${#missing[@]} -gt 0 ]; then
    echo "❌ 缺以下路径，构建无法开始：" >&2
    printf '   %s\n' "${missing[@]}" >&2
    echo "   这三样是宿主 venv / meson 交叉文件 / 目标 Python.h，没有上游可下。" >&2
    exit 1
fi
echo "== 前置校验通过（${#REQUIRED[@]} 个路径）=="

# 依赖在前：OpenSSL 是 cryptography 的前置；lxml/pillow 的图像/XML 依赖各自独立。
STEPS=(
    build-openssl-shared.sh
    build-lxml-deps.sh
    build-pillow-deps.sh
    build-numpy.sh
    build-pandas.sh
    build-scipy.sh
    build-contourpy.sh
    build-kiwisolver.sh
    build-matplotlib.sh
    build-lxml.sh
    build-pillow.sh
    build-pymupdf-ohos.sh
    build-cryptography.sh
)

# IEC（执行核 + shell 命令库 + CPython）耗时长、产物不落在 libs/ 里，
# 默认包含但可用 SKIP_IEC=1 跳过。
[ "${SKIP_IEC:-0}" = "1" ] || STEPS+=(build-iec.sh)

: > "$LOG/summary.txt"
fail=0
for s in "${STEPS[@]}"; do
    name="${s%.sh}"
    log="$LOG/$name.log"
    start=$(date +%s)
    printf '>>> %-26s START %s\n' "$name" "$(date +%H:%M:%S)" | tee -a "$LOG/summary.txt"
    ( cd "$HERE" && bash "$s" ) > "$log" 2>&1
    rc=$?
    dur=$(( $(date +%s) - start ))
    if [ $rc -eq 0 ]; then
        printf '    %-26s OK    %ss\n' "$name" "$dur" | tee -a "$LOG/summary.txt"
    else
        fail=$((fail + 1))
        printf '    %-26s FAIL  %ss  (rc=%d, 见 %s)\n' "$name" "$dur" "$rc" "$log" | tee -a "$LOG/summary.txt"
    fi
done

printf '>>> DONE  %s  失败 %d 个\n' "$(date +%H:%M:%S)" "$fail" | tee -a "$LOG/summary.txt"
echo "日志目录: $LOG"
