#!/usr/bin/env bash
#
# 交叉编译 cryptography 46.0.7（OHOS arm64）的 Rust 扩展。
#
# 这是**实录脚本**。这个包比其它包都麻烦，因为它有两层：
#   1. Rust 侧（cryptography-rust）：cargo 直接编出 cdylib；
#   2. OpenSSL：openssl-sys 需要在构建期找到 **aarch64-ohos 的 OpenSSL**。
#      这里用 build-openssl-shared.sh 编好的**共享版**——已部署的
#      `_rust.abi3.so` 的 NEEDED 就是 libssl.so.3 / libcrypto.so.3，
#      所以运行期这两个 .so 也必须随包带上。
#
# 三个必须的开关：
#   * CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER —— cargo 默认用 cc，不认识 ohos target；
#   * RUSTFLAGS 里的 --sysroot / -fuse-ld=lld / -L$OSSL/lib —— 交给最终链接；
#   * OPENSSL_DIR —— openssl-sys 的 build script 靠它找头文件和库。
#
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)

# ---- 固定常量（实录值）-----------------------------------------------------
SDK=/Users/xialuyu/Downloads/command-line-tools/sdk/default/openharmony/native
SRC=$HOME/ohos-build/crys/cryptography-46.0.7
OSSL=/Users/xialuyu/Documents/code/guncat-build/ossl-py/ossl-shared/usr
PYLIB=$REPO/app/entry/libs/arm64-v8a
TARGET=aarch64-unknown-linux-ohos
OUT=$REPO/app/entry/libs/arm64-v8a/cryptography/hazmat/bindings
VER=46.0.7

CLANG=$SDK/llvm/bin/aarch64-unknown-linux-ohos-clang
CXX=$SDK/llvm/bin/aarch64-unknown-linux-ohos-clang++
SYSROOT=$SDK/sysroot
STRIP=$SDK/llvm/bin/llvm-strip

step() { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }

step "1/3 检查 OpenSSL"
if [ ! -f "$OSSL/lib/libssl.so" ]; then
    echo "  缺共享 OpenSSL，先跑 build-openssl-shared.sh"
    "$(dirname "${BASH_SOURCE[0]}")/build-openssl-shared.sh"
fi
[ -f "$OSSL/lib/libssl.so" ] || { echo "仍缺 $OSSL/lib/libssl.so" >&2; exit 1; }

step "2/3 cargo build"
if [ ! -d "$SRC" ]; then
    # 与其它包保持一致：缺源码就自己下，不直接报错。
    echo "  下载 cryptography ${VER} sdist"
    mkdir -p "$(dirname "$SRC")"
    curl -sL --fail -o "$SRC.tar.gz" \
        "https://files.pythonhosted.org/packages/source/c/cryptography/cryptography-${VER}.tar.gz"
    tar -xzf "$SRC.tar.gz" -C "$(dirname "$SRC")"
fi
[ -d "$SRC" ] || { echo "缺源码树 $SRC" >&2; exit 1; }
cd "$SRC/src/rust"

export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER="$CLANG"
export CC_aarch64_unknown_linux_ohos="$CLANG"
export CXX_aarch64_unknown_linux_ohos="$CXX"
export CFLAGS_aarch64_unknown_linux_ohos="--sysroot=$SYSROOT"
export CXXFLAGS_aarch64_unknown_linux_ohos="--sysroot=$SYSROOT"
export OPENSSL_DIR="$OSSL"
export OPENSSL_LIB_DIR="$OSSL/lib"
export OPENSSL_INCLUDE_DIR="$OSSL/include"
# 共享版：不要 openssl-sys 去静态链。
export OPENSSL_STATIC=0
# cryptography-cffi 的 build.rs 会跑 build_openssl.py，它 `import cffi`。
# 构建脚本默认用 `python`，指向宿主 venv 才能拿到 cffi。
export PYTHON=/Volumes/IECCS/np/venv/bin/python
# build.rs 里也可能直接调 `python`/`python3`，PATH 一并不了。
export PATH="/Volumes/IECCS/np/venv/bin:$PATH"
# PyO3 交叉编译：它不会自己去猜目标 Python，必须告诉它版本和 libpython 所在目录。
# 不设这两项就报 “PYO3_CROSS_PYTHON_VERSION or an abi3-py3* feature must be specified”。
export PYO3_CROSS=1
export PYO3_CROSS_PYTHON_VERSION=3.12
# 关键：**不要**提供 `_sysconfigdata`。目标 CPython 是按静态库编的，
# 那份 sysconfigdata 里 LDLIBRARY=libpython3.12.a，PyO3 读至此处会去找静态库，
# 报 `could not find native static library python3.12`。不提供则回退到默认（共享），
# 配合 RUSTFLAGS 里的 -L + -lpython3.12 就对了——这也是当初跑通时的状态。
unset PYO3_CROSS_LIB_DIR
# 注意：--sysroot 只能作为 **链接参数** 传给 rustc（-Clink-arg=）。
# 直接写裸的 `--sysroot=` 会改变 rustc 查找 std 的位置，报
# “the aarch64-unknown-linux-ohos target may not be installed”。
export RUSTFLAGS="-Clink-arg=--sysroot=$SYSROOT \
-Clink-arg=-fuse-ld=lld \
-Clink-arg=-L$PYLIB \
-Clink-arg=-lpython3.12 \
-Clink-arg=-L$OSSL/lib"

cargo build --release --target "$TARGET"

step "3/3 安装"
SO=$SRC/src/rust/target/$TARGET/release/libcryptography_rust.so
# workspace 根在 $SRC，cargo 也可能把 target 放在那层，两处都认。
[ -f "$SO" ] || SO=$SRC/target/$TARGET/release/libcryptography_rust.so
[ -f "$SO" ] || { echo "cargo 没产出 $SO" >&2; exit 1; }
mkdir -p "$OUT"
$STRIP --strip-unneeded "$SO"
install -m 755 "$SO" "$OUT/_rust.abi3.so"

step "产物与依赖"
ls -lh "$OUT/_rust.abi3.so"
$SDK/llvm/bin/llvm-readelf -d "$OUT/_rust.abi3.so" | grep NEEDED
echo
echo "注意：运行期需要 libssl.so.3 / libcrypto.so.3 随包带上（来自 $OSSL/lib）。"
