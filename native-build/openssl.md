# OpenSSL 3.0.15

包里其实有**两份** OpenSSL，用途完全不同，混用会出事。

| 形态 | 产物 | 谁在用 |
|---|---|---|
| 静态（`no-shared`） | `libcrypto.a` / `libssl.a` | CPython 的 `_ssl`、curl、git、sftp、dropbear、`cryptography`（Rust）、`libmupdf.so` |
| 共享 | `libcrypto.so.3`（3.3 MB）/ `libssl.so.3`（547 KB） | 运行时被 `_ssl` 和 `cryptography` 动态加载；`git`/`curl` 也用它 |

静态那份编进各个命令库时，**共享那份仍然必须在包里**——`_ssl` 是动态链接的，
它不把 CA 路径编进自己，而是从 `libcrypto.so.3` 的 `OPENSSLDIR` 取。

## 静态构建

参考项目脚本：`guncat-build/third_party/bettersh/iec/scripts/optional/build_openssl.sh`

```bash
perl "$SRC/Configure" "$OSSL_TARGET" \
    --prefix="$OUT" --openssldir=/etc/ssl --libdir=lib \
    no-shared no-module no-tests -fPIC
make -C "$BLD" -j"$JOBS"
make -C "$BLD" install_sw
```

`--openssldir=/etc/ssl` 是**必须**的：它会被编进 `libcrypto.a`，成为运行时的默认
CA 目录。参考项目最初用的是构建树绝对路径，结果运行时变成
`/home/a1519/iec-build/build/openssl/ssl`——设备上当然不存在。

验证方式：

```python
import ssl
print(ssl.get_default_verify_paths())   # 期望 cafile 或 capath 指向 /etc/ssl/...
```

设备上实测改前是 `None None`，改后是 `None /etc/ssl/certs`。
另外 Rust 侧 `base_env()` 会注入 `SSL_CERT_DIR` 和 `CURL_CA_BUNDLE` 兜底。

## 共享构建

在同一个源码树上把 `no-shared` 换成 `shared` 即可，但有**两个坑**：

**1. 链接竞态**：`make -j8` 下 `libcrypto.so.3` 可能在部分 `.o` 还没编完时就开始链接，
产出的 `.so` 缺符号。必须串行重链：

```bash
rm -f libcrypto.so.3 libssl.so.3
make -j1 libcrypto.so.3 libssl.so.3
```

**2. 缺 `no-apps`**：`make` 的默认 target 会因为 `apps/` 里的东西失败，但我们只要
这两个 `.so`——直接指定 target，不要 `make all`。

产物校验：

```bash
llvm-readelf -d libssl.so.3 | grep -E 'SONAME|NEEDED'
# 期望：NEEDED libcrypto.so.3 + libc.so；SONAME libssl.so.3
strings libcrypto.so.3 | grep -E '^OpenSSL [0-9]'
# 期望：OpenSSL 3.0.15 ...
```

SONAME 必须正好是 `libssl.so.3` / `libcrypto.so.3`，因为 `_ssl` 的 NEEDED 用的是
这个名字，加载器按名字在 `libs/arm64-v8a/` 里找。

## 工具链

```bash
TARGET=linux-aarch64          # Configure 的 target 名
CC=<SDK>/llvm/bin/aarch64-unknown-linux-ohos-clang \
CXX=<SDK>/llvm/bin/aarch64-unknown-linux-ohos-clang++ \
AR=<SDK>/llvm/bin/llvm-ar \
RANLIB=<SDK>/llvm/bin/llvm-ranlib \
CFLAGS="--sysroot=<SDK>/sysroot -fPIC"
```

需要宿主 `perl`（OpenSSL 的 `Configure` 是 Perl 脚本）。

## 谁依赖哪一份

| 使用者 | 依赖形态 | 备注 |
|---|---|---|
| `libpython3.12.so`（`_ssl` 模块） | **共享** | `_ssl` 自身不编 CA 路径 |
| `libcurlcmd.so` / `libgit*.so` / `libsftpcmd.so` / `libdropbear.so` | 静态 | 编进命令库 |
| `cryptography`（Rust） | **共享** | NEEDED 里能看到 `libssl.so.3` + `libcrypto.so.3` |
| `libmupdf.so` | 静态 | 见 `scripts/build-pymupdf-ohos.sh`，`-Wl,--whole-archive` 时一并链入 |

## 版本

当前投放：**OpenSSL 3.0.15**（2024-09-03）。升级时三处要同步：
静态库（IEC 命令）、共享库（`libs/arm64-v8a/`）、以及 `cryptography` 的重新编译
（它静态链了一部分 OpenSSL 符号）。
