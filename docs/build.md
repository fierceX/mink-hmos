# 构建与部署

> 更新日期：2026-12-28

从零到真机跑通一轮对话所需的全部步骤。

## 前置

| 组件 | 版本 / 说明 |
|---|---|
| macOS | 当前只在 macOS 上验证过（交叉编译用 OHOS NDK 的 clang） |
| DevEco 命令行工具 | 提供 `devecocli`（build / run / install）与 OpenHarmony SDK |
| OpenHarmony NDK | 默认路径 `~/Downloads/command-line-tools/sdk/default/openharmony/native`，可用 `make NDK=...` 覆盖 |
| Rust | 1.99+，需要 `aarch64-unknown-linux-ohos` target |
| Node / npm | `apps/web/package.json` 的 `engines` 要求 `node >= 22.22.2`；`mink-server` 的 `build.rs` 会跑 `npm run build` |
| git-lfs | 原生库与 Python 运行时走 LFS |

## 一次性准备

```bash
git lfs install && git lfs pull        # 345 个 LFS 文件，约 257 MB

# mink 源码与前端依赖（[patch] 指向同级目录，build.rs 在 mink/apps/web 里跑 npm）
cd ../mink/apps/web && npm ci && cd -


# 签名：build-profile.json5 不入库（含证书路径与口令），用模板生成本机的
cp app/build-profile.example.json5 app/build-profile.json5
$EDITOR app/build-profile.json5    # 填入 DevEco 自动签名生成的证书路径与口令
```

模板里定义了两个 product：`default`（开源 / 侧载，默认，不需要华为帐号登录）与 `store`（AppGallery 上架，启动强制 Account Kit 认证）。日常开发与 `make build` / `make deploy` 用 `default` 即可；只有发商店包才需 `store`（见[商店版华为帐号登录](#商店版华为帐号登录account-kit)）。

应用不再随包播种 `.minkrc`：首次启动后在「应用设置 → 导入配置文件」选择文件，写入用户层 `<filesDir>/home/.minkrc`；导入不会在工作区生成 `.minkrc`。导入成功后热重载配置：新会话立即生效，不重启应用或 HTTP 服务。

`[provider] image_input`（`on`/`off`）显式决定能不能读图；不写时看 `[provider] vision_models` 是否含当前模型（别名展开后的真实 id）。未声明 `vision_models` 时默认只放 `deepseek-flash`，换模型要读图就在设置页打开「支持读图」，或把模型加进这个列表。

## 构建

```bash
make help          # 目标一览
make so            # 只编 Rust：libmink_mobile.so
make typst         # 只编 libtypst.so（IEC 的 typst 命令）
make pycli         # 只编 libpycli.so（IEC 的 python3 命令）
make sync          # 三个 .so 都编并复制到 app/entry/libs/arm64-v8a
make build         # sync + 打包 hap（default product，开源/侧载版）
make deploy DEVICE=192.168.3.174:34285
```

`make so` 等价于：

```bash
cd rust && cargo build --target aarch64-unknown-linux-ohos --release
```

Makefile 会注入交叉编译需要的环境：

| 变量 | 作用 |
|---|---|
| `CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER` | OHOS clang |
| `CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_RUSTFLAGS` | `-lace_napi.z`（NAPI）、`-L app/entry/libs/arm64-v8a -lpython3.12`、`-Wl,-Bsymbolic-functions`（napi 模块注册需要） |
| `CC_/CFLAGS_aarch64-unknown-linux-ohos` | C 依赖（如 aws-lc-sys）的交叉编译 |

**不要绕过 Makefile 直接 `cargo build --target ...`**：缺上述变量时，`aws-lc-sys` 之类会拿宿主 clang 编，报 `'stdlib.h' file not found`。

## 产物

| 路径 | 说明 |
|---|---|
| `rust/target/aarch64-unknown-linux-ohos/release/libmink_mobile.so` | 桥接层，约 19 MB（`opt-level="s"` + `lto` + `strip`） |
| `rust/target/aarch64-unknown-linux-ohos/release/libtypstcmd.so` → `libtypst.so` | `typst` 命令，约 30 MB（含 typst 编译器与 PDF/PNG 导出）；只 NEEDED `libc.so` |
| `app/entry/libs/arm64-v8a/libpycli.so` | `python3` 命令的 C 垫片（`native/pycmd.c`），约 13 KB；NEEDED 只有 `libpython3.12.so` + `libc.so` |
| `app/entry/libs/arm64-v8a/` | 随包原生库：解释器、IEC 命令 `.so`、Python 扩展（LFS） |
| `app/entry/src/main/resources/rawfile/*.zip` | Python 运行时、字体（LFS） |

Web 前端（`apps/web`）在编译期由 `mink-server/build.rs` 跑 `npm run build` 并嵌入 `.so`，不在上面的目录里。只有 `MINK_SERVER_ALLOW_EMPTY_WEB=1` 时才允许空 UI。

## 资产来源

`app/entry/libs/arm64-v8a/` 与 `rawfile/*.zip` 是**已编好的二进制资产**（Git LFS 管理）。
`make build` 只做 `sync`（三个 Rust `.so`）+ 打包，**不会重编它们**。
要重编走 [native-build/scripts](../native-build/scripts)（配方与踩坑记录见
[native-build](../native-build/README.md)），脚本会把产物直接写回这些目录。

- IEC 执行核（`libiec_server.so`、`libncploader.so`、mksh/toybox/git/curl… 命令 `.so`）来自 bettersh 参考项目的预编译输出。
- CPython（`libpython3.12.so` + 41 个标准库扩展 + numpy/pandas/scipy 等 C 扩展）与运行时 zip 由对应的 OHOS 交叉编译产物整理而来。
- `fonts.zip`（13 个字体 + 许可证）分成两组：
  - 中文/等宽：思源黑体 `Source Han Sans SC` + `DejaVu Sans Mono`（含粗体/斜体）
  - typst 排版与数学：`Libertinus Serif`（默认正文）、`NewComputerModern`（公式内文本）、
    `NewComputerModern Math`（**数学公式必需**，缺了 `$...$` 会退化成 fallback 字形）

  后三个直接取自 cargo 缓存里的 `typst-assets-0.15.1/files/fonts/`——那是 typst 官方
  内嵌的同一套字体，版本与 `rust/typst-cmd/Cargo.toml` 的 `typst = "=0.15.1"` 对齐。
  启动时解到 `<filesDir>/python-runtime/fonts/`，IEC 的 `typst` 命令与 Python 的
  matplotlib/Pillow 共用同一份。matplotlib 自己不会扫这个目录，由 `sitecustomize.py`
  的 `_FontSetupFinder` 在 `import matplotlib` 后登记（详见 native-build 的踩坑记录）。
  **是否重解压不看版本号**：`Index.unpackStamp()` 是 `versionCode` + 三个归档字节数，
  归档一变就失效；解压前还会先 `removeTree`，避开 `decompressFile` 的合并语义。
- `libtypst.so` **不是** 这里整理的资产：它由 `rust/typst-cmd` 编译产出（`make typst`），
  升级 typst 只需改 `rust/typst-cmd/Cargo.toml` 的版本。
- `libpycli.so` 也不是：源码是仓库里的 `native/pycmd.c`（`make pycli`）。
  参考项目自带的 `libpycmd.so` 是个连 `py-runner.sock` 的 socket 桩，本应用没那个
  runner，所以 `python3` 改走自己编的 `libpycli.so`。

它们已通过 Git LFS 纳入版本控制，克隆即可用。构建链已脚本化（`native-build/scripts`），
但**重建成本很高**（MuPDF 体量、CPython 与三方扩展的交叉编译），所以资产仍然入库。

## 签名与权限

- `app/build-profile.json5` 含证书路径与口令，**已被 .gitignore 排除**；仓库里只有 `app/build-profile.example.json5` 模板。首次构建前按上面的步骤复制并填写（DevEco 的“自动签名”会直接写入该文件）。
- 当前配置用 **debug 证书**（`build-profile.json5` 的 `signingConfigs`），可直接装真机。证书本身（`.cer` / `.p7b` / `.p12`）也在 `.gitignore` 里，只存在于本机 `~/.ohos/config`。
- 上架版本不申请 `READ_WRITE_DOWNLOAD_DIRECTORY`（受限权限，system_basic）：工作区固定在本应用沙箱，设置页只展示位置与版本，不再提供下载目录选项。
- `ohos.permission.KEEP_BACKGROUND_RUNNING` 与长时任务类型 `dataTransfer` 在 `module.json5` 声明；缺少 `backgroundModes` 时系统返回 `9800005`。

## 依赖 mink 的方式

```toml
[dependencies]
mink        = { package = "mink-core", git = "https://github.com/fierceX/mink.git", tag = "v1.0.0-rc.3", default-features = false, features = ["runtime", "config-file"] }
mink-server = { git = "https://github.com/fierceX/mink.git", tag = "v1.0.0-rc.3", default-features = false, features = ["web-api", "mcp-http", "peer-lan", "peer-relay"] }

# 本地联调时取消注释；默认关闭，出包走远端 tag
#[patch."https://github.com/fierceX/mink.git"]
#mink-core   = { path = "../../mink/crates/mink-core" }
#mink-server = { path = "../../mink/crates/mink-server" }
#mink-mcp    = { path = "../../mink/crates/mink-mcp" }
```

- **CI / 他人构建**：靠 `tag = "v1.0.0-rc.3"` 从 GitHub 取源码；需要钉死提交时再换回 `rev`。
  首次换 tag 后要给 checkout 软链一份 `apps/web/node_modules`，否则
  `mink-server/build.rs` 的 `npm run build` 会以 `vite: command not found` 失败。
- **本地开发**：取消 `[patch]` 注释，指回同级目录的 `mink`，改 mink 立即生效。

升级 mink 后要同步三处：`Cargo.toml` 的 `tag`、重新生成的 `Cargo.lock`、
以及远端 checkout 的 `node_modules` 软链。

`tag` 名要核对远端实际有的引用（`git ls-remote --tags https://github.com/fierceX/mink.git`）：
发版脚本按 `v{version}` 打 tag，历史上也出现过只推 `mink-core-v{version}` 的情况。
`v1.0.0-rc.3` 已确认存在（指向 `f6349ed`），已包含 `peer-lan` / `peer-relay` feature（设备互控、多组中继与跨网中继），以及 rc.3 的跨设备通知聚合与 Web 通知中心。

## CI

仓库目前**没有远端，也没有 CI**。`tag` / `rev` 指向的引用必须先在 mink 仓库推送，否则从 Git 拉取会失败。

## 验证清单

```bash
make test                      # rust: fmt + clippy
cd rust && cargo clippy --all-targets -- -D warnings
cd ../mink/apps/web && npx tsc --noEmit && npx vitest run   # 前端在 mink 仓库
```

真机验收：`Bash`、`Python`、`RunCode`（含 `await tools.X()`）、`WebSearch`/`WebFetch`、图片附件与读图、上传文件、多工作区、切后台后的长时任务。

## 商店版华为帐号登录（Account Kit）

合规审核要求应用提供身份认证。商店版用华为帐号登录（Account Kit）做启动门禁；开源/侧载版不需要，也不依赖 AGC 配置。

| product | 用途 | `MINK_HUAWEI_LOGIN` | 登录 |
|---|---|---|---|
| `default` | 开源 / 侧载（`make build` / `make deploy` 默认） | `false` | 无门禁，直接进工作台 |
| `store` | AppGallery（`make app`） | `true` | 首次启动强制 `pages/HuaweiLogin`（`LoginWithHuaweiIDButton`，`LoginType.ID`），随后申请 `profile` scope 拉起头像昵称授权页，确认后本地落 `<filesDir>/home/huawei-auth.json`（openID / unionID / avatarUri / nickName / loginAt），一次登录长期有效、不做服务端校验，设置页展示头像昵称并可退出登录 |

实现要点：

- 开关来自 product 级 `buildOption.arkOptions.buildProfileFields.MINK_HUAWEI_LOGIN`，经 `BuildProfile` 生成常量读取；开源版代码里虽有登录页，但 `EntryAbility` 不会路由到它，不调用 Account Kit，也不需要 `client_id`。设置页页脚展示版本优先取 `buildProfileFields.MINK_DISPLAY_VERSION`（当前 `1.0.0-RC3`），避免把字母/连字符写进上架包 `versionName`。
- 门禁在 `EntryAbility` 入口（含分享 `onNewWant`）；登录前不创建 `Index`，mink 运行时与本地 HTTP 服务不启动；通知 / 快捷方式载荷留在 `AppStorage`，登录后照常消费。
- 不新增系统权限（Account Kit 无需额外 `requestPermissions`，现有 `INTERNET` 足够）。

**前置条件（AGC）**：

1. 在 AppGallery Connect 创建应用（包名 `com.fiercex.mink`），开通 Account Kit；
2. 在 AGC 登记正式签名证书指纹（如要用调试证书测 store product，也登记调试证书指纹）；
3. 若「应用 Client ID」与「APP ID」不同：获取 Client ID，写入 `~/.ohos/mink-release/client_id`（或构建时 `HUAWEI_CLIENT_ID=... make app`）；两者相同时无需 Client ID，也不需要写该文件。

`client_id` 不进仓库：`module.json5` 没有 product 级变体，若提供则由 `scripts/release-app.sh` 在构建 `store` 前临时注入 module 级 `metadata`，并在 trap 中恢复；未提供时自动跳过注入。常见登录错误：`1001500001` 证书指纹校验失败（AGC 未登记当前签名指纹 / 非正式签名包）、`1001502001` 设备未登录华为帐号、`1001502003` Client ID 未配置或错误、`1001502005` 网络错误。

编译验证（不需要 AGC，本机调试证书即可）：

```bash
cd app && DEVECO_SDK_HOME="$HOME/Downloads/command-line-tools/sdk" \
  "$HOME/Downloads/command-line-tools/hvigor/bin/hvigorw" assembleHap \
  --mode module -p module=entry@default -p product=store -p buildMode=debug --no-daemon
```

生成物 `app/entry/build/store/generated/profile/default/BuildProfile.ets` 应含 `MINK_HUAWEI_LOGIN = true`；`default` product 则生成在 `app/entry/build/default/generated/profile/default/`，值为 `false`。

## 正式签名与上架

前置材料放在默认目录 `~/.ohos/mink-release/`（可用 `SIGN_DIR` 覆盖）：

| 文件 | 来源 |
|---|---|
| `mink-release.p12` | 本地 `keytool` 生成，离线备份 |
| `mink-release.cer` | AGC 用 CSR 签发的发布证书 |
| `minkRelease.p7b` | AGC 的发布 Profile（`type: release`，`app-distribution-type: app_gallery`） |
| `password.txt` | 密钥库口令，权限 600 |

```bash
make release
```

流程：临时移除 `build-profile.json5` 的 `signingConfig` → `devecocli build --build-mode release`
产出 unsigned HAP → `hap-sign-tool sign-app` 本地签名 → `verify-app` 验签。
App Pack（`make app`）会对包内 HAP 逐个正式签名并验签，再重打包 `.app` 签外层并验签；
上架包 `versionName` 只使用数字和点（如 `1.0.2`），不能带 `-rc.1` 等字母/连字符；设置页的展示版本用 `buildProfileFields.MINK_DISPLAY_VERSION`（如 `1.0.0-RC3`），不必改动上架包 `versionName`。

产物：

```
app/entry/build/default/outputs/default/entry-default-signed.hap
```

**为什么绕开 build-profile 签名**：hvigor 只接受 DevEco 加密后的口令，明文会报
`00308018`；脚本在构建后自动恢复原 `build-profile.json5`，日常 `make build`
仍用调试证书。

**发布包不包含配置**：`rawfile/minkrc` 已移除，脚本仍会在检测到该文件时中止，防止误放回。

**权限**：首版不声明 `READ_WRITE_DOWNLOAD_DIRECTORY`（受限权限，发布 Profile 的
ACL 为空时会导致签名/安装失败）。工作区限定在沙箱，文件通过系统分享导出；
后续如需下载目录，先在 AGC 申请 ACL，再把权限加回 `module.json5`。

## 商店包（.app）与图标

AGC 上传需要 **`.app`（App Pack）**；`.hap` 只能装机调试，文件选择器会把它过滤掉。

```bash
make app
# 默认 product=store；若 Client ID 与 APP ID 不同，client_id 从 $SIGN_DIR/client_id 或 HUAWEI_CLIENT_ID 读取
# → dist/mink-hmos-1.0.2-signed.app
```

`make app` 现在默认构建 `store` product（带华为帐号登录）；脚本完成解包 unsigned `.app`、逐 HAP 正式签名并验签、重打包、外层 `.app` 签名与最终验签，产物在 `app/build/outputs/store/`。开源/侧载仍用 `make build`（`default` product）。

图标资源：

| 用途 | 路径 | 当前 |
|---|---|---|
| 应用图标（桌面） | `app/AppScope/resources/base/media/{foreground,background}.png` + `layered_image.json` | 1024×1024 |
| Ability 图标 / 启动页 | `app/entry/src/main/resources/base/media/{foreground,background,startIcon}.png` | 1024×1024 |

`layered_image.json` 把前景与背景组合成自适应图标；替换时保持文件名与 JSON 不变即可。
entry 下的图标与 AppScope 保持一致，`startIcon` 使用正式 1024×1024 图标。
AGC 后台上传的商店图标是单独一份，与包内资源无关。
