# Changelog

## 未发布

适配 mink 新版 server / web（上下文投影、轨迹视图、文件工作台）。

- 手机端启用模型触发的上下文投影：`MINK_ENABLED_TOOLS` 加入 `SelectProjection`，
  并用 `MINK_CONTEXT_STRATEGY=fork_curator` 钉住策略。环境变量在 `mink-server`
  的 `apply_env_overrides` 里晚于 user + project 合并，所以**工作区级 `.minkrc`
  的 `[context] strategy` 在手机端被覆盖**——这是必要的：白名单显式选了
  `SelectProjection` 而策略不是 `fork_curator` 时，`mink-core` 的 surface 解析
  会 `bail!`，会话创建直接失败（`tools/surface.rs`）。curator 是进程内
  `SubAgentExecutor`，只用 `Read`/`Grep` 读 `session://current*`，不需要 execve。
- 补上 idle reaper：30s 一次，按 `idle_close_secs`（1800s）关空闲会话，并清扫
  被 turn 超时强制 `Closed` 的 runtime（否则它们永远留在 `active` 表里，占内存、
  `GET /api/sessions/{id}` 一直报 open）。每 tick 重取当前 `Registry`——
  `restart_server` 会整体替换它，spawn 时捕获的 `Arc` 会变成孤儿。
- `start_server` 补 `CompressionLayer`（gzip/brotli），与 `mink-server` 一致；
  tower-http 的默认 predicate 已排除 SSE（实测 `text/event-stream` 无
  `content-encoding`，不会被压缩缓冲拖慢每一帧）。
- 外链与下载可用：
  `minkNative.openUrl(url)` 用 `Want` 拉起系统浏览器（只收 http/https）；
  `minkNative.canDownload()` 报告下载委托是否就绪，web 侧据此门控轨迹的
  「导出 HTML」；委托用 `WebDownloadDelegate` + `onBeforeDownload` 落到
  `<filesDir>/downloads`，文件名取 `Content-Disposition`（去掉路径分量）。
  **导出必须有可见结果**：文件在应用沙箱里，用户从系统文件管理器找不到它——
  只写文件不报信，从使用者角度就是“点了没反应”。所以完成时先 toast「已导出：…」，
  再经 `revealExport()` 交给系统打开（html 由浏览器渲染，浏览器自带保存）；
  没人承接时退回分享面板；失败也 toast 并带错误码。
- web 侧（mink 仓库 `apps/web`）接入同一个桥：外链只走 `data/native.ts` 的
  `openExternalUrl`（先试宿主，拒绝才 `window.open`），并由 **`App.tsx` 的
  `MarkdownDelegateProvider` 统一供给** —— 之前只在 `Conversation` 里包了一层，
  详情面板（文件预览 / 计划 / 子代理输出）不在那棵子树下，那里的外链在鸿蒙上
  依旧是裸 `target="_blank"`，点了没反应。`WebBlock.tsx` 的 `SafeLink` 复用同一
  delegate；轨迹「导出 HTML」改成能力门控，**原生宿主下用 `download` 而不是
  `target="_blank"`**（裸的同 frame 导航在 404 时会把整个应用换成 JSON 错误页，
  实测确认；`download` 只变成一次失败的下载）。`canDownload()` 在
  `aboutToAppear` / `aboutToDisappear` 里复位，页面实例重建时不会假阳性。
- 修 `typst-cmd` 的构建门禁（上个提交遗留）：测试里的 `png_path` 随
  `page_path` 改名漏改导致 `E0425`，`content.repr().to_string()` 触发
  `to_string_in_format_args`，两处 fmt。顺带补上 svg 扩展名的断言。
- 依赖从 mink `v0.11.0` 升到 `v0.12.0`。mink 这一轮的发版收紧了投影单调性、
  把 `ContextProjectionSink` 改成经 `AgentOptions` 注入、给轨迹导出加了 CSP 与
  DFS 环路防护、让 `read_turns` 对无 `turns.jsonl` 的老会话从 `conversation.jsonl`
  回填历史——全落在这台设备上跑的代码里。桥接层无改动即可编译：
  `cargo check --all-targets` 与 `cargo check --locked` 均通过（后一条在升版本
  前是失败的：`Cargo.toml` 写 `v0.11.0` 而 `[patch]` 已指向 0.12.0 源码，lock
  与 manifest 对不上）。`refs/tags/v0.12.0` 远端还没建（只有 `mink-core-v0.12.0`），
  本地靠 `[patch]` 指向同级目录才能解析，接 CI 前要先推该 tag。

typst 命令补齐标准 CLI 能力。

- 新增输出格式：`-f svg`（逐页 XML，agent 可直接 `Read` 检查排版，不必先光栅化）
  与 `-f html`（typst 0.15 的 `Feature::Html`，仍标注实验性）
- 新增 `--input k=v`（暴露为 `sys.inputs`）：一份模板传不同数据，不必改写 `.typ`
- 新增 `query <file> '<label>'`：按标签取元素并打印
- 新增 `--jobs N`（逐页 PNG/SVG 并行导出）、`--timings`（阶段耗时）、
  `--deps/--make-deps/--deps-format`（本次编译读过的文件清单）、
  `--diagnostic-format short|full`、`fonts --variants`
- `--flatten` 明确不支持：typst 0.15 的 `PdfOptions` 没有该选项

依赖 mink `v0.13.0`，并修掉四处会静默出错的构建问题。

- `mink` / `mink-server` 升到 `v0.13.0`（`Cargo.lock` 指向 `b8d3e2d`）；`[patch]` 段
  默认注释，出包走远端 tag
- matplotlib 交叉文件补 `-lpython3.12`：少了这个 NEEDED，`import matplotlib` 会
  直接 SIGABRT（`ft2font` 的模块级 `__getattr__` 会抛 C++ 异常，而 CPython 的
  `_handle_fromlist` 会去探 `__path__`）。补上后 8 个扩展与真机验证过的产物
  `.text` 差 1 字节
- 绘图中文不再出方框：`sitecustomize.py` 的 `_FontSetupFinder` 把随包思源黑体
  登记进 matplotlib，并排在 `font.sans-serif` 首位
- pymupdf 补丁顺序修正：`0002` 改的 `extra.cpp` 会被 `mupdfwrap.py` 重新生成，
  补丁必须在它之后打
- `typst compile <INPUT> [OUTPUT]` 支持位置输出，与上游签名一致
- 设备端解压标记改为 `versionCode` + 归档字节数，且解压前先清空目录：
  `decompressFile` 是合并语义，旧文件不删会让设备跑旧 `.py` 配新 `.so`
- 原生编译资产收敛到 `native-build/`（脚本、补丁、踩坑），主目录文档只留指针

## 未发布（更早）

手机侧文件与对话管理。

- 新增原生文件管理器（`WorkspaceFiles.ets`）：每行 `…` 菜单，支持打开（系统预览）/ 分享 / 删除。
  删除只在应用沙箱内、且不是受保护路径时出现；目录仅允许空目录（实测该平台 `rmdirSync`
  会递归删除，故先 `listFileSync` 判定）；符号链接不进入、只删链接
- 新增原生「工作区对话」页（`Workspaces.ets`）：按 `cwd` 分组列出会话，一键删除该工作区
  的全部对话（走 `DELETE /api/sessions/{id}`，服务端优雅关闭运行中的会话），**工作区文件保留**
- 应用设置页加「浏览工作区文件」「管理对话」两个入口
- 会话列表改为事件驱动刷新：`useSessionCatalog` 监听 `mink:sessions-changed`（原生派发）与
  `visibilitychange`，删除对话后不再整页重载 WebView

设置页跨端。

- Web 设置（`ProviderSettings`）新增「配置作用域」：用户级 / 当前工作区。用户级写完
  由服务端热重载，相当于原来的「导入配置文件」，但桌面与手机同一份组件
- `/api/config` 支持 `?scope=user`（mink-server）：路径由 `$MINK_HOME` 解析，
  写入后调 `Registry::reload_user_layer()`；缺省仍是工作区，老调用方不受影响
- `Registry` 新增 `with_user_layer_overlay` / `set_user_layer_overlay`：宿主注入的
  默认值（如手机端的 vision 模型）在 reload 后自动重放，且文件声明优先
- 手机端的 `start_server` 补上 Host/Origin 守卫（之前没装，同机应用可直接调 loopback 端口）
- 设置页可视化表单：模型（文本框）/ 接口地址 / API Key / 支持读图 / 思考等级，字段级
  `PATCH /api/config` 只改这几项，注释和其它段落原样保留；`generation` 与
  `http_timeout_secs` 不放进表单
- 读图能力不再由宿主注入（删掉 `with_image_input`）：`provider.image_input` 优先，
  没写时看 `vision_models`；默认白名单只保留 `deepseek-flash`

PDF 输出。

- 新增 IEC 命令 `typst`（`rust/typst-cmd` → `libtypst.so`）：`.typ` → PDF/PNG，
  中文子集内嵌，支持 PDF/A 与页范围；入口 `iec_typst_main`，不依赖 `execve`
- 随包字体 `fonts.zip`（思源黑体 + DejaVu Sans Mono）解到 `python-runtime/fonts/`：
  typst 与 matplotlib/Pillow 共用；顺带修好此前 matplotlib 中文变方块的问题
- 首次启动播种 `<filesDir>/.mink/AGENTS.md`：把「无 execve / 无 LaTeX / 有 typst」
  写进全局指令，模型不用猜设备能力
- 修：MCP 元工具只在真的存在 `mcp.json` 时才进 `MINK_ENABLED_TOOLS`。之前无条件
  写入，全新安装（无 MCP 配置）时每个新会话都报 `unknown tool 'McpSearchTools'`
- 字体目录改由宿主注入 `MINK_FONTS_DIR`：应用 `filesDir` 实际是
  `<…>/haps/entry/files`，写死的 `/data/storage/el2/base/files` 找不到字体
- 修：shell 里的 `python3` 改用自编的 `libpycli.so`（`native/pycmd.c`）。
  参考项目的 `libpycmd.so` 只是连 `py-runner.sock` 的 socket 桩，本应用没那个
  runner，`Bash` 里调 `python3` 必然 127；现在它是真正的命令行解释器
- `Python` / `RunCode` 不再共用宿主进程内的解释器，改成同一个 `python3` 子进程
  （与桌面端同构）：`Python` 是 `python3 -B -W ignore -c <script>`，`RunCode` 是
  `python3 -c <bootstrap>` + stdio 控制通道。状态天然隔离、崩溃不伤 app、超时直接
  `SIGKILL`，PTC 里的 `tools.Python` 也不再自锁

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
