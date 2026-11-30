/*
 * Mink 的 Ability 入口。
 *
 * 这里只做两件与运行时相关的事：
 *  1. 加载 Web UI（业务都在 `libmink_mobile.so` 里）。
 *  2. 进入后台时申请**长时任务**——agent 一轮可能跑几分钟（LLM 流式、
 *     长命令、Python 计算），不申请的话熄屏/切后台会被系统回收。
 */
import { AbilityConstant, ConfigurationConstant, UIAbility, Want, appRecovery } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { wantAgent, WantAgent } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { BusinessError } from '@kit.BasicServicesKit';
import mink from 'libmink_mobile.so';

const DOMAIN = 0x0000;
const TAG = 'MinkAbility';
const BUNDLE = 'com.fiercex.mink';

export default class EntryAbility extends UIAbility {
  /** 长时任务是否已申请成功（重复申请会报 9800006）。 */
  private keepAlive = false;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    // 配置导入后需要重启进程才能重新读取 .minkrc；appRecovery 是 HarmonyOS
    // 提供的进程内重启入口，必须先启用。
    try {
      appRecovery.enableAppRecovery(
        appRecovery.RestartFlag.ALWAYS_RESTART,
        appRecovery.SaveOccasionFlag.SAVE_WHEN_ERROR,
        appRecovery.SaveModeFlag.SAVE_WITH_FILE,
      );
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'enableAppRecovery failed: %{public}s', JSON.stringify(error));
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
    windowStage.loadContent('pages/Index', (err) => {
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
