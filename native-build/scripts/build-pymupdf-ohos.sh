#!/usr/bin/env bash
#
# 从源码交叉编译 PyMuPDF → OHOS arm64。
#
# 这是**实录脚本**：路径、版本、参数都是 2026-12-09 实际跑通那一套，没有做参数化。
# 要换版本就改下面的常量。
#
# 产物（装进 app）：
#   $REPO/app/entry/libs/arm64-v8a/libmupdf.so            MuPDF 本体（必须共享）
#   $REPO/app/entry/libs/arm64-v8a/libmupdfcpp.so         C++ 封装层
#   $REPO/app/entry/libs/arm64-v8a/pymupdf/_extra...so    PyMuPDF classic 扩展
#   $REPO/app/entry/libs/arm64-v8a/pymupdf/_mupdf...so    MuPDF 官方 SWIG 绑定
#   $SRC_PY/pymupdf/*.py                                  纯 Python 部分
#
# 用法：
#   ./build-pymupdf-ohos.sh            # 用已解压的源码
#   ./build-pymupdf-ohos.sh prepare    # 先下载并解压源码
#
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)

# ---- 固定常量（实录值，勿轻易改）------------------------------------------
SDK=/Users/xialuyu/Downloads/command-line-tools/sdk/default/openharmony/native
MUPDF_SRC=$HOME/ohos-build/mupdfsrc/mupdf-1.28.6-source
PYMUPDF_SRC=$HOME/ohos-build/mupdf/pymupdf-2.2
OSSL=/Users/xialuyu/Documents/code/guncat-build/third_party/bettersh/iec/build/openssl-build
PYH=/Volumes/IECCS/py/pyheaders-rt/python-headers
PY=/Volumes/IECCS/np/venv/bin/python
OUT=/tmp/pymupdf-build-out
SRC_PY=/Volumes/IECCS/extra2

MUPDF_VER=1.28.6
PYMUPDF_VER=2.2
EXT_SUFFIX="cpython-312-aarch64-linux-gnu.so"

CXX=$SDK/llvm/bin/aarch64-unknown-linux-ohos-clang++
CC=$SDK/llvm/bin/aarch64-unknown-linux-ohos-clang
AR=$SDK/llvm/bin/llvm-ar
LD=$SDK/llvm/bin/ld.lld
STRIP=$SDK/llvm/bin/llvm-strip
SYS="--sysroot=$SDK/sysroot"

# MuPDF 的 C 代码必须带 -funwind-tables：`fz_throw` 会经错误回调抛 C++ 异常，
# 没有 unwind 表时异常穿不过 C 帧，表现为 std::terminate。
XCFLAGS_="-O2 -fPIC -funwind-tables"
XCXXFLAGS_="-O2 -fPIC"

step() { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }

# ---- 源码：缺了自动下载 ---
# 缺源码就自动下（与其它 12 个包一致），无需额外参数。
step "0/8 检查/下载源码"
if [ ! -d "$MUPDF_SRC" ] || [ ! -d "$PYMUPDF_SRC" ]; then
    if [ ! -d "$MUPDF_SRC" ]; then
        mkdir -p "$(dirname "$MUPDF_SRC")"
        curl -L --fail -o /tmp/mupdf.tar.gz \
            "https://mupdf.com/downloads/archive/mupdf-${MUPDF_VER}-source.tar.gz"
        tar -xzf /tmp/mupdf.tar.gz -C "$(dirname "$MUPDF_SRC")"
    fi
    if [ ! -d "$PYMUPDF_SRC" ]; then
        mkdir -p "$(dirname "$PYMUPDF_SRC")"
        curl -L --fail -o /tmp/pymupdf.tar.gz \
            "https://files.pythonhosted.org/packages/source/p/pymupdf/pymupdf-${PYMUPDF_VER}.tar.gz"
        tar -xzf /tmp/pymupdf.tar.gz -C "$(dirname "$PYMUPDF_SRC")"
    fi
fi

[ -d "$MUPDF_SRC" ]   || { echo "MuPDF 源码下载失败：$MUPDF_SRC" >&2; exit 1; }
[ -d "$PYMUPDF_SRC" ] || { echo "PyMuPDF 源码下载失败：$PYMUPDF_SRC" >&2; exit 1; }

mkdir -p "$OUT/cpp"
cd "$MUPDF_SRC"

step "1/8 生成 C++ 封装源码（宿主侧，不编译）"
# -b 0 只做代码生成。目录名必须含 -release-，否则 mupdfwrap 断言失败。
"$PY" ./scripts/mupdfwrap.py -d build/wrapgen-release -b 0 >/dev/null

step "2/8 打补丁（幂等）"
# 必须在 wrapgen **之后**：0002 改的就是它刚生成的 `platform/c++/implementation/extra.cpp`。
# 顺序反了的话补丁会被原样覆写回去——文件系统上 0002 会一直显示“未应用”，而
# step 5 编出来的 libmupdfcpp.so 也就带着那个“元数据缺失就抛异常”的旧行为。
# 0001 改的是 `source/pdf/pdf-xref.c`，不受 wrapgen 影响，放这里同样有效。
for p in "$REPO"/native-build/patches/mupdf-1.28.6/*.patch; do
    if patch -p1 --dry-run -s -f < "$p" >/dev/null 2>&1; then
        patch -p1 -s < "$p"; echo "  应用 $(basename "$p")"
    elif patch -p1 -R --dry-run -s -f < "$p" >/dev/null 2>&1; then
        echo "  已应用 $(basename "$p")"
    else
        echo "  失败 $(basename "$p")" >&2; exit 1
    fi
done

step "3/8 编译 MuPDF C 库"
# OS=Linux 绕开 Darwin 分支（那里把 CC 硬编码成 xcrun cc）。
# LD 必须带 -m aarch64linux：资源嵌入用 `ld -r -b binary`，lld 需要显式目标。
make -j8 build=release libs OS=Linux \
    CC="$CC $SYS" CXX="$CXX $SYS" AR="$AR" LD="$LD -m aarch64linux" \
    XCFLAGS="$XCFLAGS_" XCXXFLAGS="$XCXXFLAGS_"

step "4/8 链接 libmupdf.so"
# 必须共享：静态链进两个 .so 会让进程里出现两份 MuPDF，而
# pdf_document_from_fz_document() 用函数指针相等判定“是不是 PDF”，跨模块必然不等。
$CXX $SYS -shared -fPIC -Wl,-soname,libmupdf.so -o "$OUT/libmupdf.so" \
    -Wl,--whole-archive build/release/libmupdf.a build/release/libmupdf-third.a \
    -Wl,--no-whole-archive \
    "$OSSL/libssl.a" "$OSSL/libcrypto.a" -lc++_shared -lm

step "5/8 编译 C++ 封装层并链接 libmupdfcpp.so"
for f in exceptions classes2 extra classes internal functions; do
    $CXX $SYS $XCXXFLAGS_ -std=c++17 -Iinclude -Iplatform/c++/include \
        -c "platform/c++/implementation/$f.cpp" -o "$OUT/cpp/$f.o"
done
$CXX $SYS -shared -fPIC -Wl,-soname,libmupdfcpp.so -o "$OUT/libmupdfcpp.so" \
    "$OUT"/cpp/*.o -L"$OUT" -lmupdf -lc++_shared -lm

step "6/8 生成 Python 绑定源码"
# -b 2 产出 build/wrapgen-release/mupdf.py 与 platform/python/mupdfcpp_swig.i.cpp。
"$PY" ./scripts/mupdfwrap.py -d build/wrapgen-release -b 2 >/dev/null

step "7/8 SWIG 生成 PyMuPDF 的 extra 扩展源码"
mkdir -p "$PYMUPDF_SRC/src/build"
# extra.i 没有 %module，必须显式 -module；SWIG 会把导出符号定成 PyInit__extra，
# 所以最终文件必须叫 _extra...so，配套的 extra.py 才是 `from . import _extra`。
swig -c++ -python -module extra \
    -I"$MUPDF_SRC/include" -I"$MUPDF_SRC/platform/c++/include" -I"$PYMUPDF_SRC/src" \
    -outdir "$PYMUPDF_SRC/src/build" -o "$PYMUPDF_SRC/src/build/extra.i.cpp" \
    "$PYMUPDF_SRC/src/extra.i" >/dev/null

step "8/8 编译并链接两个扩展"
INC="-I$PYH -I$MUPDF_SRC/include -I$MUPDF_SRC/platform/c++/include -I$MUPDF_SRC/platform/python"

$CXX $SYS -fPIC -O2 -std=c++17 -w $INC \
    -c "$PYMUPDF_SRC/src/build/extra.i.cpp" -o "$OUT/extra.o"
$CXX $SYS -shared -fPIC -o "$OUT/_extra.$EXT_SUFFIX" "$OUT/extra.o" \
    -L"$OUT" -lmupdfcpp -lmupdf -lc++_shared -lm

# mupdf.intermediate.cpp 是 swig 输出的改名副本（内容一致，只能链一份，
# 同时链会报 duplicate symbol）。
$CXX $SYS -fPIC -O2 -std=c++17 -w $INC \
    -c "$MUPDF_SRC/platform/python/mupdf.intermediate.cpp" -o "$OUT/mupdf_intermediate.o"
$CXX $SYS -shared -fPIC -o "$OUT/_mupdf.$EXT_SUFFIX" "$OUT/mupdf_intermediate.o" \
    -L"$OUT" -lmupdfcpp -lmupdf -lc++_shared -lm

for f in "$OUT/libmupdf.so" "$OUT/libmupdfcpp.so" \
         "$OUT/_extra.$EXT_SUFFIX" "$OUT/_mupdf.$EXT_SUFFIX"; do
    $STRIP --strip-unneeded "$f"
done

step "收集 Python 部分"
mkdir -p "$SRC_PY/pymupdf"
cp "$PYMUPDF_SRC"/src/*.py "$SRC_PY/pymupdf/"
cp "$PYMUPDF_SRC/src/build/extra.py" "$SRC_PY/pymupdf/extra.py"
cp "$MUPDF_SRC/build/wrapgen-release/mupdf.py" "$SRC_PY/pymupdf/mupdf.py"
cat > "$SRC_PY/pymupdf/_build.py" <<'EOF'
"""Build-time information, normally generated by PyMuPDF's setup.py."""

mupdf_location = ''
pymupdf_git_branch = ''
pymupdf_git_diff = ''
pymupdf_git_sha = ''
pymupdf_version = '2.2'
pymupdf_version_tuple = (2, 2)
swig_version = '4.5.1'
swig_version_tuple = (4, 5, 1)
fake_no_gil = False
EOF

step "安装到 app"
install -m 755 "$OUT/libmupdf.so"    "$REPO/app/entry/libs/arm64-v8a/"
install -m 755 "$OUT/libmupdfcpp.so" "$REPO/app/entry/libs/arm64-v8a/"
mkdir -p "$REPO/app/entry/libs/arm64-v8a/pymupdf"
install -m 755 "$OUT/_extra.$EXT_SUFFIX" "$REPO/app/entry/libs/arm64-v8a/pymupdf/"
install -m 755 "$OUT/_mupdf.$EXT_SUFFIX" "$REPO/app/entry/libs/arm64-v8a/pymupdf/"

echo
ls -lh "$REPO/app/entry/libs/arm64-v8a/libmupdf.so" \
       "$REPO/app/entry/libs/arm64-v8a/libmupdfcpp.so" \
       "$REPO/app/entry/libs/arm64-v8a/pymupdf/"*"$EXT_SUFFIX"
echo "Python 部分：$SRC_PY/pymupdf（$(ls -1 "$SRC_PY/pymupdf" | wc -l | tr -d ' ') 个文件）"
echo
echo "下一步：重建 extras.zip 并递增 EXTRAS_VERSION → make build"
