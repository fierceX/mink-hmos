# 手机端体验优化待办（HarmonyOS）

围绕 HarmonyOS 真机日常使用体验整理的小型优化清单。整体原则：**守住零受限 ACL 权限面**、**不破坏桌面/手机同源 Web 工作台架构**，优先落地投入小、体感提升直接的改动。

## P0：后台保活、防熄屏与导航安全

- [ ] **对抗 `DATA_TRANSFER` 10 分钟无进度取消（后台保活续期）**
  - 在 `EntryAbility.ets` 注册 `backgroundTaskManager.on('continuousTaskCancel')`：区分用户主动取消（`USER_CANCEL` / `USER_CANCEL_REMOVE_NOTIFICATION`，本轮不再重申以符合上架规范）与系统规则取消（`mink.hasRunningSessions()` 仍为真时按退避重申）。
  - 监听熄屏/亮屏事件：熄屏瞬间若后台有会话在跑，主动执行一次“先停再起”重置系统 600s 计时；亮屏时若任务已掉线则立即补申请。
- [ ] **运行期防熄屏（窗口常亮）**
  - 前台存在运行中会话时，按需调用 `window.setWindowKeepScreenOn(true)`，会话结束自动释放（建议在 `AppSettings.ets` 提供可选项，默认开启或跟随开关）。
- [ ] **外链主帧导航守卫（`onLoadIntercept`）**
  - 在 `Index.ets` 的 `Web` 组件上增加 `onLoadIntercept`：仅放行回环地址（`127.0.0.1` / `localhost` / `[::1]`），拦截主帧 `http(s)` 外链并转交给 `minkNative.openUrl`，防止普通链接把整个 WebView 顶掉成外部网页。

## P1：日常输入手感与视觉对齐

- [ ] **状态栏与主题/图标统一**
  - 启动页底色与系统深浅色首帧对齐，消除深色模式下冷启白闪。
  - 状态栏图标配色、应用 `colorMode` 随 Web 主题即时联动，并统一应用图标与原生页视觉语义。
- [ ] **底部手势区避让与呼吸位**
  - 同时读取 `AvoidAreaType.TYPE_SYSTEM` 与 `TYPE_NAVIGATION_INDICATOR` 底部高度取较大值，额外预留约 `8 vp` 呼吸位，避免底部输入栏贴死小白条。
  - 过滤全屏态下 `avoidAreaChange` 偶发的 `top = 0` 瞬态抖动。
- [ ] **软键盘 / 物理键盘回车语义自动切换**
  - 使用 `@kit.InputKit`（`inputDevice.getDeviceList()` + `getKeyboardType() === ALPHABETIC_KEYBOARD`，免权限）实时探测外接键盘，经 `window.minkNative` 暴露给 `apps/web`。
  - 纯触屏软键盘回车换行、按钮发送；检测到外接蓝牙/物理键盘时自动恢复回车发送。
- [ ] **Web 输入框长按粘贴兜底**
  - 在 `Index.ets` 的 `Web` 组件配置 `editMenuOptions`，当系统长按菜单缺少 `TextMenuItemId.PASTE` 时自动补全，修补部分机型仅显示“自动填充”的问题。
- [ ] **轻触震动反馈（`VIBRATE`）**
  - 引入普通权限 `ohos.permission.VIBRATE`（`system_grant`，无授权弹窗），在复制代码块、发送消息、任务完成回前台等节点触发 `vibrator.HapticFeedback.EFFECT_SOFT`（无马达/系统关闭时静默降级）。

## P2：手机端输入与内容流转

- [ ] **拍照与文档扫描直连附件**
  - 通过系统 `cameraPicker`（拍照）与 Vision Kit `DocumentScanner`（文档扫描 / 表格提取）免相机权限拉起系统采集，产物直接落进当前工作区并挂为消息附件，配合现有 `Read` 读图与 Python/Typst 处理。
- [ ] **单条回复一键系统分享（`Share Kit`）**
  - 在 `window.minkNative` 新增 `shareText(text)`，在 `apps/web` 消息操作栏增加分享入口，点击直接拉起系统分享面板发送纯文本到微信/备忘录，省去“复制 → 切 App → 粘贴”。
- [ ] **本地任务完成通知（`Notification Kit`）**
  - 后台会话完成、报错或需要确认时发出本地通知，点击通知携带 `sessionId` 直接拉起前台并切换到对应会话。

## P3：系统级入口与进阶消费

- [ ] **桌面长按图标快捷方式（`shortcuts_config.json`）**
  - 零权限静态配置「新建会话」快捷方式，通过 `Want` 参数直达新对话，省去冷启后再点击新建的一跳。
- [ ] **系统离线朗读（`Speech Kit TextReader`）**
  - 复用已有的 `KEEP_BACKGROUND_RUNNING` 权限接入离线 `TextReader`（降级 `textToSpeech`），为长回复提供免额外权限的后台听读与播控体验。
- [ ] **桌面服务卡片（`Form Kit`）**
  - 作为实况窗的零审批替代：仅在主应用运行时推送更新，展示当前会话标题、运行状态（执行中/空闲）及当日用量，点击直达对应会话。

## 明确不做 / 暂缓项

- **不自建语音听写**：直接交给系统输入法（小艺/微信输入法等）的语音输入，识别率更佳且无需申请 `MICROPHONE` 权限。
- **不引入受限 ACL 权限**：保持普通签名即可安装与调试；不碰 `CUSTOM_SANDBOX`、`ALLOW_EXTERNAL_NATIVE_CODE` 等受限条目。
- **暂不接实况窗（Live View Kit）与悬浮闪控球**：实况窗正式权益要求上架与月活门槛且审核周期长，闪控球易遮挡其他应用画面；现阶段以「本地通知 + 桌面卡片」承接进度触达，待正式上架达标后再评估实况窗。
