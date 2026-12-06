# Web 外链与下载：宿主接入计划

> 状态：已实施（2026-12-06）。来源：mink 仓库 `apps/web` 的轨迹「导出 HTML」在鸿蒙端点击无响应；会话里的外链同样失效。

## 现状（已核实）

`app/entry/src/main/ets/pages/Index.ets` 的 `Web` 组件只开了 `domStorageAccess` / `databaseAccess` /
`javaScriptAccess` 与 `javaScriptProxy`；**没有** `multiWindowAccess`、
**没有** `onWindowNew`、**没有**下载委托。

后果：

- `target="_blank"` / `window.open(..., '_blank')` 的外链被 ArkWeb 静默吞掉（点击没反应）。
- `Content-Disposition: attachment` 的下载同样没有承接者。

## 已实施的方案

### 1. `minkNative.openUrl(url)`

- `MinkBridge` 新增 `openUrl(url: string): boolean`：只接受 `http` / `https`，其余返回 `false`；
  用 `Want`（`action: 'ohos.want.action.viewData'` + `uri: url`）经 `startAbility(...)`
  拉起系统浏览器；失败记 `console.info` 并返回 `false`。纯 ArkTS，不动 `rust/` / `native/`。
- `javaScriptProxy.methodList` 加 `'openUrl'`、`'canDownload'`。
- Web 侧：`data/native.ts` 的 `nativeOpenUrl()` 包一层；`Conversation.tsx` 的
  `openExternalLink` 先试宿主，拒绝了才 `window.open`；`WebBlock.tsx` 的 `SafeLink`
  改走同一个 `openExternalLink` 委托（`render.tsx` 的 markdown 外链早就在这条委托上）。

### 2. 下载委托

实际用的是 ArkWeb 自己的下载 API，**没有**用 `@ohos.request`：

- `webview.WebDownloadDelegate` + `onBeforeDownload`：把文件落到
  `<filesDir>/downloads`，文件名取 `item.getSuggestedFileName()`（即 `Content-Disposition`
  的 `filename`，服务端给的是 `session-<id>-trace.html`），经 `safeDownloadName()`
  只留最后一段并去掉控制字符，回退 `download`。
- **导出必须给出可见结果**：文件落在应用沙箱，用户从系统文件管理器根本找不到它——
  只把文件写下去，从使用者角度就是“点了没反应”。所以：
  - `onDownloadFinish`：先 `promptAction.showToast('已导出：<文件名>')`，再把文件交给
    系统（`Want` + `viewData` + `FLAG_AUTH_READ_URI_PERMISSION`）——html 由浏览器
    渲染，浏览器自带保存，用户真正拿到东西。
  - 没有应用承接时退回分享面板（`sharePath`），至少能把它发出去。
  - `onDownloadFailed`：同样 toast，带上 `getLastErrorCode()`。
- 打开/分享用 `revealExport()` 而不是 `openWithSystem()`：后者只报“已发起”，
  `startAbility` 的 promise 拒绝也看不到；导出场景下“以为打开了实际什么都没发生”
  就是这个 bug 本身。
- 注册时机在 `onPageEnd`：`setDownloadDelegate` 要求 controller 已绑定到 Web 组件。
- Web 侧：「导出 HTML」从「无原生桥」改为「无桥，或 `minkNative.canDownload?.() === true`」。
- **原生宿主下的链接用 `download` 而不是 `target="_blank"`**：实测 404 时的行为是分岔的——
  裸的同 frame 导航会把整个应用替换成 `{"code":404…}` 错误页；而 `download` 把
  JSON 当成一次失败的下载（`trace.json`、`onDownloadFailed` code=33），页面不动。
- 不动 `multiWindowAccess` / `onWindowNew`。

### 3. 真机验证清单（已跑过）

- 外链：网页来源卡片链接拉起系统浏览器（Huawei Browser 打开原文）→ 通过。
- 导出：轨迹视图「导出 HTML」可见，点击后 toast「已导出：…」+ 浏览器渲染报告 → 通过。
  会话已被删掉（404）时应用**不导航**，只报一次下载失败（code=33）→ 通过。
- 硬件返回栈仍按「后开的先关」（轨迹 → 对话 → 退出应用）→ 通过。
- **不出现**「页面版本比服务端旧」横幅：`/api/version` 报的 bundle 名与嵌入的
  `index-*.js` 一致。

## 不做

- 不在 Web 侧用 `blob:` + `<a download>` 兜底：没有下载委托时 ArkWeb 同样静默，且未实机验证。
- 不改 mink 仓库的 trace 只读契约（不写会话目录、不带工具输入输出）。
- 不申请公共下载目录权限：文件落在应用沙箱 `downloads/`（不在受保护前缀里，
  可从原生文件管理器浏览）。**不依赖用户去那里找**：下载完成即交给系统打开。
