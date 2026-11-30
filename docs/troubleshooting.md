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
| 图片附件上传 400 / `no image support` | 模型不在 `vision_models` 清单，或 `image_input` 未注入 | 在 `.minkrc` 的 `[provider] vision_models` 里加上模型名（或设 `MINK_VISION_MODELS`），重启会话 |
| `Python` 工具报 `Permission denied` 写文件 | 脚本用了相对路径但 `open` 未命中工作区，或用了 `pathlib`（跟随宿主 cwd=`/`） | 用相对 `open`（已绑定工作区）或绝对路径；`pathlib` / C 扩展按进程 cwd，必须传绝对路径 |
| `RunCode` 报 `command did not finish within the timeout` | 脚本超时，看门狗中断 | 缩短任务或提高 PTC 超时；脚本内的死循环会抛 `TimeoutError` |
| `Bash` 返回 `IEC exec failed: command did not finish…` | 命令超过 `timeout_secs`；子进程已被 `SIGKILL` | 拆小任务或显式传更大的 `timeout_secs` |
| 后台一会儿进程就没了 | 没有会话在跑时不会申请长时任务 | 长任务执行期间切后台；深度保活策略尚未实现 |
| 通知栏一直显示"正在运行" | 回到前台未释放（旧版本） | 升级到按 `hasRunningSessions` 申请/释放的版本 |
| 设置页显示下载目录"未授权" | `READ_WRITE_DOWNLOAD_DIRECTORY` 是受限权限，debug 签名拿不到 | 使用沙箱工作区；正式证书 + ACL 后再启用 |
| 系统返回键直接退回桌面 | 原生页缺少 `onBackPress`，或只查 `accessBackward()` 未调用 `backward()` | 升级到含返回键处理的版本 |
| 文件页面列目录为空 | 目录选择器返回的是 `file://docs/...` URI，不能按路径拼接 | 升级到用 `FileUri.path` 还原路径的版本 |
| 内存占用高（约 217 MB） | ArkWeb（Chromium）+ 双解释器常驻 | 已知限制；低端机可考虑混合方案（外壳原生 + 对话区 WebView） |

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
- 下载目录工作区的正式签名与 ACL 申请。
- `vision_models` 白名单改为可配置。
- 原生设置页与文件页的排版打磨。
