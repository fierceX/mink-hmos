<div align="center">
  <img src="docs/assets/icon.svg" width="112" height="112" alt="Mink">
  <h1>Mink for HarmonyOS</h1>
  <p>把 AI coding agent 整个搬进手机：运行时在设备本机，界面复用桌面工作台。</p>
  <p><sub>核心运行时（会话层、agent 内循环、工具与 Web 工作台）来自 <b>mink</b>；本项目负责把它落到鸿蒙。</sub></p>

  ![Platform](https://img.shields.io/badge/platform-HarmonyOS%20·%20API%2026-3D6BE5)
  ![Rust](https://img.shields.io/badge/rust-1.99%2B-DEA584?logo=rust&logoColor=white)
  ![Runtime](https://img.shields.io/badge/runtime-mink%201.0.0--rc.3-6E56CF)
  ![Version](https://img.shields.io/badge/version-1.0.2-1A7F4E)
  ![Status](https://img.shields.io/badge/status-preview-FF8A3D)
  ![License](https://img.shields.io/badge/license-MIT-2EA043)

  <p>
    <a href="https://appgallery.huawei.com/app/detail?id=com.fiercex.mink">
      <img src="docs/assets/appgallery-badge.svg" height="56" alt="Explore it on AppGallery · 华为应用市场下载">
    </a>
  </p>

  <sub>应用名 <b>Mink</b> · <code>com.fiercex.mink</code> · 已在 HUAWEI Pura X 真机验证</sub>
</div>

---

## 为什么是"本机"

大多数"手机上的 agent"是一个远程壳：界面在手机上，执行在别人的服务器上。Mink 把整条链路放进了 App 进程：

```
ArkWeb（React 工作台）
   │  loopback HTTP + SSE（127.0.0.1）
   ▼
mink-server（会话层） ──► mink-core（agent 内循环）
   │                          ├─ LLM ──► 云端 API（只有推理在远端）
   │                          └─ 工具 ──► Bash / Python / RunCode / 文件
   ▼
设备本机执行
```

优势不是"能跑"，而是**在受限平台上跑对了**：

| 优势 | 具体做法 |
|---|---|
| **没有子进程，也没有外部运行时** | Rust 以 `libmink_mobile.so` 加载，tokio 运行时在进程内；前端资产编译期嵌入二进制 |
| **`execve` 被禁也能用 `Bash`** | IEC 执行核在 `fork` 出的子进程里 `dlopen` 随包命令 `.so`（mksh、toybox、git、curl…） |
| **没有系统 `python3` 也能跑 Python** | 随包 `libpython3.12.so` + `libpycli.so`：`python3` 是 IEC 里的一个命令，每次调用一个干净的子进程 |
| **没有 LaTeX 也能稳定出 PDF** | 随包 `typst` 命令（IEC 命令 `.so`，不是可执行文件）：`.typ` → PDF/PNG，思源黑体子集内嵌，可出 PDF/A |
| **`RunCode` 不另造协议** | 直接跑 mink 内置的 `bootstrap.py`（控制通道走 stdio），工具桥接、输出限额、超时收尾与桌面端一致 |
| **UI 与桌面同源，零分叉** | 复用 mink 的 React 工作台；原生能力经 `window.minkNative` 注入，桌面端按存在性不渲染 |
| **执行后端可插拔** | `ShellBackend` / `PythonBackend` 接缝，宿主注入实现，内核执行路径不变 |
| **配置与文件路径不将就** | 上传排他发布（同名 409、不跟随符号链接）、`.minkrc` 预览 403、保存 0600 原子替换 |
| **多工作区 + 条件保活** | 每会话独立 `cwd`、配置从用户层继承；只有真有会话在跑时才申请后台长时任务 |

## 能力

| 能力 | 实现 | 状态 |
|---|---|---|
| `Bash` | IEC 执行核（`fork` + `dlopen`） | 可用 |
| `Python` | `python3` 子进程（随包解释器，每次调用隔离） | 可用，含 numpy / pandas / scipy |
| `RunCode`（PTC） | `python3` 子进程，经 `bootstrap.py` 控制通道（stdio） | 可用，支持 `await tools.X()` |
| PDF 输出 | 随包 `typst` 命令（IEC 命令 `.so`） | 可用，`.typ` → PDF / PNG，中文子集内嵌 |
| `Read` / `Write` / `Edit` / `Grep` / `Glob` / `Todo*` / `Plan*` | mink 内置 | 可用 |
| 图片输入 | 附件上传 + `Read` 读图 | 能力由 `.minkrc` 的 `provider.image_input` 决定（设置页的「支持读图」开关）；没写时看 `vision_models` 白名单 |
| AI 标识 | 助手消息标注「AI 生成」 | 可用 |
| `WebSearch` / `WebFetch` | 独立检索服务（默认 DeepSeek `/v1/tools/`） | 可用；需端点 `[provider.web] client = true` + `[web.retrieval]` 凭据（0.14 起不再复用聊天密钥） |
| 多工作区 | 每会话独立 `cwd` | 可用 |
| 后台保活 | `DATA_TRANSFER` 长时任务 | 可用（深度策略未做） |
| 后台通知 | 本机会话完成后发原生通知；Web 通知中心聚合本机与跨设备通知 | 可用；原生通知可在设置页开关、顶部条幅，点击直达会话；Web 通知中心支持未读角标、全部已读/清空与一键跳转（ArkWeb 内本机事件静默防重复） |
| 文件导出 | 原生目录树：打开 / 分享；轨迹报告可「导出 HTML」；远端文件面板支持全类型直接下载 | 可用；附件下载上限 20 MiB，手机端沙箱产物经系统打开 / 分享 |
| 设备互控 | 零 IP 局域网自动发现 + 多组自建跨网中继（自动择优 / 指定优先）与独立中继管理页，Scan Kit 扫码配对与设备名自动交换 | 可用（跟进 mink `1.0.0-rc.3`） |
| 商店版身份认证 | Account Kit 华为帐号登录门禁（`store` product） | 已接入（需正式证书指纹；Client ID 与 APP ID 不同时还需 `client_id`）；开源 `default` product 免登录 |

## 截图

| <img src="docs/assets/screenshots/trace.jpg" width="260" alt="会话轨迹"> | <img src="docs/assets/screenshots/file-preview.jpg" width="260" alt="预览 PDF 报告"> | <img src="docs/assets/screenshots/files.jpg" width="260" alt="工作区文件"> |
|---|---|---|
| <img src="docs/assets/screenshots/chat-edit.jpg" width="260" alt="对话与用量"> | <img src="docs/assets/screenshots/chat-process.jpg" width="260" alt="执行过程"> | <img src="docs/assets/screenshots/chat-pdf.jpg" width="260" alt="输出 PDF 报告"> |

拉取代码，分析，并输出高质量 PDF 报告。缓存命中和轨迹能实时查看。

## 快速开始

已上架华为应用市场：点击顶部 AppGallery 徽章，或直接访问 <https://appgallery.huawei.com/app/detail?id=com.fiercex.mink>。

前置：macOS、DevEco 命令行工具（`devecocli`）、OpenHarmony NDK、Rust 1.99+、Node 22.22.2+、`git-lfs`。

```bash
git lfs install && git lfs pull          # 原生库与 Python 运行时走 LFS


make so            # 只编 Rust 侧
make sync          # 编译并把 libmink_mobile.so 复制进 app
make build         # sync + 打包 hap（default product，开源/侧载版，无需登录）
make deploy DEVICE=<ip:port>
```

`make build` / `make deploy` 使用 `default` product（开源/侧载版）；AppGallery 商店版用 `make app`（`store` product），首次启动强制华为帐号认证登录（Account Kit，需要正式证书指纹；Client ID 与 APP ID 不同时还需 `client_id`，详见 [docs/build.md](./docs/build.md)）。

交叉编译的环境变量由 Makefile 注入，**不要直接 `cargo build --target`**（会缺 linker / `-lpython3.12`，见[排障](./docs/troubleshooting.md)）。

完整步骤、资产来源与签名说明见 **[docs/build.md](./docs/build.md)**。

## 仓库结构

```
rust/                 Rust 桥接层（cdylib，NAPI 边界）
  src/lib.rs            init / restartServer / startServer / reloadConfig / hasRunningSessions / runningSessionIds / version
  src/iec.rs            IEC exec 客户端（fork + dlopen，含超时与 kill）
  src/shell_backend.rs  把 IEC 接成 mink 的 ShellBackend
  src/native_py.rs      PTC 运行时：`python3 -c bootstrap` 子进程 + stdio 控制通道
  src/python_backend.rs 把 shell 里的 `python3` 接成 mink 的 PythonBackend
  typst-cmd/            `typst` 命令（IEC 命令 .so，入口 iec_typst_main）
native/pycmd.c        `python3` 命令的 C 垫片（→ libpycli.so）

app/                  HarmonyOS 工程
  entry/src/main/ets/entryability/EntryAbility.ets  生命周期、长时任务与后台通知
  entry/src/main/ets/pages/Index.ets           ArkWeb 宿主 + 原生桥（含扫码 / 通知跳转）+ 下载委托
  entry/src/main/ets/pages/HuaweiLogin.ets    商店版华为帐号登录门禁（Account Kit）
  entry/src/main/ets/pages/AppSettings.ets     工作区位置、导入配置、防熄屏 / 通知开关、华为帐号与版本信息
  entry/src/main/ets/pages/WorkspaceFiles.ets  文件管理器（打开 / 分享 / 删除）
  entry/src/main/ets/pages/Workspaces.ets      删除工作区的对话（保留文件）
  entry/src/main/ets/service/IecRuntime.ets    IEC 运行时准备与 launcher 指纹
  entry/src/main/ets/utils/                    文件动作、受保护路径、分享入口、后台通知轮询、华为登录态
  entry/libs/arm64-v8a/                        随包原生库（LFS）
  entry/src/main/resources/rawfile/            Python 运行时 zip（LFS）

docs/                 架构、构建、性能、排障、图标
scripts/              coldstart.py、release-sign.sh、release-app.sh
Makefile              so → sync → build → deploy
AGENTS.md             面向贡献者 / agent 的仓库契约
```

## 依赖与资产

- **mink 源码走 Git tag**：`mink-server` 不在 crates.io，`mink-core` 的移动端接入面也晚于发版；`rust/Cargo.toml` 固定到 `v1.0.0-rc.3`（含 `peer-lan` / `peer-relay` 与多组中继），本地 `[patch]` 默认注释，联调时再取消。
- **原生库与 Python 运行时走 Git LFS**（345 个文件，约 257 MB）：`git lfs pull` 后才能构建。
- **不随包提供 `.minkrc`**：首次启动后在「应用设置 → 导入配置文件」选择文件，写入用户层 `<filesDir>/home/.minkrc`，不会在工作区生成 `.minkrc`。

## 状态与限制

已验证（真机）：Bash、Python、RunCode（含工具桥接）、WebSearch/WebFetch、图片附件与读图、
上传文件到工作区、多工作区、长时任务申请、轨迹视图与「导出 HTML」、外链拉起系统浏览器、
空闲会话清扫、设备互控与扫码配对、后台会话通知（含条幅与点击直达会话）。

限制：

- 工作区固定在应用沙箱，不申请下载目录权限；素材用「上传文件」带入，产物通过系统分享导出。
  轨迹报告可「导出 HTML」，落到沙箱 `downloads/` 后直接交给系统打开。
- 保活是 `DATA_TRANSFER` 长时任务，且只在有会话运行时申请；长时间熄屏仍可能被系统回收。
- ArkWeb + 双解释器常驻内存约 194–217 MB（随 Web 内容变）。
- 图片输入不再是宿主写死的能力：`.minkrc` 的 `provider.image_input`（`on`/`off`）优先；没写时看 `vision_models` 是否含当前模型。未声明 `vision_models` 时默认只放 `deepseek-flash`，其它模型需要在设置页打开「支持读图」。
- 仓库尚未配置 CI；`tag = "v1.0.0-rc.3"` 已在 mink 仓库发布（指向 `f6349ed`），CI 接入前只需处理 `apps/web/node_modules` 的软链。

## 文档

- [架构](./docs/architecture.md)：进程模型、请求链路、原生 ↔ Web 边界、存储布局。
- [构建](./docs/build.md)：工具链、交叉编译、资产来源、签名与权限。
- [性能](./docs/performance.md)：冷启动与功耗的实测数据、口径、复现方式与可优化项。
- [排障](./docs/troubleshooting.md)：常见失败的症状、原因与处理。
- [AGENTS.md](./AGENTS.md)：仓库契约（平台约束、不变式、验证方式）。

## 参考项目

- [Guncat-Work-for-hmos](https://github.com/zhubowen-bot/Guncat-Work-for-hmos)：IEC 执行核（`libiec_server` 与随包命令 `.so`）与 Python 运行时资产的整理参考了该项目；本项目在此基础上把执行核接进 mink 的 `ShellBackend` / `PythonBackend`。

默认模型端点由 DeepSeek 提供；`WebSearch` / `WebFetch` 走单独声明的检索服务（`[web.retrieval]`），端点能力开关写在 `[provider.web]`，见 `examples/minkrc.example`。

## 许可

MIT。核心运行时来自 [mink](https://github.com/fierceX/mink)，同为 MIT。
