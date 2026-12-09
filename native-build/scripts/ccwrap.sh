#!/bin/bash
# 过滤掉 macOS SDK 的头文件/搜索路径参数，再把其余参数交给 OHOS clang。
#
# 为什么需要：distutils 的 _osx_support.customize_compiler 在 darwin 上会无条件
# 追加 `-isysroot <SDK>` 与 `-I<SDK>/usr/include`，即使 CC 已经被换成 OHOS 的
# 交叉编译器。目标 clang 读到宿主 SDK 的 sys/cdefs.h 会直接
# "Unsupported architecture" 报错。
REAL="$1"; shift
out=()
skip_next=0
for a in "$@"; do
  if [ "$skip_next" = "1" ]; then
    skip_next=0
    continue
  fi
  case "$a" in
    -isysroot) skip_next=1 ;;
    -isysroot=*) ;;
    */MacOSX*.sdk/*) ;;
    -I/Applications/Xcode*.app/*) ;;
    -L/Applications/Xcode*.app/*) ;;
    *) out+=("$a") ;;
  esac
done
exec "$REAL" "${out[@]}"
