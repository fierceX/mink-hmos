# 排障

> 更新日期：2026-12-06

按"看到的症状"找原因。构建期与真机问题分开列。

## 构建期

| 症状 | 原因 | 处理 |
|---|---|---|
| `aws-lc-sys … 'stdlib.h' file not found` | 直接 `cargo build --target` 或环境变量丢失，C 依赖用了宿主 clang | 用 `make so` / `make sync`，不要绕过 Makefile |
| `npm run build failed` / `npm: command not found` | `mink-server/build.rs` 需要在 `mink/apps/web` 跑前端构建 | 安装 Node 22.22.2+（`apps/web/package.json` 的 `engines`）；`cd mink/apps/web && npm ci`；或临时 `MINK_SERVER_ALLOW_EMPTY_WEB=1`（只有空 UI，别用于验收） |
| `error: failed to run custom build command for 'mink-core'`，路径指向 `~/.cargo/git/checkouts/...` | `[patch]` 没生效，走的是 Git 依赖 | 确认 `[patch."https://github.com/fierceX/mink.git"]` 的表名与依赖 URL 完全一致；确认 `../../mink` 存在 |
| `libmink_mobile.so` 有 39 MB | 新 crate 没继承 release profile | `rust/Cargo.toml` 必须保留 `[profile.release]`（`opt-level="s"` / `lto` / `strip`） |
| 链接报 `undefined symbol: napi_module_register` | 少了 `-Wl,-Bsymbolic-functions` | 用 Makefile 注入的 `RUSTFLAGS` |
| `git lfs: command not found` / 克隆后 `.so` 是文本 | 没装 LFS 或没拉取 | `brew install git-lfs && git lfs install && git lfs pull` |

## 真机与运行时

| 症状 | 原因 | 处理 |
|---|---|---|
| `devecocli` 报 `Check in the settings whether the current device is in developer mode` | 设备锁屏或未就绪（这条提示有误导性） | `hdc shell power-shell wakeup`，然后手动解锁后重试（设备上没有 `input` 命令，滑屏用 `uinput -T -g <x1> <y1> <x2> <y2> <press> <total>`） |
| `aa start` 报 `10106102 The device screen is locked during the application launch` | 锁屏时系统拒绝拉起应用；developer mode 下不会自动解锁 | 同上：先 `power-shell wakeup` 再手动解锁。密码锁无法脚本化，自动化测量前先确认亮屏且已解锁 |
| 应用启动后没有监听端口 | `init` 失败（配置解析、目录权限），或 Ability 只是 preload 进程 | 看 `hilog -x \| grep JSAPP`；确认 `<filesDir>/home/.minkrc` 合法；`aa start -b com.fiercex.mink -a EntryAbility` |
| 上传普通文件返回 500 | 旧版本用 `persist_noclobber`（底层 `linkat`），鸿蒙沙箱拒绝 | 升级到含排他发布降级的提交；同名仍应返回 409 |
| 上传同名文件报 500 而不是 409 | 同上，`AlreadyExists` 未映射 | 同上 |
| 图片附件上传 400 / `no image support` | `.minkrc` 写了 `provider.image_input = "off"`，或当前模型不在 `vision_models` 白名单 | 在设置页打开「支持读图」（写 `image_input = "on"`），或把模型名加进 `vision_models`；改动对新会话生效 |
| `Python` 工具报 `Permission denied` 写文件 | 脚本用了相对路径但 `open` 未命中工作区，或用了 `pathlib`（跟随宿主 cwd=`/`） | 用相对 `open`（已绑定工作区）或绝对路径；`pathlib` / C 扩展按进程 cwd，必须传绝对路径 |
| `RunCode` 报 `command did not finish within the timeout` | 脚本超时，看门狗中断 | 缩短任务或提高 PTC 超时；脚本内的死循环会抛 `TimeoutError` |
| `Bash` 返回 `IEC exec failed: command did not finish…` | 命令超过 `timeout_secs`；子进程已被 `SIGKILL` | 拆小任务或显式传更大的 `timeout_secs` |
| `Bash` / `Python` **全部**报 `IEC exec failed: Exec format error (os error 8)`，自报耗时只有 2–33 ms，且 `Read`/`Grep` 正常 | IEC 进程启动时能力探针拿到 `fork=0`，退路 NCP 又被平台以 `16010004` 拒掉，于是每次 exec 都终止在 `spawn failed: no launch route (fork=0, ncp=1)`；服务端把这个拒绝编码成 errno 8，Rust 侧翻译成 `ENOEXEC` | **重启应用**即可（重新探针）。本状态每次启动都会用 `console.error` 打一行 `[mink-iec] caps packed=…`；取证用 `grep -m1 'capabilities (probe)' <filesDir>/logs/iec-*.log`，`fork=0` 就是它。详见 [复盘](./iec-enoexec-postmortem.md) |
| `curl` / `git` / `python` 报 `(60) unable to get local issuer certificate (20)`，`http_code=000` | 三套 OpenSSL 客户端原本都没有可用信任库：curl/git 的编译期默认路径指向构建机（`/home/a1519/iec-build/…`），python 的 `ssl.get_default_verify_paths()` 返回 `None None`，而 IEC 子进程的 `/etc` 又映射进假根 | 已由 `rust/src/iec.rs` 的 `base_env()` 注入：`SSL_CERT_DIR` + `GIT_SSL_CAPATH` → 系统信任库 `/system/etc/security/certificates`，`SSL_CERT_FILE` + `CURL_CA_BUNDLE` + `GIT_SSL_CAINFO` → 随包 bundle `/usr/share/git-core/cacert.pem`。复发时按 [TLS 报告](./tls-trust-report.md) §8 的六条验收命令逐条查 |
| 后台一会儿进程就没了 | 没有会话在跑时不会申请长时任务 | 长任务执行期间切后台；深度保活策略尚未实现 |
| 通知栏一直显示"正在运行" | 回到前台未释放（旧版本） | 升级到按 `hasRunningSessions` 申请/释放的版本 |
| 系统返回键直接退回桌面 | 原生页缺少 `onBackPress`，或只查 `accessBackward()` 未调用 `backward()` | 升级到含返回键处理的版本 |
| 文件页面列目录为空 | 目录选择器返回的是 `file://docs/...` URI，不能按路径拼接 | 升级到用 `FileUri.path` 还原路径的版本 |
| 内存占用高（194–217 MB，随 Web 内容变） | ArkWeb（Chromium）+ 双解释器常驻 | 已知限制；低端机可考虑混合方案（外壳原生 + 对话区 WebView） |
| `typst: command not found` | `libtypst.so` 没打进包，或 launcher 没写（`IecRuntime.ets` 里按 `hasSo` 注册） | `make typst`；确认 `app/entry/libs/arm64-v8a/libtypst.so` 存在，重启应用 |
| `typst: cannot dlopen …` / 命令瞬间非零退出 | `.so` 与设备 ABI 不符，或打包时被剔了符号 | 确认产物里 `iec_typst_main` 存在（`llvm-nm -D`），重新 `make typst` |
| `typst` 编译出的 PDF 中文是方块 | 随包字体没解出来，或 `.typ` 指定了没装的字体 | 跑 `typst fonts` 看扫到什么；确认 `<filesDir>/python-runtime/fonts/.ready` 存在，否则删掉 `fonts/` 重启重解 |
| `typst` 报 `PDF/A-2b error: …` | 文档缺 PDF/A 必需信息（如日期/元数据） | 在 `.typ` 里补 `#set document(title: .., date: ..)`；命令行已默认注入时间戳 |
| `typst` 一次编译几百页超时 | 命令有超时上限，`SIGKILL` 后返回 `did not finish within the timeout` | 分章编译，必要时用 `pypdf` 合并 |
| `typst compile a.typ b.pdf` 报 `unexpected extra argument` | `rust/typst-cmd` 是自实现 CLI，旧版只收一个位置参数；上游签名是 `typst compile [OPTIONS] <INPUT> [OUTPUT]` | 升级到支持第二个位置参数当输出的版本（`-o` 仍然有效，两者同时给会报错） |
| 图表里中文变方块，而 typst 中文正常 | matplotlib 的 `font_manager` 只扫系统字体目录，不认 `MINK_FONTS_DIR` | 升级到含 `_FontSetupFinder` 的 `sitecustomize.py`；自检：`rcParams['font.sans-serif'][0]` 应为 `Source Han Sans SC`，详见 [native-build](../native-build/README.md) |
| `Bash` 里 `python3` 报 `cannot reach the interpreter runner (py-runner.sock)` | 装的是旧包：`libpycmd.so` 是连 `py-runner.sock` 的 socket 桩，本应用没有那个 runner | 升级到用 `libpycli.so` 的版本（`native/pycmd.c`）：shell 里的 `python3` 是真正的命令行解释器，不再依赖 `Python` 工具 |
| release 包里看不到任何 `mink-app` / JSAPP 日志 | release 构建会吞掉 ArkTS 的 info 级日志（`console.info`、`hilog.info`），只剩原生层 chromium 的日志 | 排查用 debug 构建；release 下要打点只能用 `console.error`（见 [性能](./performance.md)） |
| 轨迹「导出 HTML」点了没反应 | 下载委托没注册（`canDownload()` 为 false），web 侧因此不渲染按钮 | 看 `[mink-app] download delegate failed`；委托在 `onPageEnd` 注册，要求 controller 已绑定 |
| 会话里的外链点了没反应 | 走的是 `window.open`；ArkWeb 没开 `onWindowNew`，会被静默吞掉 | 确认 `window.minkNative.openUrl` 在（只放行 http/https）；web 侧统一走 `openExternalUrl`，详情面板靠 `App.tsx` 顶层的 `MarkdownDelegateProvider` 覆盖 |
| 打开旧会话报 `session … not found` | 空闲超过 1800s 被 reaper 关闭，`Closed` 的 runtime 会被清扫出 registry | 重新建会话。这是预期行为，不是数据丢失：工作区文件与 `conversation.jsonl` 都还在 |

## 调试入口

```bash
# 应用日志（JSAPP 是我们的 tag）
hdc shell "hilog -x | grep -iE 'mink-app|MinkAbility|JSAPP' | tail -50"

# 端口：首选固定 18765。端口一变 origin 就变，ArkWeb 的 HTTP 缓存与 localStorage 会一起作废；
# 被占用时才退回内核分配。应用内唯一的 127.0.0.1 监听，18765 = 0x494D，状态 0A 是 LISTEN：
PID=$(hdc shell 'pidof com.fiercex.mink' | tr -d '\r')
hdc shell "grep -i '0100007F' /proc/$PID/net/tcp | grep ' 0A '"

# 转发到主机
hdc fport tcp:18765 tcp:18765
curl -s http://127.0.0.1:18765/api/version
```

注意 Rust 的 `eprintln!` 不进 hilog（`[mink-mobile] http server on …` 看不到），
所以端口只能这样扫，不能指望日志。

同一个 REST API 也是 Web 工作台用的那套；排查时可以直接 `curl` 建会话、开会话、提交一轮，绕开 UI。

## 已知未完成

- 深度保活策略（当前只有 `DATA_TRANSFER` 长时任务）。
- 原生设置页与文件页的排版打磨。
- 设备冷启动与熄屏待机的功耗还没有测量手段，详见 [性能](./performance.md)。
