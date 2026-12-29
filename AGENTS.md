# Mink 鸿蒙 app

> 更新日期：2026-12-28

agent 运行时跑在设备本机（`mink-core` 会话层 + `mink-server` HTTP/SSE），只有 LLM 推理走
云端；UI 是 mink 仓库 `apps/web` 的 React 工作台，编译期由 `mink-server/build.rs` 跑
`npm run build` 后嵌进 `.so`。

设备互控只挂载在 loopback 工作台的安全层内。LAN 独立监听只接受配对与授权业务，禁止暴露原生桥和本机管理路由。重启必须先关闭旧 PeerHub，复用身份，重新生成 boot_id。

本文件只写**改动约束**。构建与签名见 [build](./docs/build.md)，进程模型见
[architecture](./docs/architecture.md)，指标见 [performance](./docs/performance.md)，
症状对照见 [troubleshooting](./docs/troubleshooting.md)，文件位置见 [README](./README.md)。

**自建原生组件**（CPython / IEC / MuPDF / PyMuPDF / 第三方 Python 包）的踩坑清单、
源码补丁和构建脚本统一在 [native-build/](./native-build/README.md)——改这些组件的
编译方式前先读那里。

## 不变式

下面每一条都对应代码里的注释；它们不是风格偏好，违反会直接让构建或会话失败。

### 依赖 mink

- `mink` / `mink-server` 从 mink 仓库的 **tag** 取，当前远端固定 **v1.0.0-rc.3**（已含设备互控、多组中继、跨设备通知聚合与 Web 通知中心等能力）。
- `[patch."https://github.com/fierceX/mink.git"]` 那段**默认注释掉**：出包走远端 tag。
  要联调本地 `../../mink` 源码时再取消注释，改指同级目录。
- 改 tag 或改 mink 源码后必须重新生成 `Cargo.lock`，否则 `cargo check --locked` 失败
  （lock 与 manifest 对不上是这个仓库踩过的坑）。
- 不要改回 `branch = "main"`：主干一动构建就挂。
- 远端 checkout 里没有 `apps/web/node_modules`，而 `mink-server/build.rs` 会跑
  `npm run build`。首次换 tag 后先软链一份：
  `ln -s <mink>/apps/web/node_modules ~/.cargo/git/checkouts/mink-*/<rev>/apps/web/node_modules`。
- `mink-server` 的 `NotificationHub` 聚合本机与远端通知；Web 在 ArkWeb（存在
  `window.minkNative`）内对本机事件静默，原生后台通知仍由 ArkTS `SessionNotifier`
  轮询本地 `/api/sessions`，不要新增重复通道。若改用 `Registry::notifications()`，
  `restart_server` 后需重新订阅。

### `init()` 注入的环境变量

| 变量 | 值 | 约束 |
|---|---|---|
| `MINK_HOME` / `HOME` | `<filesDir>/home` | 两个都要设，`load_user_layer` 两者都认 |
| `MINK_DEVICE_NAME` | `deviceInfo.marketName` / `productModel` | `init()` 可选传入，供多端互控配对与 mDNS 广播默认设备名 |
| `MINK_FONTS_DIR` | `<filesDir>/python-runtime/fonts` | `typst` 与 matplotlib/Pillow 共用这一份 |
| `MINK_PTC_BACKEND` / `MINK_PTC_MODE` | `native_python` / `tool`（无 stdlib 时 `off`） | 控制通道是每子进程的 `MINK_PTC_STDIO_CTRL=1`；IEC 只接受 stdio 三个 fd，fd 3 会被拒 |
| `MINK_NATIVE_PYTHON_STDLIB` | `python312.zip:…:/data/storage/el1/bundle/libs/arm64` | PYTHONPATH 形态；不设时 CPython 按 `argv[0]` 找 prefix 会退化 |
| `MINK_ENABLED_TOOLS` | 按能力拼 | 见下 |
| `MINK_CONTEXT_STRATEGY` | `fork_curator` | 见下 |

### 工具面

- 白名单**按能力拼**，不要在别处写死工具名：`RunCode` / `Python` 需 Python 运行时与 IEC
  都在；`Bash` 需 IEC socket；`WebSearch` / `WebFetch` 恒在，但 mink 0.14 起它们是**端点级**
  开关：端点写了 `[provider.web] client = true`（或 `[providers.<名>.web]`）**且**
  `[web.retrieval]` 有凭据才出现，否则以 `RetrievalUnavailable` 隐藏（聊天不受影响）。
  顶层 `[web]` 只剩否决权（`restrict` 只做 `&= unwrap_or(true)`），写 `true` 不会开启。
- **`SelectProjection` 必须与 `MINK_CONTEXT_STRATEGY=fork_curator` 成对出现**。白名单显式
  选了它而策略不是 `fork_curator` 时，`mink-core` 的 surface 解析会 `bail!`，**会话创建
  直接失败**（不是隐藏工具）。
- 环境变量在 `apply_env_overrides` 里晚于 user + project 合并，所以**手机端工作区级
  `.minkrc` 的 `[context] strategy` 会被覆盖**。这是刻意代价，不要"修"。
- MCP 元工具**不在这里判断**：hub 是后台异步连的，静态猜会抢跑（连完前建会话 →
  `unknown tool`），由 `mink-server` 装配 `AgentOptions` 时按就绪状态增删。

### mink 0.14 的服务端策略（手机端会被动接受）

这些不是本仓库能绕开的，改 `.minkrc` / 原生页面时要按它们设计：

- **项目级 `.minkrc` 不得声明或选择命名端点**：出现 `[providers]` / `[provider.default]` /
  `[web.retrieval]` / `[provider.web]` 时 `ProviderCatalog::from_layers` 直接 `bail!`，
  **会话创建失败**（不是降级）。工作区文件是 agent 可写的，这一点尤其容易踩。
- `PATCH /api/config?scope=workspace` 拒绕 `providers` / `provider_default`（422）；
  命名端点只能写在用户级 `$MINK_HOME/.minkrc`。
- `POST /api/sessions/{id}/provider` 要 `{provider, model?, expected_generation}`
  （`deny_unknown_fields`）：生成不对就 409；切换期间所有写操作（提交/附件/中断）
  也回 409 `session is switching or closed`。切换会替换 runtime 并广播 `Replaced`，
  SSE 由服务端重订阅——手机端 `restart_server` 会重建整个 Registry，web 侧自己重拉。
- 配置解析失败的错误只回第一行定位（`TOML parse error at line N`），不再回显源码；
  所以手机日志/UI 里看不到用户密钥。

### 商店版 / 开源版 product（华为帐号登录）

- 工程只有两个 product：`default`（开源/侧载，默认）与 `store`（AppGallery 上架）。
  唯一差异开关是 product 级 `buildOption.arkOptions.buildProfileFields.MINK_HUAWEI_LOGIN`，
  经 `BuildProfile` 生成常量在 ArkTS 读取；**不要**在代码里用设备 / 包名 / 环境变量做平台分支。
  `BuildProfile` 字段是字面量类型，需先赋给 `boolean` 再比较（见 `utils/huaweiAuth.ets`）。
- `store` 在 `EntryAbility` 入口强制门禁：未认证先加载 `pages/HuaweiLogin`（Account Kit
  `LoginWithHuaweiIDButton` 登录 + `AuthorizationWithHuaweiIDRequest` 申请 `profile` scope
  拉起头像昵称授权页，确认弹窗后把 openID/unionID/avatarUri/nickName 写入
  `<filesDir>/home/huawei-auth.json`），之后一次登录长期有效、不做服务端校验；
  `default` 下 `huaweiLoginRequired()` 恒为 false，不调用 Account Kit、不需要 `client_id`。
- 新增入口（通知跳转、分享 `onNewWant` 等）必须经过 `isHuaweiLoggedIn()`；登录前不创建
  `Index`，因此 mink 运行时与本地 HTTP 服务不会启动。
- **不要把 `client_id` 写进 `module.json5` 提交**：若应用 Client ID 与 APP ID 不同，`store` 发布需从 `HUAWEI_CLIENT_ID` 或 `$SIGN_DIR/client_id` 取值，由 `scripts/release-app.sh` 临时注入并恢复；两者相同时无需提供、脚本跳过注入。`module.json5` 没有 product 级变体。
- `app/build-profile.json5` 被 `.gitignore` 排除：改 product / target 映射必须同步
  `app/build-profile.example.json5`。

### 原生 ↔ Web 桥

`window.minkNative` 只有这 13 个方法；`MinkBridge` 与 `methodList` 必须一一对应：

| 方法 | 用途 | web 侧怎么用 |
|---|---|---|
| `getWorkspaceRoot()` | 当前工作区根（绝对路径） | 文件入口的初始目录 |
| `openWorkspaceRoot()` | 打开原生设置页 | 侧边栏入口 |
| `openWorkspaceFiles(path?)` | 打开原生文件管理器 | 侧边栏 / 设置页 |
| `openFile(path)` | 系统预览沙箱内文件，返回 `bool` | `nativeBridge()?.openFile !== undefined` 才渲染 |
| `shareFile(path)` | 分享沙箱内文件，返回 `bool` | 同上 |
| `openUrl(url)` | 外链交系统浏览器，只收 http(s)，返回 `bool` | 统一走 `openExternalUrl` |
| `canDownload()` | 下载委托是否就绪 | 轨迹「导出 HTML」的可见性 |
| `setThemeMode(mode)` | `light` / `dark` / `system`；`system` 回到 `COLOR_MODE_NOT_SET` | 主题切换，传**原始偏好**而不是解析后的明暗 |
| `shareText(text)` | 系统分享面板；≤60k 字符，超限返回 `false` | 消息气泡「分享」，仅 `shareText !== undefined` 时渲染 |
| `setKeepScreenOn(on)` | 有运行中会话时保持常亮（原生设置页开关，默认关） | `nativeSetKeepScreenOn` |
| `scanQrCode()` | 同步启动 Scan Kit 扫描 `mink-pair-v2` 二维码（返回是否已拉起）；勿用 `asyncMethodList`，ArkWeb 不会等待其 Promise | 配对弹窗「扫码配对」，与 `takeScanResult` 同时存在时才渲染 |
| `takeScanResult()` | 读取扫码状态：`pending` / `ok:<内容>` / `empty` | `nativeScanQrCode` 每 120ms 轮询，拿到结果后自动触发配对 |
| `closeApp()` | 退出应用 | Web 没有可处理的返回时 |

- web 侧一律用 mink 仓库 `data/native.ts` 的包装函数，不直接碰 `window.minkNative`。
- 新增桥方法要同步三处：`MinkBridge`、`methodList`、`data/native.ts`。
- **同一份 web 资产不分叉**：桌面没有这个对象，按存在性渲染，不要加平台分支。

### 下载与外链必须走桥

ArkWeb 没开 `onWindowNew`，`target="_blank"` / `window.open` 会被静默吞掉；
`Content-Disposition: attachment` 也没有默认承接者。

- 外链 → `openUrl`；非 http(s) 直接丢弃。
- 下载 → `WebDownloadDelegate` 落到 `<filesDir>/downloads`，完成即 `toast` + 交给系统打开
  （沙箱文件用户找不到，只写文件等于"点了没反应"）。
- 原生宿主下的导出链接用 `download` 而**不是** `target="_blank"`：裸的同 frame 导航在
  404 时会把整个应用换成 JSON 错误页。

### 保活与清扫

- `DATA_TRANSFER` 长时任务**只在 `hasRunningSessions()` 为真时**申请，回前台立即释放。
  空转保活费电，也会被系统判为滥用。
- `init()` 起的 30s task 按 `idle_close_secs`（1800s）关空闲会话，并清扫被 turn 超时强制
  `Closed` 的 runtime。每 tick 重新从 `REGISTRY` 取 `Registry`——`restart_server` 会整体
  替换它，spawn 时捕获的 `Arc` 会变成孤儿。

## 改动落点

| 要改什么 | 改这里 | 还要同步 |
|---|---|---|
| 工具白名单、环境变量、清扫 | `rust/src/lib.rs` 的 `init()` | — |
| Shell 执行 | `rust/src/{iec,shell_backend}.rs` | — |
| `Python` / `RunCode` | `rust/src/{native_py,python_backend}.rs`、`native/pycmd.c` | `make pycli` |
| `typst` 命令 | `rust/typst-cmd/` | `make typst`；桌面可直接 `cargo run -p typst-cmd` 迭代 |
| 桥方法 / 下载 / 生命周期 | `app/entry/src/main/ets/pages/Index.ets` | mink 仓库 `apps/web/src/data/native.ts` |
| 商店版登录门禁 / product 开关 | `entryability/EntryAbility.ets`、`pages/HuaweiLogin.ets`、`utils/huaweiAuth.ets` | `app/build-profile.example.json5`、`scripts/release-app.sh` |
| 原生页面（设置 / 文件 / 对话） | `app/entry/src/main/ets/pages/*.ets` | — |
| 文件打开 / 分享 / 删除的权限判定 | `utils/{fileActions,protectedPaths}.ets` | — |
| **Web UI 本身** | **不在本仓库**：mink 仓库 `apps/web` | 重编 `.so` 会自动构建并嵌入 |
| 构建目标 / 签名 | `Makefile`、`scripts/` | — |

## 设备平台约束

这些是"别试图绕"的限制，代码形状因此可能看起来奇怪：

| 约束 | 后果 | 现有应对 |
|---|---|---|
| `execve` 被禁（IEC 自报 `caps.exec = 0`） | `Bash`、`subprocess` 全部不可用 | 注入 `ShellBackend`（IEC `fork` + `dlopen` 命令 `.so`） |
| 系统没有 `python3` | `Python` / `RunCode` 无解释器 | 随包 `libpython3.12.so` + `libpycli.so`，每次调用一个干净子进程 |
| 参考项目的 `libpycmd.so` 是 socket 桩 | `python3` 连 `py-runner.sock` 失败 | 自编 `native/pycmd.c` → `libpycli.so` |
| 沙箱 `linkat` 被拒 | 两阶段提交失败 | `ImageCache::commit`、`AttachmentStore::commit` 降级 `rename` |
| `os.environ` 在解释器初始化时缓存 | Rust 侧 `set_var` 对 Python 不可见 | 控制 fd 与 `sys.path` 在 Python 里注入 |
| 目录 fsync 被拒 | 持久性确认失败 | 视为 best-effort |
| `READ_WRITE_DOWNLOAD_DIRECTORY` 是 `system_basic` 受限权限 | debug 签名不弹授权框，正式证书还要 AGC 的 ACL | **不申请**：工作区固定在沙箱，产物经分享/下载交给用户 |
| 没有 LaTeX / Chrome / pandoc | 常规 PDF 工具链不可用 | 随包 `typst` 命令 |
| WebView 常驻 194–217 MB | 低端机吃紧 | 已接受 |

## 验证

```bash
make test                     # fmt + clippy(mink-mobile) + clippy(typst-cmd) + typst-cmd 单测
```

前端在 mink 仓库：`cd ../mink/apps/web && npx tsc --noEmit && npx vitest run`。

构建与装机：`make sync` → `make build` → `make deploy DEVICE=<ip:port>`（`default` product，开源/侧载版，无需登录），
细节见 [build](./docs/build.md)。

商店版构建：`make app`（`store` product，带华为帐号登录；需已登记指纹的正式证书；若 Client ID 与 APP ID 不同才需 `HUAWEI_CLIENT_ID` / `$SIGN_DIR/client_id`）。

两个 product 的 ArkTS 编译验证（本机调试证书即可，不需要 AGC）：

```bash
cd app && DEVECO_SDK_HOME="$HOME/Downloads/command-line-tools/sdk" \
  "$HOME/Downloads/command-line-tools/hvigor/bin/hvigorw" assembleHap \
  --mode module -p module=entry@default -p product=store -p buildMode=debug --no-daemon
```

真机验收：`Bash` / `Python` / `RunCode`（含 `await tools.X()`）/ `WebSearch` / `WebFetch` /
图片附件与读图 / 上传文件 / 多工作区 / 后台保活 / `typst compile` 出 PDF 与 PNG /
轨迹「导出 HTML」（含 404 时不导航）/ 外链拉起系统浏览器 / 空闲会话被 reaper 关闭后返回 404。

## 已知陷阱

| 现象 | 原因 |
|---|---|
| release 包里没有任何 ArkTS 日志 | release 构建吞掉 info 级日志（`console.info`、`hilog.info`），打点只能用 `console.error` |
| Rust 的 `eprintln!` 在 hilog 里找不到 | 不进 hilog，端口之类只能从 `/proc/<pid>/net/tcp` 扫 |
| 端口 | 首选固定 `18765`；端口一变 origin 就变，ArkWeb 缓存与 `localStorage` 一起作废 |
| `aa start` 报 `10106102` | 设备锁屏，developer mode 下不会自动解锁；`power-shell wakeup` + 手动解锁 |
| hilog 采样数据离谱 | pid 会复用，必须用时间窗（`aa start` 之后）过滤 |
> 原生组件编译、第三方包与补丁相关的坑统一记在 [native-build](./native-build/README.md)；构建、安装、资产边界见 [build](./docs/build.md)；运行时症状对照见 [troubleshooting](./docs/troubleshooting.md)。

## 未完成

- 深度保活策略（当前只有 `DATA_TRANSFER` 长时任务，熄屏 30 秒验证存活）。
- 设备冷启动未测（清页缓存需 root），当前只有进程冷启动数据。
- 原生设置页与文件页的排版打磨。
