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
import router from '@ohos.router';
import mink from 'libmink_mobile.so';
import { readIncoming, stageIncoming } from '../utils/incoming';

const DOMAIN = 0x0000;
const TAG = 'MinkAbility';
const BUNDLE = 'com.fiercex.mink';

export default class EntryAbility extends UIAbility {
  /** 长时任务是否已申请成功（重复申请会报 9800006）。 */
  private keepAlive = false;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    // 分享进来的文件带一次性读权限，必须在这里立刻落盘（用户选目录时早没了）。
    this.stageShared(want, true);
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
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onCreate');
  }

  onDestroy(): void {
    this.stopKeepAlive();
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onDestroy');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onWindowStageCreate');
    // 由分享拉起时直接进保存页：这条路径不加载 WebView，也不用等运行时初始化。
    const entry = readIncoming().length > 0 ? 'pages/WorkspaceFiles' : 'pages/Index';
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
    if (!this.stageShared(want, false)) {
      return;
    }
    router.pushUrl({ url: 'pages/WorkspaceFiles', params: { mode: 'save' } })
      .catch((error: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'push save page failed: %{public}s', JSON.stringify(error));
      });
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

  onForeground(): void {
    // 回到前台后系统不再需要"保活"横幅，尽早释放，省电也更符合用户预期。
    this.stopKeepAlive();
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onForeground');
  }

  onBackground(): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onBackground');
    // 只有真有会话在跑时才申请长时任务：空转的后台保活会被系统判为滥用，
    // 也会让通知栏一直挂着“正在运行”。
    if (mink.hasRunningSessions()) {
      this.startKeepAlive();
    } else {
      this.stopKeepAlive();
    }
  }

  /**
   * 申请 DATA_TRANSFER 长时任务。
   *
   * 选择 DATA_TRANSFER 而不是 AUDIO_PLAYBACK：agent 在后台做的是网络与
   * 本地计算，没有音频/定位语义，用错类型上架时会被判定为滥用。
   */
  private startKeepAlive(): void {
    if (this.keepAlive) {
      return;
    }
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
            this.keepAlive = true;
            hilog.info(DOMAIN, TAG, 'background running started');
          })
          .catch((error: BusinessError) => {
            hilog.warn(DOMAIN, TAG, 'startBackgroundRunning failed: %{public}s', JSON.stringify(error));
          });
      }).catch((error: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'getWantAgent failed: %{public}s', JSON.stringify(error));
      });
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'keep alive threw: %{public}s', JSON.stringify(error));
    }
  }

  private stopKeepAlive(): void {
    if (!this.keepAlive) {
      return;
    }
    backgroundTaskManager.stopBackgroundRunning(this.context)
      .then(() => {
        this.keepAlive = false;
        hilog.info(DOMAIN, TAG, 'background running stopped');
      })
      .catch((error: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'stopBackgroundRunning failed: %{public}s', JSON.stringify(error));
      });
  }
}
