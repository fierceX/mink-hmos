#!/usr/bin/env bash
#
# 重建 IEC（执行核 + shell 命令库 + CPython）——**不 vendor 源码**。
#
# 上游：https://github.com/zhubowen-bot/Guncat-Work-for-hmos
# 钉版：58d90582fa9f9af9e9b58b3b84d6a5495c078b7f（2026-11-15）
# 目标子目录：third_party/bettersh/iec
#
# 这个仓库同时携带 thirdparty/（约 1.1G 的第三方源码缓存：node / Python /
# git / openssl / curl / ncurses / pcre2 / libarchive / openssh …）。
# `git clone` 会一并拉下来，所以首次约 1.1G；之后不动。
#
# 用法：
#   ./build-iec.sh              # 已拉过就复用，直接编
#   IEC_REF=<sha> ./build-iec.sh   # 换版本
#
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)

# ---- 固定常量（实录值）-----------------------------------------------------
UPSTREAM=https://github.com/zhubowen-bot/Guncat-Work-for-hmos
IEC_REF=${IEC_REF:-58d90582fa9f9af9e9b58b3b84d6a5495c078b7f}
SRC=${IEC_SRC:-$HOME/ohos-build/iec-src}
IEC_ROOT=$SRC/third_party/bettersh/iec

export OHOS_SDK=${OHOS_SDK:-$HOME/Downloads/command-line-tools/sdk/default/openharmony}
export JOBS=${JOBS:-8}

step() { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }

step "1/3 取上游"
if [ -d "$SRC/.git" ]; then
    echo "  复用 $SRC（$(git -C "$SRC" rev-parse --short HEAD)）"
else
    mkdir -p "$(dirname "$SRC")"
    echo "  clone $UPSTREAM → $SRC（约 1.1G，首次较慢）"
    git clone -q "$UPSTREAM" "$SRC"
fi
# 必须真的切到钉版：切错版本编出来的产物对不上，而且不会报错。
if ! git -C "$SRC" checkout -q "$IEC_REF" 2>/dev/null; then
    echo "❌ 切不到 $IEC_REF（本地没这个 commit，且可能没有网络）" >&2
    echo "   已有版本：$(git -C "$SRC" rev-parse --short HEAD)" >&2
    exit 1
fi
GOT=$(git -C "$SRC" rev-parse HEAD)
[ "$GOT" = "$IEC_REF" ] || { echo "❌ HEAD 不等于钉版：$GOT != $IEC_REF" >&2; exit 1; }
[ -d "$IEC_ROOT" ] || { echo "上游里没有 third_party/bettersh/iec" >&2; exit 1; }
echo "  版本 $(git -C "$SRC" rev-parse --short HEAD) ✓"

step "2/3 检查工具链"
[ -x "$OHOS_SDK/native/llvm/bin/aarch64-unknown-linux-ohos-clang" ] \
    || { echo "缺 OHOS SDK：$OHOS_SDK" >&2; exit 1; }
echo "  SDK ok"

step "3/3 跑 15 步"
IEC_ROOT=$IEC_ROOT /opt/homebrew/bin/bash "$REPO/native-build/scripts/run-all-iec.sh"
