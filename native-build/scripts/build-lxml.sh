#!/usr/bin/env bash
#
# 交叉编译 lxml 6.2.1（OHOS arm64）。
#
# 前置：先跑 build-lxml-deps.sh（编好静态 libxml2.a / libxslt.a 到 prefix/）。
#
# 这是**实录脚本**：lxml 的 setupinfo.py 通过 `XML2_CONFIG` / `XSLT_CONFIG` 两个
# 环境变量定位 xml2-config / xslt-config，用它们报出的 cflags/libs 链接。
# 静态前缀里只有 `.a`、没有 `.so`，所以 `-lxml2` 会自然静态链进去——
# 不需要额外的 STATIC 开关。
#
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)

# ---- 固定常量（实录值）-----------------------------------------------------
SDK=/Users/xialuyu/Downloads/command-line-tools/sdk/default/openharmony/native
W=/Volumes/IECCS/lxml
PREFIX=$W/prefix
PYINC=$W/pyinc
SRC=$W/lxml-6.2.1
PY=/Volumes/IECCS/np/venv/bin/python
OUT=$REPO/app/entry/libs/arm64-v8a/lxml
VER=6.2.1

CC="$SDK/llvm/bin/aarch64-unknown-linux-ohos-clang --sysroot=$SDK/sysroot -O2 -fPIC"
CXX="$SDK/llvm/bin/aarch64-unknown-linux-ohos-clang++ --sysroot=$SDK/sysroot -O2 -fPIC"
STRIP=$SDK/llvm/bin/llvm-strip

step() { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }

step "1/4 检查静态依赖"
if [ ! -f "$PREFIX/lib/libxml2.a" ] || [ ! -f "$PREFIX/lib/libxslt.a" ]; then
    echo "  缺静态库，先跑 build-lxml-deps.sh"
    "$(dirname "${BASH_SOURCE[0]}")/build-lxml-deps.sh"
fi

step "2/4 取源码"
if [ ! -d "$SRC" ]; then
    cd "$W"
    curl -sL --fail -o lx.tar.gz \
        "https://files.pythonhosted.org/packages/source/l/lxml/lxml-${VER}.tar.gz"
    tar xzf lx.tar.gz
fi

step "3/4 编译扩展"
cd "$SRC"
rm -rf build
# 这两个是 **命令行选项**（不是环境变量）：setupinfo.py 读 OPTION_WITH_XML2_CONFIG。
# libxslt 的 `make install` 没装 xslt-config，用源码树里生成的那份。
XSLT_CONFIG=$W/libxslt-1.1.42/xslt-config
# setuptools 在 macOS 上默认用 `-bundle -undefined dynamic_lookup` 链接，那是
# Darwin 的玩法：既不会链 libpython，链接器也不认。必须显式接管 LDSHARED。
PYLIB=$REPO/app/entry/libs/arm64-v8a
CC="$CC" CXX="$CXX" CFLAGS="-I$PYINC" \
LDSHARED="$CC -shared" LDFLAGS="-L$PYLIB -lpython3.12" \
    "$PY" setup.py build_ext --inplace \
    --with-xml2-config="$PREFIX/bin/xml2-config" \
    --with-xslt-config="$XSLT_CONFIG"

step "4/4 收集"
rm -rf "$OUT"; mkdir -p "$OUT"
n=0
# --inplace 把产物放回源码树 src/lxml/ 下（含 html/ 子目录）。
while IFS= read -r f; do
    rel=${f#src/lxml/}
    rel=${rel/.cpython-312-darwin.so/.cpython-312-aarch64-linux-gnu.so}
    mkdir -p "$OUT/$(dirname "$rel")"
    install -m 755 "$f" "$OUT/$rel"
    n=$((n + 1))
done < <(find src/lxml -name '*.cpython-312-darwin.so')
echo "  收集 $n 个扩展"
find "$OUT" -name '*.so' | sed "s|$OUT/||" | sort
