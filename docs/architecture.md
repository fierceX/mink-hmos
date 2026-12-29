# 架构

> 更新日期：2026-12-30

进程模型、请求链路，以及原生与 Web 之间那条刻意画窄的边界。

## 多端设备互控

Rust 桥在取得回环端口后用 `peer-lan` + `peer-relay` 装配设备互控（`init()` 通过 `MINK_DEVICE_NAME` 传入设备机型名作为默认配对名称），身份和授权随应用私有 `home/peer` 持久化（`peers.json` schema v4，自动迁移旧版）。用户在设备切换器打开「设备互控设置…」即可直接启用，无需选择本机 IP：同子网优先 mDNS 自动发现并在 60 秒内核对 8 位 EKM 数字；跨网场景可保存最多 16 组自建 `mink-relay`、并发启用最多 4 组，并选择自动择优（低延迟优先 + 活跃隧道防抖）或指定优先（按序回退 + 离线冷却）；也可在独立全列「中继管理页」（`?view=relays`）中增删改查、测速、切换模式及向已授权远端设备增量推送同步。点击「扫码配对」通过 `window.minkNative.scanQrCode` 调起鸿蒙 Scan Kit 扫描电脑端生成的 `mink-pair-v2` 二维码（含 `relay_fps` 多中继指纹交集），核对主机指纹与 8 位核对码，邀请端支持勾选「同时允许它控制本机」一步完成授权。回到同一内网后，中继会话会通过已配对 mDNS 与端到端 `/status` 携带的 `lan_addrs` 自动切回 `LAN 直连`。

ArkWeb 继续只访问本机 loopback HTTP。Rust 在自动筛选的有效私网网卡与中继通道上运行 Ed25519 RPK TLS 1.3 双向认证，按显式白名单转发会话与 SSE 流。系统挂起进程时无法保证可达，远端失联时页面流内直接提供「重试连接 / 切回本机」按钮，服务重启后也可一键恢复。

## 进程模型

整个应用只有**一个进程**，四层从上到下：

```
┌───────────────────────────────────────────────────────────┐
│ ArkTS（UIAbility / 四个 Page）                              │
│   Index.ets         ArkWeb 宿主 + window.minkNative 桥      │
│   AppSettings.ets   工作区位置与版本信息                       │
│   WorkspaceFiles.ets 目录树（系统打开 / 分享 / 删除）         │
│   Workspaces.ets    删除一个工作区的全部对话                   │
├───────────────────────────────────────────────────────────┤
│ ArkWeb（Chromium）                                          │
│   http://127.0.0.1:<port>  ← mink 的 React 工作台            │
├───────────────────────────────────────────────────────────┤
│ Rust：libmink_mobile.so（NAPI cdylib）                       │
│   tokio 多线程运行时 · Registry · 启动参数                   │
├───────────────────────────────────────────────────────────┤
│ mink-server（会话层 + REST/SSE） → mink-core（agent 内循环） │
│   工具执行：IEC shell · python3 子进程 · PTC               │
└───────────────────────────────────────────────────────────┘
```

**服务端没有独立进程**：HTTP 与 agent 内循环都在应用进程里，没有外部运行时，也没有第二份
配置来源。工具执行会 fork 子进程（IEC 命令、`python3`），但全部在应用沙箱内，不依赖系统提供。

## 启动序列

启动分两段：**先把 WebView 挂上，重资产延后**。这个结构是按实测调过的，
分段耗时见 [性能](./performance.md)。

`Index.aboutToAppear()`：

1. 把 `downloadDelegateReady` 归零（页面实例重建时 controller 是新的）。
2. 从 `display` 同步取屏幕宽度写进 `AppStorage('minkViewportWidth')`，供
   `javaScriptOnDocumentStart` 在页面脚本之前注入——否则首帧会先按宽屏排一版再收回。
3. `setTimeout(0)` 让出首帧后调 `boot()`。

`Index.boot()`（同步路径，只做必要的）：

1. 建工作区目录（`<filesDir>/workspace`）。
2. 更新全局指令：把 `rawfile/AGENTS.md` 的标记块写进 `<filesDir>/.mink/AGENTS.md`，
   只替换 `<!-- mink:device-env:begin/end -->` 之间的内容，块外的用户指令原样保留。
3. launcher 指纹没命中（首装 / 刚更新）时 `await IecRuntime.ensure()`：要重写 200+ 个
   launcher 并枚举 toybox applet，必须在安静窗口做，否则会和 WebView 抢 CPU。
   指纹命中时这一步跳过。
4. `mink.init(home, model, 2, stdlib, iecSocket)`：Rust 侧建 Registry、注入后端、起 tokio。
5. `mink.startServer()` 返回端口，`this.url` 被赋值，`Web` 组件随之创建。

`Web` 组件首次加载之后：

6. 揭开首帧遮罩（`onPageEnd` 与 `onFirstContentfulPaint` 都置 `revealed = true`），
   `onPageEnd` 里顺便注册下载委托——`setDownloadDelegate` 要求 controller 已绑定。
7. 再让出 800 ms 调 `prepareRuntimes()`：解 Python 运行时（`python312.zip` /
   `site-packages.zip` / `extras.zip` / `fonts.zip` → `<filesDir>/python-runtime`，
   写 `.ready`）与补 IEC 准备，两者并行。

**不随包播种 `.minkrc`**：用户级配置靠「应用设置 → 导入配置文件」写入，应用不会在
工作区生成它。

## 请求链路

一次用户输入：

```
Web 工作台 ── POST /api/sessions/{id}/turn ──► mink-server
                                                └─ Registry → AgentRuntime
                                                     ├─ 压缩 / LLM 流式请求（SSE 回传）
                                                     └─ 工具调用 → ToolRunner
                                                          ├─ Read/Write/Edit/…（内置）
                                                          ├─ Bash   → ShellBackend
                                                          ├─ Python → PythonBackend
                                                          └─ RunCode → PtcRuntime
```

事件经 `/api/sessions/{id}/stream`（SSE）推回浏览器。响应整体挂了 `CompressionLayer`
（gzip/brotli），但 SSE 不受影响：tower-http 的默认 predicate 排除 `text/event-stream`，
不会攒帧。

原生页面不走 SSE：它们改完会话数据后靠 `AppStorage('minkSessionsChanged')` 触发
`Index.onPageShow` 派发事件通知 Web（见下）。

## 通知

- `mink-server` 进程级 `NotificationHub` 聚合本机与远端通知（对话完成 / 失败、Goal 需人工介入 / 终态、新设备配对请求），Web 通知中心通过 `/api/notifications` 与 `/api/notifications/stream` 展示并支持点击一键跳转；ArkWeb 通过 `window.minkNative` 识别移动宿主后对本机事件静默，避免与原生通知栏重复。
- 原生后台通知仍由 ArkTS `SessionNotifier` 在后台轮询本机 `/api/sessions`：仅在「运行→非运行」与待确认数增加两种边沿发本地通知，无运行中会话即停止轮询省电；设置页可开关通知与顶部条幅，点击通知直达对应会话。

## 上下文投影

mink 的选择投影（ForkCurator）在手机上是**强制开启**的：`MINK_ENABLED_TOOLS` 里含
`SelectProjection`，同时 `MINK_CONTEXT_STRATEGY=fork_curator`。

两者必须绑在一起：`mink-core` 的 surface 解析在「白名单显式选了 `SelectProjection`、
策略却不是 `fork_curator`」时直接 `bail!`，会话创建失败。环境变量在 `apply_env_overrides`
里晚于 user + project 合并，所以**工作区级 `.minkrc` 的 `[context] strategy` 在手机端被
覆盖**——宿主在 init 时看不到每个工作区的配置，没有别的宿主侧解法。

curator 是进程内的 `SubAgentExecutor`，只用 `Read` / `Grep` 读 `session://current*`，
不需要 `execve`，设备上本来就能跑。投影分隔条由 `mink-server` 的 `ContextProjectionSink`
经 SSE 推给 Web；轨迹视图按 `projection_outcome=committed` 过滤代次。

## 三条执行后端

设备禁止 `execve`，系统也没有 `python3`——所以三条路径都必须替换：

### `Bash` → IEC

`IecShellBackend` 把 mink 的 `ShellBackend` 接到 IEC exec 服务：命令由 IEC 在 `fork` 出的子进程里 `dlopen` 随包签名过的 `.so`（mksh、toybox、git、curl…）执行。

- 控制通道是 Unix socket，`OP_EXECUTE` 拿 pid、`OP_WAIT` **轮询**到 `state == 1` 才拿到退出码。
- 整体共享一个截止时间；超时后 `SIGKILL` 兜底（`pid > 0` 才杀，避免误伤进程组）。
- stdout/stderr 由独立线程流式回传，进程退出后再给 1 秒收尾窗口——`cmd &` 的后台子进程不会拖住返回。

### `Python` → `python3` 子进程

与桌面端的 `ProcessPythonBackend` 同构：每次调用起一个 `python3 -B -W ignore -c <script>`
子进程（`NativePythonBackend` → IEC → `libpycli.so`）。

- **状态天然隔离**：`sys.modules`、`os.environ`、cwd、打开的 fd 都是新的，
  一次调用改的全局状态不会漏到下一次。
- **崩溃不伤宿主**：脚本里的 `os._exit()`、C 扩展段错误只带走子进程。
- **超时可杀**：IEC 收不到退出就 `SIGKILL`，不靠 `sys.settrace` 钩子。
- 需要相对路径时由子进程 `chdir` 到会话 cwd（`pre_exec` 那一步在 `libpycli` 里）。

### `RunCode` → PTC（同样是子进程）

`NativePythonPtcRuntime` 复用 mink 的 `bootstrap.py`，控制通道走 **stdio**
（`MINK_PTC_STDIO_CTRL=1`，与 WASI 后端同一模式；IEC 只接受 stdio 三个 fd，
`MINK_PTC_CTRL_FD=3` 会被服务端以 EINVAL 拒绝）：

- 宿主建 socketpair，子进程那端的两个 dup 接 fd 0 / fd 1，宿主那端跑 `drive_bootstrap`。
- 工具调用、输出限额、`done` 帧都在 bootstrap 协议里，不依赖宿主解释器。
- 协议结束后收尸；不退（紧循环、卡在 C 扩展里）就 `SIGKILL`。
- 因为不再共用进程内解释器，PTC 里的 `tools.Python` 也不会自锁。

## PDF 输出：`typst` 命令

设备上没有 LaTeX、Chrome、pandoc，也不能执行外部二进制——所以排版能力随包提供：
`rust/typst-cmd` 编出一个 IEC 命令 `.so`（`libtypst.so`，入口 `iec_typst_main`），
由 `Bash` 直接调用：

```
typst compile 报告.typ -o 报告.pdf
```

- **没有 fork 之外的额外进程**：IEC 本来就在 `fork` 出的子进程里 `dlopen` 命令，
  typst 只是其中一个命令；进程退出后内存整块回收，不占宿主。
- **入口是 C ABI**：launcher 写的是 arity 2，所以导出
  `int iec_typst_main(int argc, char **argv)`；内部 `catch_unwind` 把 panic 变成退出码 101，
  不调 `std::process::exit()`——进程收尾归 IEC。
- **字体只认随包目录**：`<filesDir>/python-runtime/fonts/`（宿主在 `init()` 里把它
  注入成 `MINK_FONTS_DIR`，`TYPST_FONT_PATHS` 可覆盖），与 Python 侧的
  matplotlib/Pillow 共用同一份，子集嵌入 PDF。
- **不落临时文件**：沙箱里 `/tmp` 有意不存在，PDF/PNG 在内存里生成后直接写目标路径。

## 原生 ↔ Web 边界

两侧职责划分明确：

| 归属 | 内容 | 为什么 |
|---|---|---|
| Web（`apps/web`） | 模型 / 端点 / api_key / 工具开关 | 跨端一致，桌面端也用 |
| 原生（`AppSettings.ets`） | 工作区位置、版本信息 | 平台能力，Web 层无法表达 |

连接方式是 ArkWeb 的 `javaScriptProxy`：宿主注入 `window.minkNative`，web 侧按存在性条件渲染入口。

```ts
window.minkNative?.getWorkspaceRoot?.()   // 当前工作区根（绝对路径）
window.minkNative?.openWorkspaceRoot?.()  // 打开原生设置页
window.minkNative?.openWorkspaceFiles?.() // 打开原生目录树
window.minkNative?.openFile?.(path)       // 系统预览沙箱内文件
window.minkNative?.shareFile?.(path)      // 分享沙箱内文件
window.minkNative?.openUrl?.(href)        // 外链交给系统浏览器（只收 http/https）
window.minkNative?.canDownload?.()        // 下载委托是否就绪（门控轨迹「导出 HTML」）
window.minkNative?.setThemeMode?.(dark)   // 主题同步给原生页面
window.minkNative?.setKeepScreenOn?.(on)   // 有运行中会话时保持屏幕常亮
window.minkNative?.scanQrCode?.()         // 启动 Scan Kit 扫码配对（同步返回是否拉起）
window.minkNative?.takeScanResult?.()     // 轮询扫码结果：pending / ok:<内容> / empty
window.minkNative?.closeApp?.()           // Web 没有可处理的返回时退出应用
```

ArkWeb 没开 `onWindowNew`、也没有默认下载承接者，所以 `target="_blank"` 与
`Content-Disposition: attachment` 都会被静默吞掉——外链与下载必须由这两项桥接显式接住。

桌面浏览器没有这个对象，所以**同一份 web 资产不需要为平台分叉**。

## 存储布局

| 路径 | 内容 |
|---|---|
| `<filesDir>/home/.minkrc` | 用户级配置（由「导入配置文件」或 Web 设置写入，应用不随包播种） |
| `<filesDir>/home/app-settings.json` | 原生设置：工作区根目录 |
| `<filesDir>/workspace` | 默认工作区 |
| `<filesDir>/python-runtime/` | 解压后的标准库、三方包与 C 扩展；`fonts/` 是 typst 与 matplotlib 共用的字体 |
| `<filesDir>/.mink/` | 会话元数据、图片缓存、artifacts；`AGENTS.md` 是全局指令，每次启动只替换其中的 `mink:device-env` 标记块 |
| `<filesDir>/downloads/` | Web 触发的下载（轨迹 HTML），文件名取 `Content-Disposition`；不在受保护前缀里，可分享/删除。下载完成即交给系统打开，不靠用户来这里找 |

会话层在 `<filesDir>` 下的项目目录里保存 `conversation.jsonl`、`todos.json` 等，与桌面版同一套结构。

## 生命周期与保活

- `onBackground`：**只有 `mink.hasRunningSessions()` 为真时**才申请 `DATA_TRANSFER` 长时任务；否则主动释放。空转保活费电，也会被系统判为滥用。
- `onForeground`：立即停止长时任务。
- `onBackPress`：有 WebView 历史时回退并消费事件，否则交回系统。
- 会话清扫：`init()` 起的后台 task 每 30s 按 `idle_close_secs`（1800s）关空闲会话，
  并清扫被 turn 超时强制 `Closed` 的 runtime（与 `mink-server` 的 idle reaper 同构）。
  `idle_close_secs` 不读配置：宿主启动时不经过 `ServerConfig`，这里用与它相同的默认值。

## 配置分层与设置页

两层 `.minkrc`，作用域由服务端解析，客户端不传路径：

| 层 | 文件 | 入口 | 生效时机 |
|---|---|---|---|
| 用户级 | `<filesDir>/home/.minkrc`（桌面 `~/.minkrc`） | 原生页「导入配置文件」；Web 设置 `scope=user` | 保存即热重载，**新会话生效** |
| 工作区级 | `<workspace>/.minkrc` | Web 设置 `scope=workspace` | 新建会话时读取，覆盖用户层 |

Web 设置（`apps/web` 的 `ProviderSettings`）是跨端同一份组件：`GET/PUT /api/config?scope=user`
由 `mink-server` 按 `$MINK_HOME`（手机上是 `<filesDir>/home`）定位用户层，写完直接调
`Registry::reload_user_layer()`。

宿主的增量注入（手机端的 vision 模型默认值）注册成 `with_user_layer_overlay`：
合并方向是"用户层在上"，而且 reload 会重放它。图片输入能力**不再由宿主注入**：`provider.image_input`
优先，没写时看 `vision_models` 是否含当前模型，所以设置页的开关改完对新会话立即生效。

### 原生页面

| 页面 | 职责 |
|---|---|
| `Index.ets` | ArkWeb 宿主 + 原生桥；把端口写进 `AppStorage('minkPort')` |
| `AppSettings.ets` | 工作区位置、用户配置导入、版本；两个入口跳转到文件管理器与对话管理 |
| `WorkspaceFiles.ets` | 文件管理器：目录进出、系统预览、分享、**删除**（沙箱内且非受保护路径、仅空目录、符号链接不进入） |
| `Workspaces.ets` | 删除一个工作区的**全部对话**（`DELETE /api/sessions/{id}`），工作区文件保留 |

文件管理器删除的三道闸在 `utils/protectedPaths.ets` 里统一判定：`home`（凭据）、`.mink`（对话）、
`python-runtime`、IEC sysroot 受保护。注意这台设备上 `fileIo.rmdirSync` 会**递归删目录**，
所以"只删空目录"必须自己先 `listFileSync` 检查。

原生页面改完会话数据后**不整页重载 WebView**：页面把 `AppStorage('minkSessionsChanged')` 置 1，
`Index.onPageShow` 消费后 `runJavaScript` 派发 `mink:sessions-changed`，Web 侧
`useSessionCatalog` 监听该事件（以及 `visibilitychange`）重新拉 `/api/sessions`。

## 安全边界

- HTTP 只绑 `127.0.0.1`；`start_server` 装上 `apply_security_layer`（`HostGuardConfig::from_bind_host("127.0.0.1")`）：只允许 loopback 的 `Host`，非只读请求里 `Sec-Fetch-Site: cross-site` 或对不上的 `Origin` 直接 403。
- 普通文件上传用排他发布（`persist_noclobber`，沙箱不支持 `linkat` 时降级 `O_CREAT|O_EXCL`），同名 409，不跟随符号链接。
- `.minkrc` 的正文读取在文件接口里返回 403；配置保存用 0600 临时文件原子替换。
- 工作区路径必须绝对；`GET /api/workspace` 只校验不建目录，建目录走 `POST`。
