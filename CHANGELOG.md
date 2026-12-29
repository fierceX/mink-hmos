# Changelog

## 1.0.2 (2026-12-30)

Mink `1.0.0-RC3` 对应应用版本 `1.0.2`。

- 应用版本号升至 `1.0.2`（versionCode 1013），设置页展示版本 `Mink 1.0.0-RC3`；运行时依赖 mink `v1.0.0-rc.3` 远端 tag（`f6349ed`，本地 `[patch]` 关闭），重新编译 `libmink_mobile.so`。
- 跟进 mink `v1.0.0-rc.3` 应用线更新（`mink-server` / `mink-web` / `mink-peer` / `mink-relay` 推进至 `1.0.0-rc.3`，`mink-core` 保持 `1.0.0-rc.2`）：
  - Web 通知中心与跨设备聚合通知：通知铃铛 / 未读角标、全部已读 / 清空、通知偏好与点击一键跳转对应设备与对话；接入服务端 `NotificationHub` 与 `/api/notifications` SSE，ArkWeb 内对本机事件静默以免与原生通知栏重复。
  - 多组中继与独立中继管理页（`?view=relays`）：最多 16 组保存 / 4 组并发，自动择优与指定优先模式、RTT 采集、单节点 / 全量测速、远端设备增量推送同步与两阶段防自锁确认；移动端 ArkWeb 接入硬件返回栈。
  - 文件面板增强：远端设备开放全类型文件及目录行直接下载，附件下载上限放宽至 20 MiB；本机回环桌面端支持在文件管理器中定位，手机端沙箱场景仍走系统打开 / 分享。
- README 增加可点击的华为应用市场（AppGallery）商店徽章与下载链接：<https://appgallery.huawei.com/app/detail?id=com.fiercex.mink>。

## 1.0.1 (2026-12-28)

Mink `1.0.0-RC2` 对应应用版本 `1.0.1`。

- 应用版本号升至 `1.0.1`（versionCode 1012），设置页展示版本 `Mink 1.0.0-RC2`。
- 商店版（`store` product）接入华为帐号登录门禁：Account Kit 登录与头像昵称授权，确认后写入 `<filesDir>/home/huawei-auth.json`；`default` 开源 / 侧载版免登录。
- 新增 product 级 `MINK_HUAWEI_LOGIN` 与 `MINK_DISPLAY_VERSION` 构建字段；`module.json5` 不提交 `client_id`。

## 1.0.0 (2026-12-17)

- 应用版本升至 1.0.0（versionCode 1010），运行时依赖 mink `v1.0.0-rc.2` 远端 tag（本地 `[patch]` 已关闭）。

## 0.15.0 (2026-12-16)

### 设备互控

- 跟进 mink `0.15.0` 个人设备互控：零 IP 多网卡自动发现（过滤容器网卡、无内网接口也可直接启用并随 Wi-Fi 自动上线）、自建跨网中继（`mink-relay`）、跨子网 RFC1918 私网直连，以及回到内网后中继自动回切 `LAN 直连`。
- 扫码与便捷配对：接入 `window.minkNative.scanQrCode` + `takeScanResult`（同步启动 Scan Kit、页面轮询结果；免权限读取电脑端纯本地二维码，避开 ArkWeb `asyncMethodList` 不等待 Promise 的限制）；`init()` 通过 `deviceInfo.marketName` / `productModel` 注入 `MINK_DEVICE_NAME` 在配对时自动交换设备名；邀请端支持「同时允许它控制本机」一步授权，卡片改为内联改名。
- 紧凑设备切换器与断连承接：菜单标注候选设备「局域网可达」与 `LAN 直连` / `中继已连接` 路径，远端失联时提供流内「重试连接 / 切回本机」双按钮；后台自动暂停互控轮询，切回前台立即刷新。
- 依赖 mink `v0.15.0` 远端 tag（本地 `[patch]` 已关闭）。

### 应用与工作台

- 应用 0.15.0：备案号展示、桌面快捷方式、原生桥接（`setThemeMode` 三态、`shareText`、`setKeepScreenOn`）与保活 / 冷启动修正；后台会话完成 / 失败 / 中断 / 待确认时发本地通知与条幅，点击通知直达对应会话。
- 修复重建 Registry 前未关闭旧会话的问题；保存到当前工作区不再重启服务。
- 手机端新增原生文件管理器、工作区对话管理（删除对话保留工作区文件）与设置页入口；会话列表改为事件驱动刷新。
- Web 设置新增用户级 / 当前工作区配置作用域，支持字段级 `PATCH /api/config`；读图能力由 `provider.image_input` / `vision_models` 决定。
- 外链统一经 `openExternalUrl` 走原生桥；轨迹「导出 HTML」按下载能力门控，原生下载落到应用沙箱并以提示 + 系统打开 / 分享收尾；修复详情面板外链失效。

### 运行时与工具

- 升级 mink 至 `v0.14.0`：跟进 `/api/providers`、`/api/sessions/{id}/provider` 与端点级 `PATCH /api/config`；`[web]` 只剩否决权，`WebSearch` / `WebFetch` 改由端点 `[provider.web] client = true` 与 `[web.retrieval]` 凭据开启；项目级 `.minkrc` 不得声明命名端点；`examples/minkrc.example` 已同步。
- 手机端启用模型触发的上下文投影：`MINK_ENABLED_TOOLS` 加入 `SelectProjection`，并固定 `MINK_CONTEXT_STRATEGY=fork_curator`。
- 补上 idle reaper（按 `idle_close_secs` 回收空闲与已关闭 runtime）、`start_server` 压缩层及 Host / Origin 守卫。
- `typst` 命令支持 PNG / PDF / SVG / HTML（实验性）、`--input`、`query`、并行导出、耗时与依赖清单等；修复 `typst-cmd` 构建门禁。
- 手机端 CPython 运行与绘图：随包字体解决中文方框，`python3` 改用独立 `libpycli.so`，`Python` / `RunCode` 改为独立子进程执行；MCP 元工具按配置注入。

### 构建与依赖

- `mink` / `mink-server` 依赖声明升至 `v0.15.0` 远端 tag（本地 `[patch]` 默认关闭）。
- 交叉构建补 `-lpython3.12` 等修复以稳定 matplotlib / pymupdf 等原生扩展；原生构建资产收敛到 `native-build/`。
- 设备端资源解压按 `versionCode` + 归档大小判定并先清空目录，避免新旧 `.py` / `.so` 混用。

## 0.1.2 (2026-12-01)

MCP 支持。

- 接入 `mink-server` 的 `mcp-http`：支持 Streamable HTTP MCP，不引入 stdio/process-wrap
- 冷启动后台初始化 `$MINK_HOME/.mink/mcp.json`，不阻塞首屏
- 配置热重载时同步 `reload_mcp()`
- 工具白名单加入 5 个 MCP 元工具（McpSearchTools / McpCallTool / McpListResources / McpReadResource / McpGetPrompt）
- 放开 `SubAgent`：子代理与主代理共用同一运行时，工具面沿用本机白名单
- 深色模式对比度：设置页与文件页改用系统语义色（`ohos_id_color_*`），随浅色/深色主题自动切换

## 0.1.1 (2026-12-01)

配置与交互修复。

### 配置

- 不再随包提供 `.minkrc`：应用设置导入配置文件，写入用户层，不落工作区
- 导入前用运行时同一 TOML 解析器校验；通过后热重载，新会话立即生效
- Web 设置仅在桌面端提供模型配置；移动端入口改为「应用设置」

### 交互

- 系统返回键交给 Web：依次关闭弹层、左侧抽屉、右侧详情栏，最后退出
- 设置页拆分「工作区根目录」与「应用设置」入口
- 导入配置的文件选择器限定单选
- 移除首启示例目录与调试日志

## 0.1.0 (2026-11-30)

首个版本：把 mink 运行时搬进 HarmonyOS 应用进程。

### 能力

- 进程内 agent：`mink-core` 会话层 + `mink-server` HTTP/SSE，界面复用 `apps/web` 工作台
- `Bash`：IEC 执行核（`fork` + `dlopen`），带超时、`SIGKILL` 收尾与残留清理
- `Python`：随包 CPython 3.12（含 numpy / pandas / scipy），相对路径绑定工作区
- `RunCode`：复用 mink 的 bootstrap 协议，工具桥接与输出限额一致
- 工作区：多工作区隔离；目录浏览、系统打开与分享；上传排他发布（同名 409）
- 设置：工作区根目录、下载目录权限回查、版本号来自 `mink.version()`
- 生命周期：仅有会话运行时申请 `DATA_TRANSFER` 长时任务
- 图片：附件上传与 `Read` 读图，模型清单由 `.minkrc` 的 `[provider] vision_models` 决定

### 已知限制

- 下载目录是受限权限，debug 签名下系统不弹授权框，需要正式证书与 ACL
- 深度保活未实现；ArkWeb 与解释器常驻约占 217 MB
- 依赖 mink 的 `v0.11.0` tag
