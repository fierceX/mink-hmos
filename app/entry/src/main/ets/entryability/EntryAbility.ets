/*
 * Mink 的 Ability 入口。
 *
 * 这里只做两件与运行时相关的事：
 *  1. 加载 Web UI（业务都在 `libmink_mobile.so` 里）。
 *  2. 进入后台时申请**长时任务**——agent 一轮可能跑几分钟（LLM 流式、
 *     长命令、Python 计算），不申请的话熄屏/切后台会被系统回收。
 */
import { AbilityConstant, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { wantAgent, WantAgent } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { webview } from '@kit.ArkWeb';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import router from '@ohos.router';
import mink from 'libmink_mobile.so';
import { readIncoming, stageIncoming } from '../utils/incoming';
import { SessionNotifier } from '../utils/sessionNotify';
import { loadAppSettings } from '../pages/AppSettings';
import { isHuaweiLoggedIn } from '../utils/huaweiAuth';

const DOMAIN = 0x0000;
const TAG = 'MinkAbility';
const BUNDLE = 'com.fiercex.mink';
/** 桌面快捷方式允许的动作白名单（`shortcuts_config.json` → `want.parameters.minkAction`）。 */
const LAUNCH_ACTIONS: string[] = ['new-session'];

/** 通知点击携带的会话定位参数（经 AppStorage 交给 Index 拼 URL）。 */
interface OpenSessionPayload {
  session: string;
  project: string;
}

export default class EntryAbility extends UIAbility {
  /** 保活诊断文件名（`<filesDir>/diag-keepalive`）。 */
  private static readonly DIAG_FILE = 'diag-keepalive';
  /** 诊断文件超过这个字节数就截断重来，避免无限追加。 */
  private static readonly DIAG_MAX_BYTES = 256 * 1024;

  /** 长时任务是否已申请成功（重复申请会报 9800006）。 */
  private keepAlive = false;
  /** 一次申请正在途中（`startBackgroundRunning` 的回调还没回来）。 */
  private keepAlivePending = false;
  /**
   * 停止代次：每次停都 +1。申请在途时若代次已变，说明这轮后台周期已经结束
   * （回前台 / 销毁），晚到的成功结果必须立刻回收 —— 否则会在前台留一条长时
   * 任务与"正在运行"通知，既费电也容易被系统判为滥用。
   */
  private keepAliveGeneration = 0;
  /**
   * 用户本轮后台周期主动停过（划掉通知 / 手动取消）。
   *
   * 官方《Background Tasks Kit 接入规范》禁止"用户主动停止后立即再次申请"，
   * 所以置位后本轮不再申请，回前台才清（下一个后台周期重新按需申请）。
   */
  private userStopped = false;
  /** 取消 / 挂起 / 激活监听是否已注册（`onCreate` 只装一次）。 */
  private taskListenersReady = false;
  /** 后台会话状态轮询器：完成/失败/待确认时发本地通知与条幅。 */
  private notifier: SessionNotifier = new SessionNotifier();

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    // 分享进来的文件带一次性读权限，必须在这里立刻落盘（用户选目录时早没了）。
    this.stageShared(want, true);
    this.noteLaunchAction(want);
    this.noteOpenSession(want);
    // 非分享入口才会创建 WebView：提前把 ArkWeb 内核的动态库加载起来
    // （官方建议在创建 Web 组件之前调用，全局只需一次），省 100~200ms 白屏。
    if (readIncoming().length === 0) {
      try {
        webview.WebviewController.initializeWebEngine();
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'initializeWebEngine failed: %{public}s', JSON.stringify(e));
      }
    }
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Failed to set colorMode. Cause: %{public}s', JSON.stringify(err));
    }
    // 长时任务的取消 / 挂起 / 激活监听：只观测 + 修正状态，不做续期（见方法注释）。
    this.installTaskListeners();
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onCreate');
  }

  onDestroy(): void {
    this.notifier.stop('destroy');
    this.stopKeepAlive();
    this.removeTaskListeners();
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onDestroy');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onWindowStageCreate');
    // 商店版（MINK_HUAWEI_LOGIN=true）未认证时先停登录页；开源版
    // isHuaweiLoggedIn() 恒为 true，直接进工作台。登录前不创建 Index，
    // 因此 mink 运行时与本地 HTTP 服务都不会启动。
    // 由分享拉起时，登录完成后仍会按 readIncoming() 进入保存页。
    const entry = !isHuaweiLoggedIn(this.context.filesDir)
      ? 'pages/HuaweiLogin'
      : (readIncoming().length > 0 ? 'pages/WorkspaceFiles' : 'pages/Index');
    windowStage.loadContent(entry, (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'Failed to load the content. Cause: %{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(DOMAIN, TAG, 'Succeeded in loading the content.');
    });
  }

  onWindowStageDestroy(): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onWindowStageDestroy');
  }

  /**
   * 热启动收到新的分享：落盘后把保存页压到栈顶。
   *
   * 不整页重载 —— 保存完 `router.back()` 回到原来的 Web 页面。
   */
  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onNewWant');
    this.noteLaunchAction(want);
    this.noteOpenSession(want);
    if (!this.stageShared(want, false)) {
      return;
    }
    // 商店版未登录时先压登录页；登录成功后凭 readIncoming() 进保存页。
    if (isHuaweiLoggedIn(this.context.filesDir)) {
      router.pushUrl({ url: 'pages/WorkspaceFiles', params: { mode: 'save' } })
        .catch((error: BusinessError) => {
          hilog.warn(DOMAIN, TAG, 'push save page failed: %{public}s', JSON.stringify(error));
        });
    } else {
      router.pushUrl({ url: 'pages/HuaweiLogin' })
        .catch((error: BusinessError) => {
          hilog.warn(DOMAIN, TAG, 'push login page failed: %{public}s', JSON.stringify(error));
        });
    }
  }

  /** 把 Want 里的文件拷进缓存；返回是否收到了文件。 */
  private stageShared(want: Want, coldStart: boolean): boolean {
    try {
      return stageIncoming(this.context, want, coldStart);
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'stage shared failed: %{public}s', JSON.stringify(error));
      return false;
    }
  }

  /**
   * 记下桌面快捷方式带来的动作，交给 `Index` 派发给 web。
   *
   * 只认白名单里的值：动作会被拼进一段 `runJavaScript`，而 Ability 是 exported 的
   * （分享入口），任意 Want 都能带参数进来 —— 不做白名单就是一次 JS 注入。
   */
  private noteLaunchAction(want: Want): void {
    const action = want.parameters?.['minkAction'];
    if (typeof action === 'string' && LAUNCH_ACTIONS.includes(action)) {
      AppStorage.setOrCreate('minkLaunchAction', action);
      hilog.info(DOMAIN, TAG, 'launch action: %{public}s', action);
    }
  }

  /**
   * 记下通知点击带来的会话定位参数，交给 Index 拼进 URL 直达该会话。
   *
   * 只接受白名单动作与短字符串 id：Ability 是 exported 的，任意 Want 都能
   * 带参数进来；非法值直接丢弃。
   */
  private noteOpenSession(want: Want): void {
    const action = want.parameters?.['minkAction'];
    const session = want.parameters?.['minkSessionId'];
    const project = want.parameters?.['minkProjectKey'];
    if (action !== 'open-session' || typeof session !== 'string' || typeof project !== 'string') {
      return;
    }
    if (session === '' || project === '' || session.length > 256 || project.length > 256) {
      return;
    }
    const payload: OpenSessionPayload = { session: session, project: project };
    AppStorage.setOrCreate('minkOpenSession', JSON.stringify(payload));
    hilog.info(DOMAIN, TAG, 'open session from notification: %{public}s', session);
  }

  onForeground(): void {
    // 回到前台后系统不再需要"保活"横幅，尽早释放，省电也更符合用户预期。
    // `userStopped` 也在这里清：规范只禁"立即再申请"，下一个后台周期可以重新按需申请。
    this.notifier.stop('foreground');
    this.userStopped = false;
    this.stopKeepAlive();
    this.writeKeepAliveDiag('foreground');
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onForeground');
  }

  onBackground(): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onBackground');
    // 只有真有会话在跑时才申请长时任务：空转的后台保活会被系统判为滥用，
    // 也会让通知栏一直挂着“正在运行”。
    let runningIds: string[] = [];
    try {
      runningIds = mink.runningSessionIds();
    } catch (error) {
      // 读不到会话状态：本轮**不保活**（宁可少保活，也不挂一条可能空转的通知），
      // 同时把可能残留的任务停掉，避免泄漏。
      this.writeKeepAliveDiag(`background runningSessionIds failed: ${(error as BusinessError).message} ⇒ 不申请并停止`);
      this.notifier.stop('background-error');
      this.stopKeepAlive();
      return;
    }
    const running = runningIds.length > 0;
    this.writeKeepAliveDiag(`background running=${running} count=${runningIds.length} userStopped=${this.userStopped}`);
    if (running) {
      this.startKeepAlive();
      const settings = loadAppSettings(this.context.filesDir);
      this.notifier.start(this.context, settings.notify_on_finish, settings.notify_banner, runningIds);
    } else {
      this.notifier.stop('idle');
      this.stopKeepAlive();
    }
  }

  /**
   * 申请 DATA_TRANSFER 长时任务。
   *
   * 选择 DATA_TRANSFER 而不是 AUDIO_PLAYBACK：agent 在后台做的是网络与
   * 本地计算，没有音频/定位语义，用错类型上架时会被判定为滥用。
   *
   * 【刻意不做的事】这里**不**做"熄屏先停再起"、**不**做被系统取消后的退避续期：
   * 手机端 DATA_TRANSFER 到底会不会被"600s 无进度"规则取消，本机还没有证据。
   * 先只观测（见 `installTaskListeners`），确认后再决定要不要那些手段。
   */
  private startKeepAlive(): void {
    if (this.keepAlive || this.keepAlivePending) {
      return;
    }
    if (this.userStopped) {
      // 官方接入规范禁止"用户主动停止后立即再次申请"：本轮后台周期不再申请。
      this.writeKeepAliveDiag('start skipped (user stopped this cycle)');
      return;
    }
    const generation = this.keepAliveGeneration;
    this.keepAlivePending = true;
    try {
      const info: wantAgent.WantAgentInfo = {
        wants: [{ bundleName: BUNDLE, abilityName: 'EntryAbility' }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG],
      };
      wantAgent.getWantAgent(info).then((agent: WantAgent) => {
        backgroundTaskManager
          .startBackgroundRunning(this.context, backgroundTaskManager.BackgroundMode.DATA_TRANSFER, agent)
          .then(() => {
            this.keepAlivePending = false;
            if (generation !== this.keepAliveGeneration) {
              // 申请在途期间已经回前台 / 销毁：这轮后台周期结束了，晚到的成功结果
              // 必须立刻回收，否则会在前台留一条长时任务与"正在运行"通知。
              this.writeKeepAliveDiag('start late ⇒ recycled');
              backgroundTaskManager.stopBackgroundRunning(this.context)
                .catch((error: BusinessError) => {
                  this.writeKeepAliveDiag(`late recycle failed ${error.code}: ${error.message}`);
                  hilog.error(DOMAIN, TAG, 'late recycle failed: %{public}s', JSON.stringify(error));
                });
              return;
            }
            this.keepAlive = true;
            this.writeKeepAliveDiag('start ok');
            hilog.info(DOMAIN, TAG, 'background running started');
          })
          .catch((error: BusinessError) => {
            this.keepAlivePending = false;
            this.writeKeepAliveDiag(`start failed ${error.code}: ${error.message}`);
            hilog.error(DOMAIN, TAG, 'startBackgroundRunning failed: %{public}s', JSON.stringify(error));
          });
      }).catch((error: BusinessError) => {
        this.keepAlivePending = false;
        this.writeKeepAliveDiag(`getWantAgent failed ${error.code}: ${error.message}`);
        hilog.error(DOMAIN, TAG, 'getWantAgent failed: %{public}s', JSON.stringify(error));
      });
    } catch (error) {
      this.keepAlivePending = false;
      this.writeKeepAliveDiag(`start threw ${(error as BusinessError).message}`);
      hilog.warn(DOMAIN, TAG, 'keep alive threw: %{public}s', JSON.stringify(error));
    }
  }

  /**
   * 停止长时任务。
   *
   * 代次 +1 让在途的申请结果作废（晚到的成功由 `startKeepAlive` 自己回收）。
   * 停止失败也把 `keepAlive` 置假：否则状态与系统不一致，之后再也不申请（静默降级）。
   */
  private stopKeepAlive(): void {
    this.keepAliveGeneration++;
    if (!this.keepAlive) {
      return;
    }
    backgroundTaskManager.stopBackgroundRunning(this.context)
      .then(() => {
        this.keepAlive = false;
        this.writeKeepAliveDiag('stop ok');
        hilog.info(DOMAIN, TAG, 'background running stopped');
      })
      .catch((error: BusinessError) => {
        this.keepAlive = false;
        this.writeKeepAliveDiag(`stop failed ${error.code}: ${error.message}`);
        hilog.error(DOMAIN, TAG, 'stopBackgroundRunning failed: %{public}s', JSON.stringify(error));
      });
  }

  /**
   * 追加一行保活诊断到 `<filesDir>/diag-keepalive`。
   *
   * 为什么落盘：release 构建吞掉 info 级日志（`hilog.info` / `console.info` 都不进
   * hilog），而取消原因、申请失败码这类证据在真机上只出现一次。取用：
   * `hdc file recv <filesDir>/diag-keepalive`。
   */
  private writeKeepAliveDiag(detail: string): void {
    try {
      const path = `${this.context.filesDir}/${EntryAbility.DIAG_FILE}`;
      let mode = fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.APPEND;
      if (fileIo.accessSync(path) && fileIo.statSync(path).size > EntryAbility.DIAG_MAX_BYTES) {
        mode = fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC;
      }
      const file = fileIo.openSync(path, mode);
      try {
        fileIo.writeSync(file.fd, `${new Date().toISOString()} ${detail}\n`);
      } finally {
        fileIo.closeSync(file);
      }
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'keepalive diag failed: %{public}s', (error as BusinessError).message);
    }
  }

  /**
   * 注册长时任务的取消 / 挂起 / 激活监听（**只观测，不做续期**）。
   *
   * - `continuousTaskCancel`（API 15+）：任务已被平台取消，必须把 `keepAlive` 置假，
   *   否则之后所有判断都基于假事实；用户主动停的两种 reason 置 `userStopped`。
   *   `detailedReason`（API 26+）才区分得出"600s 无进度"这类具体原因，只看 `reason`
   *   只能拿到 `SYSTEM_CANCEL`。
   * - `continuousTaskSuspend` / `continuousTaskActive`（API 20+）：系统首次发现"没在做
   *   对应业务"时先**挂起**（后台被冻结、回前台自动激活），持续不达标才取消。
   *
   * 三个监听各自 try/catch：设备没有对应 API 时降级为"不感知"，不影响保活本身。
   */
  private installTaskListeners(): void {
    if (this.taskListenersReady) {
      return;
    }
    this.taskListenersReady = true;
    let cancel = 'n/a';
    let suspend = 'n/a';
    let active = 'n/a';
    try {
      backgroundTaskManager.on('continuousTaskCancel', (info: backgroundTaskManager.ContinuousTaskCancelInfo) => {
        this.keepAlive = false;
        this.keepAlivePending = false;
        this.notifier.stop('task-cancel');
        const userInitiated = info.reason === backgroundTaskManager.ContinuousTaskCancelReason.USER_CANCEL
          || info.reason === backgroundTaskManager.ContinuousTaskCancelReason.USER_CANCEL_REMOVE_NOTIFICATION;
        if (userInitiated) {
          this.userStopped = true;
        }
        const detailed = info.detailedReason ?? -1;
        this.writeKeepAliveDiag(`cancel reason=${info.reason} detailed=${detailed} id=${info.id} userStopped=${this.userStopped}`);
        hilog.error(DOMAIN, TAG, 'continuous task canceled: reason=%{public}d detailed=%{public}d', info.reason, detailed);
      });
      cancel = 'ok';
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'cancel listener unavailable: %{public}s', (error as BusinessError).message);
    }
    try {
      backgroundTaskManager.on('continuousTaskSuspend', (info: backgroundTaskManager.ContinuousTaskSuspendInfo) => {
        this.writeKeepAliveDiag(`suspend state=${info.suspendState} reason=${info.suspendReason} id=${info.continuousTaskId}`);
        hilog.error(DOMAIN, TAG, 'continuous task suspend: reason=%{public}d state=%{public}s',
          info.suspendReason, `${info.suspendState}`);
      });
      suspend = 'ok';
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'suspend listener unavailable: %{public}s', (error as BusinessError).message);
    }
    try {
      backgroundTaskManager.on('continuousTaskActive', (info: backgroundTaskManager.ContinuousTaskActiveInfo) => {
        this.writeKeepAliveDiag(`active id=${info.id}`);
      });
      active = 'ok';
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'active listener unavailable: %{public}s', (error as BusinessError).message);
    }
    this.writeKeepAliveDiag(`listeners cancel=${cancel} suspend=${suspend} active=${active}`);
  }

  /** 注销上面三个监听（Ability 销毁时，避免监听泄漏）。 */
  private removeTaskListeners(): void {
    if (!this.taskListenersReady) {
      return;
    }
    this.taskListenersReady = false;
    try {
      backgroundTaskManager.off('continuousTaskCancel');
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'off cancel listener failed: %{public}s', (error as BusinessError).message);
    }
    try {
      backgroundTaskManager.off('continuousTaskSuspend');
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'off suspend listener failed: %{public}s', (error as BusinessError).message);
    }
    try {
      backgroundTaskManager.off('continuousTaskActive');
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'off active listener failed: %{public}s', (error as BusinessError).message);
    }
  }
}
