#!/bin/bash
# 交叉编译 libxml2 + libxslt + lxml（aarch64-ohos，静态）
# 参考项目 tooling/python/build-lxml-ohos.sh 的改造版：
#   * 工具链换成 OHOS SDK 的 clang（原脚本用 aarch64-linux-gnu-gcc，本机没有）
#   * nproc → -j8
#   * PYINC 指向我们从 python-headers.tar.zst 解出来的头文件
set -euo pipefail

NDK=/Users/xialuyu/Downloads/command-line-tools/sdk/default/openharmony/native
CCB="$NDK/llvm/bin/aarch64-unknown-linux-ohos-clang"
CXXB="$NDK/llvm/bin/aarch64-unknown-linux-ohos-clang++"
AR="$NDK/llvm/bin/llvm-ar"
RANLIB="$NDK/llvm/bin/llvm-ranlib"
SYSROOT="$NDK/sysroot"
W=/Volumes/IECCS/lxml
PREFIX="$W/prefix"
PYINC="$W/pyinc"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

mkdir -p "$W" "$PREFIX"
cd "$W"

# ---------- 0) python 头文件 ----------
if [ ! -f "$PYINC/Python.h" ]; then
  mkdir -p "$W/hdr"
  tar --zstd -xf /Users/xialuyu/Documents/code/guncat-build/third_party/bettersh/iec/dist/pkgs/python-headers.tar.zst -C "$W/hdr"
  cp -R "$W/hdr/python-headers" "$PYINC"
fi

JOBS=8
COMMON_CC="$CCB --sysroot=$SYSROOT -O2 -fPIC"

# ---------- 1) libxml2 ----------
if [ ! -f "$PREFIX/lib/libxml2.a" ]; then
  echo "=== libxml2 ==="
  [ -d libxml2-2.13.5 ] || { curl -sL -o x2.tgz "https://codeload.github.com/GNOME/libxml2/tar.gz/refs/tags/v2.13.5"; tar xzf x2.tgz; }
  cd libxml2-2.13.5
  [ -x ./configure ] || autoreconf -fi > /dev/null 2>&1
  CC="$COMMON_CC" CXX="$CXXB --sysroot=$SYSROOT -O2 -fPIC" AR="$AR" RANLIB="$RANLIB" \
  ./configure --host=aarch64-linux-musl --build=x86_64-apple-darwin --prefix="$PREFIX" \
    --disable-shared --enable-static --without-python --without-lzma --without-icu \
    --without-http --without-ftp --without-legacy --disable-dependency-tracking \
    > /tmp/xml2.log 2>&1
  make -j$JOBS >> /tmp/xml2.log 2>&1
  make install >> /tmp/xml2.log 2>&1
  cd "$W"
fi

# ---------- 2) libxslt ----------
if [ ! -f "$PREFIX/lib/libxslt.a" ]; then
  echo "=== libxslt ==="
  [ -d libxslt-1.1.42 ] || { curl -sL -o xs.tgz "https://codeload.github.com/GNOME/libxslt/tar.gz/refs/tags/v1.1.42"; tar xzf xs.tgz; }
  cd libxslt-1.1.42
  [ -x ./configure ] || autoreconf -fi > /dev/null 2>&1
  CC="$COMMON_CC" CXX="$CXXB --sysroot=$SYSROOT -O2 -fPIC" AR="$AR" RANLIB="$RANLIB" \
  CPPFLAGS="-I$PREFIX/include" LDFLAGS="-L$PREFIX/lib" \
  ./configure --host=aarch64-linux-musl --build=x86_64-apple-darwin --prefix="$PREFIX" \
    --disable-shared --enable-static --without-python --without-crypto \
    --disable-dependency-tracking > /tmp/xslt.log 2>&1
  make -j$JOBS >> /tmp/xslt.log 2>&1
  make install >> /tmp/xslt.log 2>&1
  cd "$W"
fi

echo "=== 依赖就绪 ==="
ls -l "$PREFIX/lib/libxml2.a" "$PREFIX/lib/libxslt.a" 2>/dev/null | awk '{print "  ", $5, $9}'
ls "$PREFIX/bin/" 2>/dev/null | tr '\n' ' '
