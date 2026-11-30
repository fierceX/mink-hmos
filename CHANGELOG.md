# Changelog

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
