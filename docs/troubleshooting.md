# 排障

> 更新日期：2026-11-29

按"看到的症状"找原因。构建期与真机问题分开列。

## 构建期

| 症状 | 原因 | 处理 |
|---|---|---|
| `aws-lc-sys … 'stdlib.h' file not found` | 直接 `cargo build --target` 或环境变量丢失，C 依赖用了宿主 clang | 用 `make so` / `make sync`，不要绕过 Makefile |
| `npm run build failed` / `npm: command not found` | `mink-server/build.rs` 需要在 `mink/apps/web` 跑前端构建 | 安装 Node 20+；`cd mink/apps/web && npm ci`；或临时 `MINK_SERVER_ALLOW_EMPTY_WEB=1`（只有空 UI，别用于验收） |
| `error: failed to run custom build command for 'mink-core'`，路径指向 `~/.cargo/git/checkouts/...` | `[patch]` 没生效，走的是 Git 依赖 | 确认 `[patch."https://github.com/fierceX/mink.git"]` 的表名与依赖 URL 完全一致；确认 `../../mink` 存在 |
| `libmink_mobile.so` 有 39 MB | 新 crate 没继承 release profile | `rust/Cargo.toml` 必须保留 `[profile.release]`（`opt-level="s"` / `lto` / `strip`） |
| 链接报 `undefined symbol: napi_module_register` | 少了 `-Wl,-Bsymbolic-functions` | 用 Makefile 注入的 `RUSTFLAGS` |
| `git lfs: command not found` / 克隆后 `.so` 是文本 | 没装 LFS 或没拉取 | `brew install git-lfs && git lfs install && git lfs pull` |

## 真机与运行时

| 症状 | 原因 | 处理 |
|---|---|---|
| `devecocli` 报 `Check in the settings whether the current device is in developer mode` | 设备锁屏或未就绪（这条提示有误导性） | `hdc shell power-shell wakeup`，必要时 `input keyevent 82` 解锁后重试 |
| 应用启动后没有监听端口 | `init` 失败（配置解析、目录权限），或 Ability 只是 preload 进程 | 看 `hilog -x | grep JSAPP`；确认 `<filesDir>/home/.minkrc` 合法；`aa start -b com.fiercex.mink -a EntryAbility` |
| 上传普通文件返回 500 | 旧版本用 `persist_noclobber`（底层 `linkat`），鸿蒙沙箱拒绝 | 升级到含排他发布降级的提交；同名仍应返回 409 |
| 上传同名文件报 500 而不是 409 | 同上，`AlreadyExists` 未映射 | 同上 |
| 图片附件上传 400 / `no image support` | `.minkrc` 写了 `provider.image_input = "off"`，或当前模型不在 `vision_models` 白名单 | 在设置页打开「支持读图」（写 `image_input = "on"`），或把模型名加进 `vision_models`；改动对新会话生效 |
| `Python` 工具报 `Permission denied` 写文件 | 脚本用了相对路径但 `open` 未命中工作区，或用了 `pathlib`（跟随宿主 cwd=`/`） | 用相对 `open`（已绑定工作区）或绝对路径；`pathlib` / C 扩展按进程 cwd，必须传绝对路径 |
| `RunCode` 报 `command did not finish within the timeout` | 脚本超时，看门狗中断 | 缩短任务或提高 PTC 超时；脚本内的死循环会抛 `TimeoutError` |
| `Bash` 返回 `IEC exec failed: command did not finish…` | 命令超过 `timeout_secs`；子进程已被 `SIGKILL` | 拆小任务或显式传更大的 `timeout_secs` |
| 后台一会儿进程就没了 | 没有会话在跑时不会申请长时任务 | 长任务执行期间切后台；深度保活策略尚未实现 |
| 通知栏一直显示"正在运行" | 回到前台未释放（旧版本） | 升级到按 `hasRunningSessions` 申请/释放的版本 |
| 系统返回键直接退回桌面 | 原生页缺少 `onBackPress`，或只查 `accessBackward()` 未调用 `backward()` | 升级到含返回键处理的版本 |
| 文件页面列目录为空 | 目录选择器返回的是 `file://docs/...` URI，不能按路径拼接 | 升级到用 `FileUri.path` 还原路径的版本 |
| 内存占用高（约 217 MB） | ArkWeb（Chromium）+ 双解释器常驻 | 已知限制；低端机可考虑混合方案（外壳原生 + 对话区 WebView） |
| `typst: command not found` | `libtypst.so` 没打进包，或 launcher 没写（`IecRuntime.ets` 里按 `hasSo` 注册） | `make typst`；确认 `app/entry/libs/arm64-v8a/libtypst.so` 存在，重启应用 |
| `typst: cannot dlopen …` / 命令瞬间非零退出 | `.so` 与设备 ABI 不符，或打包时被剔了符号 | 确认产物里 `iec_typst_main` 存在（`llvm-nm -D`），重新 `make typst` |
| `typst` 编译出的 PDF 中文是方块 | 随包字体没解出来，或 `.typ` 指定了没装的字体 | 跑 `typst fonts` 看扫到什么；确认 `<filesDir>/python-runtime/fonts/.ready` 存在，否则删掉 `fonts/` 重启重解 |
| `typst` 报 `PDF/A-2b error: …` | 文档缺 PDF/A 必需信息（如日期/元数据） | 在 `.typ` 里补 `#set document(title: .., date: ..)`；命令行已默认注入时间戳 |
| `typst` 一次编译几百页超时 | 命令有超时上限，`SIGKILL` 后返回 `did not finish within the timeout` | 分章编译，必要时用 `pypdf` 合并 |
| `Bash` 里 `python3` 报 `cannot reach the interpreter runner (py-runner.sock)` | 该 launcher 期望一个独立 runner 服务，本应用里没有；解释器只存在进程内 | 用 `Python` 工具或 `RunCode`；不要依赖 shell 里的 `python3` |

## 调试入口

```bash
# 应用日志（JSAPP 是我们的 tag）
hdc shell "hilog -x | grep -iE 'mink-app|MinkAbility|JSAPP' | tail -50"

# 取 loopback 端口（应用内唯一的 127.0.0.1 监听）
hdc shell "cat /proc/$(hdc shell 'pidof com.fiercex.mink' | tr -d '\r')/net/tcp"
hdc fport tcp:28500 tcp:<port>
curl -s http://127.0.0.1:28500/api/version
```

同一个 REST API 也是 Web 工作台用的那套；排查时可以直接 `curl` 建会话、开会话、提交一轮，绕开 UI。

## 已知未完成

- 深度保活策略（当前只有 `DATA_TRANSFER` 长时任务）。
- `vision_models` 白名单改为可配置；读图能力改由 `provider.image_input` 控制（设置页开关）。
- 原生设置页与文件页的排版打磨。
