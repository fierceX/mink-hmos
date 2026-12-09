# IEC 执行核 / shell 命令库 / CPython

设备上没有 `execve`（IEC 自报 `caps.exec = 0`），`Bash` 工具、`subprocess` 全靠 IEC
`fork` + `dlopen` 一个“命令 `.so`”。CPython 也是按这个形态打包的——它不是可执行文件，
而是一个入口为 `Py_BytesMain` 的命令库。

## 构建树在哪

**权威脚本不在本仓库**，在参考项目里：

```
/Users/xialuyu/Documents/code/guncat-build/third_party/bettersh/iec/
├── CMakeLists.txt          libiec_server / libncploader 的源码构建
├── scripts/
│   ├── build_toybox.sh     toybox 命令库
│   ├── build_mksh.sh       mksh 命令库
│   ├── build_libarchive.sh libarchive
│   ├── build_extra_commands.sh  jq/bc/nc/hexdump/diff 等小命令
│   ├── env.sh.example      工具链环境模板
│   └── optional/
│       ├── build_openssl.sh   pcre2 / curl / git / sftp / dropbear / node
│       ├── build_python.sh    ← CPython 3.12（442 行，注释最全）
│       └── ...
└── thirdparty/             上游源码（Python-3.12.14、node-v22.19.0 …）
```

全量重建入口是参考项目根目录的 `run-all-iec.sh`，按依赖顺序跑 15 个步骤：

```
openssl → pcre2 → curl → git → curlcmd → toybox → mksh → libarchive
→ jq → bc → dropbear → sftp → extra_commands → node → python
```

```bash
# 参考项目根目录
export OHOS_SDK=$HOME/Downloads/command-line-tools/sdk/default/openharmony
export JOBS=8
./run-all-iec.sh          # 失败继续，最后汇总到 build/logs/summary.txt
```

这些脚本依赖 `$IEC_ROOT` 目录布局（`thirdparty/` 当源码缓存、`build/` 当构建树），
**没有复制进本仓库**——复制会与上游漂移。改动前请直接在参考项目里改，然后把结论
回写到本文件。

## 产物清单

| 产物 | 来源脚本 | 说明 |
|---|---|---|
| `libiec_server.so` | 根目录 `CMakeLists.txt` | IEC 执行核本体（fork/dlopen/shim） |
| `libncploader.so` | 同上 | NCP 加载器 |
| `libtoybox.so` | `build_toybox.sh` | busybox 风格命令集 |
| `libmksh.so` | `build_mksh.sh` | shell |
| `libarchive.so.13` | `build_libarchive.sh` | tar/zip（HAR 解包也用） |
| `libcurlcmd.so` | `optional/build_curlcmd.sh` | `curl` 命令 |
| `libgit*.so` | `optional/build_git.sh` | `git` / `git-remote-http` |
| `libsftpcmd.so` | `optional/build_sftp.sh` | `sftp` |
| `libdropbear.so` | `optional/build_dropbear.sh` | `ssh` |
| `libjqcmd.so` / `libbccmd.so` | `build_extra_commands.sh` | `jq` / `bc` |
| `libnode.so` | `optional/build_node.sh` | node/npm/npx |
| `libcrypto.so.3` / `libssl.so.3` | `optional/build_openssl.sh` | 共享版 OpenSSL |
| `libpython3.12.so` | `optional/build_python.sh` | CPython（见下） |

## CPython 的打包形态

`build_python.sh` 头部的注释已经把设计讲清楚了，这里摘要：

| 设计点 | 原因 |
|---|---|
| 所有扩展模块**静态**链进同一个 `.so`（`MODULE_BUILDTYPE=static`） | 命令库是被 `dlopen` 的，动态模块看不到 `Py*` 符号 |
| 入口是 `Py_BytesMain` | 不是可执行文件，没有 `main()` |
| 带 `tty/shim.c`（`isatty`/`tcgetattr`/`ioctl`） | 让交互式 python 仍能进 REPL、readline 拿到窗口尺寸 |
| 带 fs/exec shim（链接期 `--wrap`） | 重写 `/etc`、`/usr` 等路径；**必须和 CPython 在同一个 `.so`**，否则 `open()` 在另一个库里完全够不到 |
| 标准库打包成 `python-stdlib.tar` | 运行时解到 `<filesDir>/python`，`PYTHONHOME` 指过去 |
| 另出 `python-headers` 包 | 设备上用不到编译，但给了头文件便于核对 |

依赖：宿主 `python3.12`（`--with-build-python` 要求同 minor 版本）、ncurses 源码、
静态 zlib/OpenSSL/libffi、OHOS SDK。

对应的运行时约定见 [AGENTS.md](../AGENTS.md) 的「不变式」：`MINK_NATIVE_PYTHON_STDLIB`
是 `PYTHONPATH` 形态，`libpython3.12.so` 必须出现在 `libs/arm64-v8a/` 根下且
**文件名要带 `3.12`**——`IecRuntime.ets` 的启动器写入门控就是 `hasSo('libpython3.12.so')`，
写错名字的表现是 `python3: No such file or directory`，而 `MINK_ENABLED_TOOLS` 里
明明列着 `Python`。

## 踩过的坑

| 现象 | 原因 | 处理 |
|---|---|---|
| `libiec_server.so` 重建后 473 KB vs 在架 519 KB，但曾一度 689 KB | 重建时 libunwind 符号没被隐藏 | 加 `-Wl,--exclude-libs,ALL` + `-Os` + `-Wl,--gc-sections`，最后 strip |
| `libncploader.so` 从 23 KB 涨到 178 KB | 同上 | 同上 |
| 运行时 CA 路径变成 `/home/a1519/iec-build/build/openssl/ssl` | OpenSSL 构建树的绝对路径被编进 `libcrypto.a` | 配 `OPENSSLDIR=/etc/ssl`，由 Rust 侧 `base_env()` 注入 `SSL_CERT_DIR` / `CURL_CA_BUNDLE` |
| `python3` 能起但 `import ssl` 段错误 | `libs/` 里出现了**动态**标准库扩展（`_ssl.cpython-312-*.so`），加载了第二份 CPython | 标准库扩展必须静态链进 `libpython3.12.so`，`libs/` 根下不要放 `_*.so` |
| 启动即崩，报 `<no Python frame>` | `python-stdlib.tar` 解错位置 | `PYTHONHOME` 用的是 **haps/entry/files/python**，不是 IEC 的 sysroot（`el2/base/files`） |

## 未验证

- 本仓库**没有**把上述脚本复制进来，也没有在 CI 里跑过全量重建。当前的 `.so` 是
  参考项目构建产物 + 本轮针对性重编（`libiec_server` / `libncploader` /
  `libcurlcmd` / `libgit*` / `libsftpcmd` / OpenSSL）的混合。
- `run-all-iec.sh` 里的 `build_qemu.sh`、`build_fakesh.sh` 未纳入主流程，用途未考证。
