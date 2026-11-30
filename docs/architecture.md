# 架构

> 更新日期：2026-11-29

进程模型、请求链路，以及原生与 Web 之间那条刻意画窄的边界。

## 进程模型

整个应用只有**一个进程**，四层从上到下：

```
┌───────────────────────────────────────────────────────────┐
│ ArkTS（UIAbility / 三个 Page）                              │
│   Index.ets         ArkWeb 宿主 + window.minkNative 桥      │
│   AppSettings.ets   工作区根 / 下载目录权限                   │
│   WorkspaceFiles.ets 目录树（系统打开 / 分享）                │
├───────────────────────────────────────────────────────────┤
│ ArkWeb（Chromium）                                          │
│   http://127.0.0.1:<port>  ← mink 的 React 工作台            │
├───────────────────────────────────────────────────────────┤
│ Rust：libmink_mobile.so（NAPI cdylib）                       │
│   tokio 多线程运行时 · Registry · 启动参数                   │
├───────────────────────────────────────────────────────────┤
│ mink-server（会话层 + REST/SSE） → mink-core（agent 内循环） │
│   工具执行：IEC shell · 内嵌 CPython · PTC                   │
└───────────────────────────────────────────────────────────┘
```

没有子进程、没有外部运行时、没有第二份配置来源。

## 启动序列

`Index.boot()` 按顺序做六件事，任何一步失败都会把错误显示在加载页：

1. 建工作区目录（`<filesDir>/workspace`）。
2. 播种用户级配置：`rawfile/minkrc` → `<filesDir>/home/.minkrc`，**只在文件不存在时写**。
3. 准备 Python 运行时：把 `rawfile/python312.zip` / `site-packages.zip` / `extras.zip` 解到 `<filesDir>/python-runtime`，写 `.ready` 标记。
4. 初始化 IEC 执行核（fake root、launcher、toybox applet）。
5. `mink.init(home, model, 2, stdlib, iecSocket)`：Rust 侧建 Registry、注入后端、起 tokio 运行时。
6. `mink.startServer()` 返回端口，ArkWeb 加载 `http://127.0.0.1:<port>`。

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

事件经 `/api/sessions/{id}/stream`（SSE）推回浏览器；同一份数据也用于 ArkTS 侧的调试。

## 三条执行后端

设备禁止 `execve`，系统也没有 `python3`——所以三条路径都必须替换：

### `Bash` → IEC

`IecShellBackend` 把 mink 的 `ShellBackend` 接到 IEC exec 服务：命令由 IEC 在 `fork` 出的子进程里 `dlopen` 随包签名过的 `.so`（mksh、toybox、git、curl…）执行。

- 控制通道是 Unix socket，`OP_EXECUTE` 拿 pid、`OP_WAIT` **轮询**到 `state == 1` 才拿到退出码。
- 整体共享一个截止时间；超时后 `SIGKILL` 兜底（`pid > 0` 才杀，避免误伤进程组）。
- stdout/stderr 由独立线程流式回传，进程退出后再给 1 秒收尾窗口——`cmd &` 的后台子进程不会拖住返回。

### `Python` → 内嵌 CPython

`libpython3.12.so` 随包分发，`NativePythonBackend` 在进程内 `PyRun_String` 执行脚本，复用同一套 GIL 与包装器：

- 相对路径的 `open` 绑定到会话 cwd（**不改进程 cwd**）。
- 死循环由 trace 钩子按截止时间抛 `TimeoutError`。
- 输出按 UTF-8 字符边界截断。

### `RunCode` → PTC

`NativePythonPtcRuntime` 复用 mink 的 `bootstrap.py`：

- 以非 `__main__` 名字加载源码，显式把控制流的两个 fd 交给 `run_embedded(reader, writer)`。
- 嵌入模式保留宿主 cwd、环境与共享解释器的 `sys.stdout` / `sys.modules`；脚本输出、`print`、`sys` 与相对 `open` 都按运行隔离，`workspace` 暴露项目目录。
- `Python` 工具从 PTC 绑定里移除——内嵌解释器是单例且运行期间持有锁，嵌套调用会自锁。

## 原生 ↔ Web 边界

两侧职责划分明确：

| 归属 | 内容 | 为什么 |
|---|---|---|
| Web（`apps/web`） | 模型 / 端点 / api_key / 工具开关 | 跨端一致，桌面端也用 |
| 原生（`AppSettings.ets`） | 工作区根目录、下载目录权限、运行时实况 | 平台能力，Web 层无法表达 |

连接方式是 ArkWeb 的 `javaScriptProxy`：宿主注入 `window.minkNative`，web 侧按存在性条件渲染入口。

```ts
window.minkNative?.getWorkspaceRoot?.()   // 当前工作区根（绝对路径）
window.minkNative?.openWorkspaceRoot?.()  // 打开原生设置页
window.minkNative?.openWorkspaceFiles?.() // 打开原生目录树
```

桌面浏览器没有这个对象，所以**同一份 web 资产不需要为平台分叉**。

## 存储布局

| 路径 | 内容 |
|---|---|
| `<filesDir>/home/.minkrc` | 用户级配置（首次启动播种，之后不覆盖） |
| `<filesDir>/home/app-settings.json` | 原生设置：工作区根目录 |
| `<filesDir>/workspace` | 默认工作区 |
| `<filesDir>/python-runtime/` | 解压后的标准库、三方包与 C 扩展 |
| `<filesDir>/.mink/` | 会话元数据、图片缓存、artifacts |

会话层在 `<filesDir>` 下的项目目录里保存 `conversation.jsonl`、`todos.json` 等，与桌面版同一套结构。

## 生命周期与保活

- `onBackground`：**只有 `mink.hasRunningSessions()` 为真时**才申请 `DATA_TRANSFER` 长时任务；否则主动释放。空转保活费电，也会被系统判为滥用。
- `onForeground`：立即停止长时任务。
- `onBackPress`：有 WebView 历史时回退并消费事件，否则交回系统。

## 安全边界

- HTTP 只绑 `127.0.0.1`；`mink-server` 的中间件校验 `Host`、非只读请求的 `Origin` / `Sec-Fetch-Site`。
- 普通文件上传用排他发布（`persist_noclobber`，沙箱不支持 `linkat` 时降级 `O_CREAT|O_EXCL`），同名 409，不跟随符号链接。
- `.minkrc` 的正文读取在文件接口里返回 403；配置保存用 0600 临时文件原子替换。
- 工作区路径必须绝对；`GET /api/workspace` 只校验不建目录，建目录走 `POST`。
