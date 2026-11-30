# Mink for HarmonyOS

把 [mink](https://github.com/fierceX/mink) 的 agent 运行时搬到鸿蒙手机上：agent 在设备本机执行，LLM 推理走云端 API，界面复用 mink 的 React 工作台。

| | |
|---|---|
| 应用名 | **Mink** |
| Bundle | `com.fiercex.mink` |
| 设备验证 | HUAWEI Pura X（HarmonyOS，API 26） |
| 运行时版本 | `mink` 0.11.0 · app `versionName` 1.0.0 |

## 它是什么

一次对话的完整链路都在手机进程内：

```
ArkTS (UIAbility)
  └─ ArkWeb  ──加载──►  loopback HTTP  ──►  mink-server（会话层 + REST/SSE）
                                              └─ mink-core（agent 内循环）
                                                   ├─ LLM  ──►  api.deepseek.com
                                                   └─ 工具  ──►  Bash / Python / RunCode / Read / Write …
```

- **没有子进程、没有外部 runtime**：Rust 以 `libmink_mobile.so` 的形态加载，Rust 侧起一个 tokio 多线程运行时。
- **HTTP 只服务本机**：服务绑 `127.0.0.1`，ArkWeb 从 `http://127.0.0.1:<port>` 加载 web 工作台；同一套 REST API 也是 ArkTS 与外部调试的入口。
- **前端资产编进二进制**：web 产物在编译期由 `mink-server` 的 `build.rs` 嵌入，运行时不读磁盘。

## 能力

| 能力 | 实现 | 状态 |
|---|---|---|
| `Bash` | IEC 执行核（设备禁止 `execve`，靠 `fork` + `dlopen` 跑随包命令 `.so`） | 可用 |
| `Python` | 进程内嵌 CPython 3.12（`libpython3.12.so`） | 可用，含 numpy / pandas / scipy |
| `RunCode`（PTC） | 同一解释器，经 `bootstrap.py` 的控制通道复用 mink 内置协议 | 可用，支持 `await tools.X()` |
| `Read` / `Write` / `Edit` / `Grep` / `Glob` / `Todo*` / `Plan*` | mink 内置实现 | 可用 |
| 图片输入 | 附件上传 + `Read` 读图（`image_input` 显式注入） | 可用，受模型白名单限制 |
| `WebSearch` / `WebFetch` | DeepSeek `/v1/tools/` 端点（`[web] client = true`） | 可用 |
| 多工作区 | 每个会话独立 `cwd`，配置从用户级 `.minkrc` 继承 | 可用 |
| 后台保活 | `DATA_TRANSFER` 长时任务，仅在有会话运行时申请 | 可用（深度策略未做） |
| 文件导出 | 原生目录树：单击用系统应用打开、长按系统分享 | 可用 |

## 快速开始

前置：macOS、DevEco 命令行工具（`devecocli`）、OpenHarmony NDK、Rust 1.99+、Node 20+、`git-lfs`。

```bash
git lfs install && git lfs pull          # 原生库与 Python 运行时走 LFS

cp examples/minkrc.example app/entry/src/main/resources/rawfile/minkrc
$EDITOR app/entry/src/main/resources/rawfile/minkrc     # 填入 api_key

make so            # 只编 Rust 侧
make sync          # 编译并把 libmink_mobile.so 复制进 app
make build         # sync + 打包 hap
make deploy DEVICE=<ip:port>
```

交叉编译的环境变量由 Makefile 注入，**不要直接 `cargo build --target`**（会缺 linker / `-lpython3.12`，见[排障](./docs/troubleshooting.md)）。

首次构建 `mink-server` 会在 mink 仓库的 `apps/web` 里跑 `npm run build`——需要先 `npm ci`，并且同级目录存在 mink 源码（见[构建](./docs/build.md)）。

完整步骤与签名说明见 **[docs/build.md](./docs/build.md)**。

## 仓库结构

```
rust/                 Rust 桥接层（cdylib，NAPI 边界）
  src/lib.rs            init / startServer / hasRunningSessions / version
  src/iec.rs            IEC exec 客户端（fork + dlopen，含超时与 kill）
  src/shell_backend.rs  把 IEC 接成 mink 的 ShellBackend
  src/native_py.rs      进程内嵌 CPython：Python 工具与 PTC 共用
  src/python_backend.rs 把内嵌解释器接成 mink 的 PythonBackend

app/                  HarmonyOS 工程
  entry/src/main/ets/pages/Index.ets           ArkWeb 宿主 + 原生桥
  entry/src/main/ets/pages/AppSettings.ets     工作区根 / 下载目录权限
  entry/src/main/ets/pages/WorkspaceFiles.ets  目录树（打开 / 分享）
  entry/src/main/ets/entryability/EntryAbility.ets  生命周期与长时任务
  entry/libs/arm64-v8a/                        随包原生库（LFS）
  entry/src/main/resources/rawfile/            Python 运行时 zip（LFS）

docs/                 架构、构建、排障
Makefile              so → sync → build → deploy
AGENTS.md             面向贡献者/agent 的仓库契约
```

## 依赖与资产

- **mink 源码走 Git**：`mink-server` 不在 crates.io，`mink-core` 的移动端接入面也晚于发版；`rust/Cargo.toml` 用 `rev` 锁定提交，本地开发用 `[patch]` 指回同级目录。
- **原生库与 Python 运行时走 Git LFS**（345 个文件，约 257 MB）：`git lfs pull` 后才能构建。
- **`rawfile/minkrc` 不入库**（含 api_key）；构建前从 `examples/minkrc.example` 复制并填密钥。它在首次启动时被播种到 `<filesDir>/home/.minkrc`，之后不再覆盖。

## 状态与已知限制

已验证（真机）：Bash、Python、RunCode（含工具桥接）、WebSearch/WebFetch、图片附件与读图、上传文件到工作区、多工作区、长时任务申请。

限制：

- `READ_WRITE_DOWNLOAD_DIRECTORY` 是受限权限，debug 签名下系统不弹授权框，下载目录工作区仅正式证书 + ACL 后可用。
- 保活是 `DATA_TRANSFER` 长时任务，且只在有会话运行时申请；长时间熄屏仍可能被系统回收。
- ArkWeb + 双解释器常驻内存约 217 MB。
- 视觉模型清单以 `.minkrc` 的 `[provider] vision_models` 为准（也支持 `MINK_VISION_MODELS`）；未声明时用移动端默认的 4 个 DeepSeek 模型。
- 仓库尚未配置远端与 CI；移动端 `rev` 依赖 mink 仓库先推送。

## 文档

- [架构](./docs/architecture.md)：进程模型、请求链路、原生 ↔ Web 边界、存储布局。
- [构建](./docs/build.md)：工具链、交叉编译、资产来源、签名与权限。
- [排障](./docs/troubleshooting.md)：常见失败的症状、原因与处理。
- [AGENTS.md](./AGENTS.md)：仓库契约（平台约束、不变式、验证方式）。

## 许可

MIT。上游 [mink](https://github.com/fierceX/mink) 同为 MIT。
