#!/usr/bin/env bash
#
# 交叉编译共享版 OpenSSL 3.0.15（OHOS arm64）。
#
# 这是**实录脚本**：参数取自实际跑通的构建目录里的 `configdata.pm`，逐字还原。
#
# 为什么需要它：IEC 的 `optional/build_openssl.sh` 产的是**静态** libssl.a/libcrypto.a，
# 供命令库链进去用。但 Python 的 `_ssl` / `_hashlib` 是共享扩展，需要一份**共享**
# libssl.so.3 / libcrypto.so.3 供运行期 DT_NEEDED。
#
# 用法：./build-openssl-shared.sh [--clean]
#
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)

# ---- 固定常量（实录值）-----------------------------------------------------
SDK=/Users/xialuyu/Downloads/command-line-tools/sdk/default/openharmony/native
WORK=/Users/xialuyu/Documents/code/guncat-build/ossl-py
SRC=$WORK/openssl-3.0.15
OUT=$WORK/ossl-shared
VER=3.0.15

CC=$SDK/llvm/bin/aarch64-unknown-linux-ohos-clang
SYS="--sysroot=$SDK/sysroot"

step() { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }

mkdir -p "$WORK"

if [ "${1:-}" = "--clean" ]; then
    rm -rf "$SRC" "$OUT"
fi

step "1/4 取源码"
if [ ! -d "$SRC" ]; then
    cd "$WORK"
    curl -sL --fail -o openssl.tar.gz \
        "https://www.openssl.org/source/openssl-${VER}.tar.gz"
    tar xzf openssl.tar.gz
fi

step "2/4 configure（共享）"
# 与静态版的唯一差别是 `shared`；其余开关与 IEC 的 build_openssl.sh 保持一致，
# 这样两边的 ABI/特性集相同，避免同一个进程里出现两套 OpenSSL 语义。
[ -d "$SRC" ] || { echo "源码没解压到 $SRC" >&2; exit 1; }
cd "$SRC"
./Configure linux-aarch64 \
    --prefix=/usr --openssldir=/etc/ssl \
    shared \
    no-tests \
    --with-rand-seed=getrandom -D__MUSL__ \
    "$SYS" \
    -O2 -fPIC -fuse-ld=lld -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0 \
    CC="$CC"

step "3/4 编译"
# -j1：并行 make 在 perl 生成的部分头文件上会竞争，实测偶发失败。
make -j1 build_libs

step "4/4 安装"
rm -rf "$OUT"
make install_sw DESTDIR="$OUT"

step "产物"
find "$OUT" -name 'lib*.so*' | head -10
echo
echo "下一步：把 $OUT/usr/lib 下的 libssl.so.3 / libcrypto.so.3 放进"
echo "        app/entry/libs/arm64-v8a/（Python 的 _ssl、_hashlib 要它）"
