# Mink 鸿蒙 app

> 更新日期：2026-11-29

把 mink agent 运行时搬到鸿蒙手机上：agent 在设备本机执行（`mink-core` 的会话层），
LLM 推理走云端 API，UI 复用 mink 仓库 `apps/web` 的 React 工作台。

面向人的入门与操作说明在 [README](./README.md)、[架构](./docs/architecture.md)、
[构建](./docs/build.md) 与 [排障](./docs/troubleshooting.md)；本文件只写仓库契约与不变式。

## 仓库结构

```
mink-mobile/
  rust/                  Rust 桥接层（cdylib，NAPI 边界）
    src/lib.rs           NAPI 导出：init / startServer / 会话操作 / 事件轮询
    src/iec.rs           IEC 执行核客户端（设备禁止 execve，shell 靠它 fork+dlopen）
    src/shell_backend.rs 把 IEC 接成 mink 的 `ShellBackend`
    src/native_py.rs      PTC 运行时：`python3 -c bootstrap` 子进程 + stdio 控制通道
    src/python_backend.rs 把 shell 里的 `python3` 接成 mink 的 PythonBackend
    typst-cmd/           `typst` 命令（IEC 命令 .so，入口 iec_typst_main）
  native/pycmd.c         `python3` 命令的 C 垫片（入口 iec_python_main）
  app/                   HarmonyOS 工程（ArkTS + ArkWeb）
    entry/src/main/ets/pages/Index.ets         加载 Web UI + 注入原生桥
    entry/src/main/ets/pages/AppSettings.ets   原生应用设置（工作区根 / 下载目录权限）
    entry/src/main/ets/pages/WorkspaceFiles.ets 文件管理器（打开 / 分享 / 删除）
    entry/src/main/ets/pages/Workspaces.ets     删除工作区的对话（保留文件）
    entry/libs/arm64-v8a/                      随包原生库（含 libpython / IEC / 命令 .so / libtypst）
    entry/src/main/resources/rawfile/          Python 运行时、字体 zip、AGENTS.md 模板
  Makefile               构建入口（`make help`）
```

**运行时资产不进 git**：`app/entry/libs/arm64-v8a/*.so`、`rawfile/*.zip` 是构建输入，
需要从 mink 仓库的 `third_party/` 与 CPython 构建产物复制（见下）。

## 构建

```bash
make help          # 目标一览
make so            # 只编译 libmink_mobile.so
make typst         # 只编译 libtypst.so（IEC 的 typst 命令）
make pycli         # 只编译 libpycli.so（IEC 的 python3 命令）
make sync          # 编译三个 .so 并复制到 app/entry/libs/arm64-v8a
make build         # sync + 打包 hap
make deploy DEVICE=192.168.3.174:34285
```

Rust 侧交叉编译依赖 OpenHarmony NDK（`make NDK=...` 可覆盖）：

- 链接器 `aarch64-unknown-linux-ohos-clang`
- `-L app/entry/libs/arm64-v8a -lpython3.12`（解释器随包，见 `native_py.rs`）
- `-Wl,-Bsymbolic-functions`（napi 模块注册需要，否则 PLT 绑定到未定义符号）

## 依赖 mink 仓库

`mink-server` 不在 crates.io，`mink-core` 的移动端接入面（`ShellBackend` /
`PythonBackend` / `drive_bootstrap` / `BOOTSTRAP_PY`）也还没发版，所以两者都从源码取：

```toml
# rust/Cargo.toml
mink        = { package = "mink-core", git = "https://github.com/fierceX/mink.git", branch = "main", ... }
mink-server = { git = "https://github.com/fierceX/mink.git", branch = "main", ... }

# 本地开发时改指同级目录，改 mink 立即生效
[patch."https://github.com/fierceX/mink.git"]
mink-core   = { path = "../../mink/crates/mink-core" }
mink-server = { path = "../../mink/crates/mink-server" }
```

CI 里应把 `branch = "main"` 换成 `rev = "<commit>"` 锁版本，否则 mink 主干一动
构建就可能挂掉。

## 平台约束（决定了很多设计）

| 约束 | 表现 | 应对 |
|---|---|---|
| `execve` 被禁（IEC 自报 `caps.exec = 0`） | 内置 `Bash` 工具、`subprocess_python` 全部不可用 | 注入 `ShellBackend`（IEC：fork + dlopen 命令 .so）；`Python` / `RunCode` 走同一个 `python3` 命令 |
| 没有 LaTeX / Chrome / pandoc | 模型习惯的 PDF 工具链全部不可用 | 随包 `typst` 命令（同样是 IEC 命令 `.so`）：`.typ` → PDF/PNG，字体走随包目录 |
| 参考项目的 `libpycmd.so` 是 socket 桩 | shell 里的 `python3` 连 `py-runner.sock` 失败（127） | 自己编 `native/pycmd.c` → `libpycli.so`：fork 后重置运行时再 `Py_BytesMain` |
| 沙箱 `linkat` 被拒（`Permission denied`） | 图片缓存/附件的两阶段提交失败 | `ImageCache::commit`、`AttachmentStore::commit` 降级为 `rename` |
| `os.environ` 在解释器初始化时缓存 | Rust 侧 `set_var` 对 Python 不可见 | 控制 fd 与 `sys.path` 在 Python 里直接注入 |
| 目录 fsync 被拒 | 持久性确认失败 | 视为 best-effort，不影响正确性 |
| `READ_WRITE_DOWNLOAD_DIRECTORY` 是受限权限 | debug 签名下不弹授权框 | 如实标注；上架时用正式证书 + ACL |
| WebView 内存占用高（实测约 217 MB） | 低端机吃紧 | 已接受；必要时转混合方案 |

## 原生 ↔ Web 的边界

**Web 设置**（`apps/web`）：模型 / 端点 / api_key / 工具——跨端通用。
**原生设置**（`AppSettings.ets`）：工作区根目录、下载目录权限——平台专属。

两者用 `javaScriptProxy` 连接：宿主导出 `window.minkNative`，Web 按存在性条件
渲染入口（`data/native.ts` 的 `nativeBridge()`）。桌面浏览器没有这个对象，所以
**同一份 web 资产不需要为平台分叉**。

## 验证

```bash
make test                                   # Rust 侧 fmt + clippy（含 typst-cmd）
cd rust && cargo clippy --all-targets -- -D warnings
cd rust && cargo clippy -p typst-cmd --all-targets -- -D warnings
# 前端在 mink 仓库：cd mink/apps/web && npx tsc --noEmit && npx vitest run
```

`typst` 命令可以不经设备直接在桌面迭代（同一份实现）：

```bash
cd rust && cargo run -p typst-cmd -- compile doc.typ -o doc.pdf
cd rust && cargo run -p typst-cmd -- compile doc.typ -f png --ppi 144
cd rust && cargo run -p typst-cmd -- fonts --font-path /some/fonts
```

真机验收要点：`Bash` / `Python` / `RunCode`（含 `await tools.X()`）/ `WebSearch` /
`WebFetch` / 图片附件与 Read 读图 / 上传文件 / 多工作区 / 后台保活 /
`typst compile` 出 PDF 与 PNG。

## 已知未完成

- 深度保活策略（当前是 `dataTransfer` 长时任务，熄屏 30 秒验证存活）
- 下载目录作为工作区：权限需正式证书 + ACL，UI 已就绪但入口在 debug 下禁用
- 应用设置页排版（当前是功能优先的布局）
