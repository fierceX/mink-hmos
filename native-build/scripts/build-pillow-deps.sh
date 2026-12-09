#!/bin/bash
# 交叉编译 Pillow 的图像依赖：libjpeg-turbo / libpng / freetype（静态，aarch64-ohos）
set -euo pipefail

NDK=/Users/xialuyu/Downloads/command-line-tools/sdk/default/openharmony/native
CCB="$NDK/llvm/bin/aarch64-unknown-linux-ohos-clang"
CXXB="$NDK/llvm/bin/aarch64-unknown-linux-ohos-clang++"
AR="$NDK/llvm/bin/llvm-ar"
RANLIB="$NDK/llvm/bin/llvm-ranlib"
SYSROOT="$NDK/sysroot"
W=/Volumes/IECCS/img
PREFIX="$W/prefix"
export PATH="/opt/homebrew/bin:$PATH"
JOBS=8
mkdir -p "$W" "$PREFIX"

# zlib 不自己编：OHOS sysroot 里已有 libz.so
# （$SDK/sysroot/usr/lib/aarch64-linux-ohos/libz.so），Pillow 直接链它。
# 下面两行是历史遗留：曾从 /Volumes/IECCS/py/deps 拿静态 libz.a，
# 该文件已不存在，拷贝是空操作（脚本仍能跑，因为用的是 sysroot 的 .so）。
# 若将来要改成静态链，把 libz.a 放进 $PREFIX/lib 即可。
# 复用 numpy 那边编好的 zlib
ZLIB_A=$(ls /Volumes/IECCS/py/deps/lib/libz.a 2>/dev/null | head -1 || true)
[ -n "$ZLIB_A" ] && cp -f "$ZLIB_A" "$PREFIX/lib/" 2>/dev/null || true
[ -d /Volumes/IECCS/py/deps/include ] && cp -R /Volumes/IECCS/py/deps/include/* "$PREFIX/include/" 2>/dev/null || true

# ---------- 1) libjpeg-turbo ----------
if [ ! -f "$PREFIX/lib/libjpeg.a" ]; then
  echo "=== libjpeg-turbo ==="
  cd "$W"
  [ -d libjpeg-turbo-3.1.0 ] || { curl -sL -o jt.tar.gz "https://codeload.github.com/libjpeg-turbo/libjpeg-turbo/tar.gz/refs/tags/3.1.0"; tar xzf jt.tar.gz; }
  cd libjpeg-turbo-3.1.0
  cmake -B build -G Ninja \
    -DCMAKE_C_COMPILER="$CCB" -DCMAKE_CXX_COMPILER="$CXXB" \
    -DCMAKE_AR="$AR" -DCMAKE_RANLIB="$RANLIB" \
    -DCMAKE_SYSROOT="$SYSROOT" -DCMAKE_SYSTEM_NAME=Linux -DCMAKE_SYSTEM_PROCESSOR=aarch64 \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" -DENABLE_SHARED=0 -DENABLE_STATIC=1 \
    -DWITH_TURBOJPEG=0 -DWITH_JAVA=0 -DWITH_12BIT=0 -DCMAKE_BUILD_TYPE=Release \
    > /tmp/jt.log 2>&1
  cmake --build build -j $JOBS >> /tmp/jt.log 2>&1
  cmake --install build >> /tmp/jt.log 2>&1
fi

# ---------- 2) libpng ----------
if [ ! -f "$PREFIX/lib/libpng16.a" ]; then
  echo "=== libpng ==="
  cd "$W"
  [ -d libpng-1.6.44 ] || { curl -sL -o png.tar.gz "https://codeload.github.com/pnggroup/libpng/tar.gz/refs/tags/v1.6.44"; tar xzf png.tar.gz; }
  cd libpng-1.6.44
  [ -x ./configure ] || autoreconf -fi > /dev/null 2>&1
  CC="$CCB --sysroot=$SYSROOT -O2 -fPIC" AR="$AR" RANLIB="$RANLIB" \
  CPPFLAGS="-I$PREFIX/include" LDFLAGS="-L$PREFIX/lib" \
  ./configure --host=aarch64-linux-musl --build=x86_64-apple-darwin --prefix="$PREFIX" \
    --disable-shared --enable-static --disable-tools --disable-tests \
    > /tmp/png.log 2>&1
  make -j $JOBS >> /tmp/png.log 2>&1
  make install >> /tmp/png.log 2>&1
fi

# ---------- 3) freetype ----------
if [ ! -f "$PREFIX/lib/libfreetype.a" ]; then
  echo "=== freetype ==="
  cd "$W"
  [ -d freetype-2.13.3 ] || { curl -sL -o ft.tar.gz "https://codeload.github.com/freetype/freetype/tar.gz/refs/tags/VER-2-13-3"; tar xzf ft.tar.gz; }
  cd freetype-2.13.3
  CC="$CCB --sysroot=$SYSROOT -O2 -fPIC" AR="$AR" RANLIB="$RANLIB" \
  CPPFLAGS="-I$PREFIX/include" LDFLAGS="-L$PREFIX/lib" \
  ./configure --host=aarch64-linux-musl --build=x86_64-apple-darwin --prefix="$PREFIX" \
    --with-zlib=yes --with-png=yes --with-bzip2=no --with-harfbuzz=no --with-brotli=no \
    --disable-shared --enable-static > /tmp/ft.log 2>&1
  make -j $JOBS >> /tmp/ft.log 2>&1
  make install >> /tmp/ft.log 2>&1
fi

echo "=== 结果 ==="
ls -l "$PREFIX"/lib/libjpeg.a "$PREFIX"/lib/libpng16.a "$PREFIX"/lib/libfreetype.a 2>/dev/null | awk '{print "  ", $5, $9}'
