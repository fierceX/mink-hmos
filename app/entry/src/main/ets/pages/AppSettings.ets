/**
 * 应用级设置（原生页面）。
 *
 * 与 Web 设置的分工：Web 管 agent 配置（模型 / 端点 / api_key / 工具），
 * 这里只展示这台设备的工作区位置与版本信息。
 *
 * 公共下载目录选项已移除：`READ_WRITE_DOWNLOAD_DIRECTORY` 是受限权限，
 * 上架版本不申请 ACL，工作区固定在本应用沙箱内。
 */
import { bundleManager, common } from '@kit.AbilityKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { BusinessError, pasteboard } from '@kit.BasicServicesKit';
import router from '@ohos.router';
import BuildProfile from 'BuildProfile';
import mink from 'libmink_mobile.so';
import {
  openSystemNotificationSettings,
  queryNotificationAvailability,
  requestNotificationPermission,
} from '../utils/sessionNotify';
import { clearHuaweiAuth, huaweiLoginRequired, loadHuaweiAuth } from '../utils/huaweiAuth';

/** 设置文件的形状（与 Rust 侧读取的字段保持一致）。 */
export interface AppSettings {
  /** 工作区根目录；`null` 表示使用沙箱内的 `workspace`。 */
  workspace_root: string | null;
  /** 有会话在跑时是否保持屏幕常亮；缺省（老文件）视为关闭。 */
  keep_screen_on: boolean;
  /** 切后台后，会话完成/失败/中断/待确认时是否发本地通知；缺省关闭。 */
  notify_on_finish: boolean;
  /** 通知是否请求顶部条幅（高优先级通道）；缺省开启，仅在总开关打开时生效。 */
  notify_banner: boolean;
}

/** 设置文件路径：与用户级 `.minkrc` 同目录，随 app 私有数据一起备份。 */
export function appSettingsPath(home: string): string {
  return `${home}/home/app-settings.json`;
}

/** 读设置；文件缺失或损坏时回落到默认值。 */
export function loadAppSettings(home: string): AppSettings {
  const path = appSettingsPath(home);
  const fallback: AppSettings = {
    workspace_root: null,
    keep_screen_on: false,
    notify_on_finish: false,
    notify_banner: true,
  };
  try {
    if (!fileIo.accessSync(path)) {
      return fallback;
    }
    const text = fileIo.readTextSync(path);
    const parsed = JSON.parse(text) as AppSettings;
    const root = parsed.workspace_root;
    return {
      workspace_root: typeof root === 'string' && root !== '' ? root : null,
      keep_screen_on: parsed.keep_screen_on === true,
      notify_on_finish: parsed.notify_on_finish === true,
      notify_banner: typeof parsed.notify_banner === 'boolean' ? parsed.notify_banner : true,
    };
  } catch (e) {
    console.info(`[mink-app] app settings unreadable: ${(e as BusinessError).message}`);
    return fallback;
  }
}

/**
 * 写设置；只给要改的字段，其余保留。
 *
 * 调用方通常只改一个字段（工作区 / 防熄屏开关），整对象覆盖会把别的字段抹掉。
 */
export function saveAppSettings(home: string, patch: Partial<AppSettings>): void {
  // 冷启动直接进保存页时 `mink.init()` 还没跑，`<filesDir>/home` 可能不存在。
  const dir = `${home}/home`;
  if (!fileIo.accessSync(dir)) {
    fileIo.mkdirSync(dir, true);
  }
  const current = loadAppSettings(home);
  // ArkTS 不允许对象展开（arkts-no-spread），逐字段合并。
  const merged: AppSettings = {
    workspace_root: patch.workspace_root !== undefined ? patch.workspace_root : current.workspace_root,
    keep_screen_on: patch.keep_screen_on !== undefined ? patch.keep_screen_on : current.keep_screen_on,
    notify_on_finish: patch.notify_on_finish !== undefined ? patch.notify_on_finish : current.notify_on_finish,
    notify_banner: patch.notify_banner !== undefined ? patch.notify_banner : current.notify_banner,
  };
  const path = appSettingsPath(home);
  const file = fileIo.openSync(
    path,
    fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC
  );
  fileIo.writeSync(file.fd, JSON.stringify(merged, null, 2));
  fileIo.closeSync(file);
}

@Entry
@Component
struct AppSettingsPage {
  @State sandboxRoot: string = '';
  /** 当前生效的工作区根（分享保存可能改过它）。 */
  @State currentRoot: string = '';
  @State notice: string = '';
  /** 展示用（api_key 掩码）；复制时用 rawConfig 的全文。 */
  @State configText: string = '';
  @State rawConfig: string = '';
  @State configExists: boolean = false;
  /** 有会话在跑时是否保持屏幕常亮（写进 `app-settings.json`）。 */
  @State keepScreenOn: boolean = false;
  /** 切后台后是否发任务完成/确认通知。 */
  @State notifyOnFinish: boolean = false;
  /** 通知是否请求顶部条幅。 */
  @State notifyBanner: boolean = true;
  /** 系统通知总开关（只读展示 + 引导）。 */
  @State systemNotifyEnabled: boolean = false;
  /** 系统横幅通知开关（只读展示 + 引导）。 */
  @State systemBannerEnabled: boolean = true;
  /** 商店版才显示华为帐号区块；开源版不展示。 */
  @State showHuaweiAccount: boolean = false;
  /** 本地保存的华为帐号 openID（展示时掩码）。 */
  @State huaweiOpenID: string = '';
  /** 华为帐号头像与昵称（授权获取，用于帐号区展示）。 */
  @State huaweiAvatarUri: string = '';
  @State huaweiNickName: string = '';

  aboutToAppear(): void {
    const home = getContext(this).filesDir;
    this.sandboxRoot = `${home}/workspace`;
    // 旧版本可能把工作区设到公共下载目录；该选项已移除，只迁移那一种。
    // 不能无条件置 null：分享保存刚把某个沙箱目录设成默认工作区，进一次
    // 设置页就会被静默清掉。
    const settings = loadAppSettings(home);
    const root = settings.workspace_root;
    this.keepScreenOn = settings.keep_screen_on;
    this.notifyOnFinish = settings.notify_on_finish;
    this.notifyBanner = settings.notify_banner;
    this.showHuaweiAccount = huaweiLoginRequired();
    if (this.showHuaweiAccount) {
      const auth = loadHuaweiAuth(home);
      this.huaweiOpenID = auth === null ? '' : auth.openID;
      this.huaweiAvatarUri = auth === null ? '' : auth.avatarUri;
      this.huaweiNickName = auth === null ? '' : auth.nickName;
    }
    void this.refreshNotifyAvailability();
    if (root !== null && root.startsWith('/storage/Users/currentUser/Download')) {
      try {
        saveAppSettings(home, { workspace_root: null });
        this.currentRoot = this.sandboxRoot;
      } catch (e) {
        console.info(`[mink-app] workspace migration failed: ${(e as BusinessError).message}`);
        this.currentRoot = root;
      }
    } else {
      this.currentRoot = root ?? this.sandboxRoot;
    }
    this.loadConfig();
  }

  onPageShow(): void {
    // 从系统通知设置半模态页返回后刷新状态（也覆盖去系统设置里改开关的情况）。
    void this.refreshNotifyAvailability();
  }

  private async refreshNotifyAvailability(): Promise<void> {
    const availability = await queryNotificationAvailability();
    this.systemNotifyEnabled = availability.enabled;
    this.systemBannerEnabled = availability.banner;
  }

  private async toggleNotifyOnFinish(on: boolean): Promise<void> {
    this.notifyOnFinish = on;
    const home = getContext(this).filesDir;
    if (!on) {
      try {
        saveAppSettings(home, { notify_on_finish: false });
      } catch (e) {
        console.info(`[mink-app] save notify setting failed: ${(e as BusinessError).message}`);
      }
      return;
    }
    const context = getContext(this) as common.UIAbilityContext;
    const granted = await requestNotificationPermission(context);
    await this.refreshNotifyAvailability();
    if (!granted) {
      this.notifyOnFinish = false;
      this.notice = '未获得通知权限，任务通知未开启';
      return;
    }
    try {
      saveAppSettings(home, { notify_on_finish: true });
      this.notice = '';
    } catch (e) {
      this.notifyOnFinish = false;
      this.notice = `保存设置失败：${(e as BusinessError).message}`;
    }
  }

  private toggleNotifyBanner(on: boolean): void {
    this.notifyBanner = on;
    try {
      saveAppSettings(getContext(this).filesDir, { notify_banner: on });
    } catch (e) {
      console.info(`[mink-app] save notify banner failed: ${(e as BusinessError).message}`);
    }
  }

  private async requestSystemNotification(): Promise<void> {
    const context = getContext(this) as common.UIAbilityContext;
    const granted = await requestNotificationPermission(context);
    await this.refreshNotifyAvailability();
    this.notice = granted ? '系统通知已开启' : '仍未获得通知权限；可到系统设置中手动开启';
  }

  private async openNotificationSettings(): Promise<void> {
    const context = getContext(this) as common.UIAbilityContext;
    const availability = await openSystemNotificationSettings(context);
    this.systemNotifyEnabled = availability.enabled;
    this.systemBannerEnabled = availability.banner;
  }

  /** 读取用户层配置；展示时掩码 api_key，复制时保留全文。 */
  private loadConfig(): void {
    const home = getContext(this).filesDir;
    const path = `${home}/home/.minkrc`;
    try {
      if (!fileIo.accessSync(path)) {
        this.configExists = false;
        this.rawConfig = '';
        this.configText = '';
        return;
      }
      const raw = fileIo.readTextSync(path);
      this.configExists = true;
      this.rawConfig = raw;
      this.configText = raw.replace(/api_key\s*=\s*"[^"]*"/g, 'api_key = "sk-****"');
    } catch (e) {
      this.configExists = false;
      this.notice = `读取配置失败：${(e as BusinessError).message}`;
    }
  }

  /** 复制完整配置（含明文 api_key）到系统剪贴板。 */
  private async copyConfig(): Promise<void> {
    if (this.rawConfig === '') {
      this.notice = '还没有可复制的配置';
      return;
    }
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.rawConfig);
      await pasteboard.getSystemPasteboard().setData(data);
      this.notice = '配置已复制到剪贴板';
    } catch (e) {
      this.notice = `复制失败：${(e as BusinessError).message}`;
    }
  }

  /** 导入配置文件到用户层：不写当前工作区，避免在工作目录生成 `.minkrc`。 */
  private async importConfig(): Promise<void> {
    this.notice = '';
    try {
      const documentPicker = new picker.DocumentViewPicker(getContext(this));
      const uris = await documentPicker.select({
        maxSelectNumber: 1,
        selectMode: picker.DocumentSelectMode.FILE,
      });
      if (uris.length === 0) {
        return;
      }
      const file = fileIo.openSync(uris[0], fileIo.OpenMode.READ_ONLY);
      const size = fileIo.statSync(file.fd).size;
      const buffer = new ArrayBuffer(size);
      fileIo.readSync(file.fd, buffer);
      fileIo.closeSync(file);
      const text = util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(buffer));
      if (text.trim() === '') {
        this.notice = '文件为空，未导入';
        return;
      }
      // 先用与运行时相同的解析器校验，避免保存一份坏配置后重启失败。
      const problem = mink.validateConfig(text);
      if (problem !== '') {
        this.notice = `配置格式错误：${problem}`;
        return;
      }
      const home = getContext(this).filesDir;
      const configHome = `${home}/home`;
      if (!fileIo.accessSync(configHome)) {
        fileIo.mkdirSync(configHome, true);
      }
      const target = `${configHome}/.minkrc`;
      const staged = `${target}.staged`;
      const out = fileIo.openSync(
        staged,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC
      );
      fileIo.writeSync(out.fd, text);
      fileIo.closeSync(out);
      if (fileIo.accessSync(target)) {
        fileIo.unlinkSync(target);
      }
      fileIo.renameSync(staged, target);
      this.loadConfig();
      // 热重载：不重启 server、不动 WebView，新会话直接读新配置。
      mink.reloadConfig();
      this.notice = '配置已更新；新会话生效';
    } catch (e) {
      this.notice = `导入失败：${(e as BusinessError).message}`;
    }
  }

  /**
   * 页脚展示的版本：优先取 product 的展示版本（可与 AGC 要求的数字版
   * versionName 不同，例如 1.0.0-RC3）；缺省时才回落到应用 `versionName`，
   * 读取失败才回落到运行时 crate 版本（`rust/Cargo.toml`，不会跟着发版走）。
   */
  private versionLabel(): string {
    const displayVersion: string = BuildProfile.MINK_DISPLAY_VERSION;
    if (displayVersion !== '') {
      return displayVersion;
    }
    try {
      return bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT).versionName;
    } catch (e) {
      console.info(`[mink-app] bundle version unreadable: ${(e as BusinessError).message}`);
      return mink.version();
    }
  }

  /** 退出华为帐号登录：清本地登录态并回登录页（不结束进程）。 */
  private logoutHuawei(): void {
    clearHuaweiAuth(getContext(this).filesDir);
    this.huaweiOpenID = '';
    this.huaweiAvatarUri = '';
    this.huaweiNickName = '';
    this.notice = '';
    try {
      router.clear();
    } catch (e) {
      console.info(`[mink-app] clear router failed: ${(e as BusinessError).message}`);
    }
    router.replaceUrl({ url: 'pages/HuaweiLogin' })
      .catch((err: BusinessError) => {
        console.info(`[mink-app] route to login failed: ${err.message}`);
      });
  }

  /** 展示用：openID 只露出头尾，避免整串铺在设置页。 */
  private maskOpenId(openID: string): string {
    if (openID.length <= 8) {
      return '已认证';
    }
    return `${openID.slice(0, 4)}****${openID.slice(-4)}`;
  }

  /** 消费系统返回键：退回上一页而不是整个 Ability。 */
  onBackPress(): boolean {
    router.back();
    return true;
  }

  build() {
    Column({ space: 12 }) {
      Row() {
        Text('应用设置').fontSize(20).fontWeight(FontWeight.Medium)
        Blank()
        Button('返回').buttonStyle(ButtonStyleMode.TEXTUAL)
          .fontColor($r('sys.color.ohos_id_color_text_hyperlink'))
          .onClick(() => { router.back(); })
      }.width('100%')

      // 内容区可滚动：配置预览加说明超过一屏，定高会把页脚（版本 / 备案号）顶出
      // 屏幕、被系统手势条裁掉一半。页脚固定在底部，始终可见。
      Scroll() {
        Column({ space: 12 }) {
      Text('工作区').fontSize(15).fontWeight(FontWeight.Medium).width('100%')
      Text('工作区固定在本应用沙箱内。素材可通过“上传文件”带入，产物可用系统分享导出。')
        .fontSize(12).fontColor($r('sys.color.ohos_id_color_text_secondary')).width('100%')

      Column({ space: 4 }) {
        Text('沙箱工作区').fontSize(14)
          .fontColor($r('sys.color.ohos_id_color_text_primary'))
        Text(this.currentRoot)
          .fontSize(11).fontColor($r('sys.color.ohos_id_color_text_secondary'))
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .padding(12)
      .backgroundColor($r('sys.color.ohos_id_color_card_bg'))
      .borderRadius(10)
      .alignItems(HorizontalAlign.Start)


      Row({ space: 8 }) {
        Button('浏览工作区文件')
          .onClick(() => {
            router.pushUrl({
              url: 'pages/WorkspaceFiles',
              params: { path: this.currentRoot },
            }).catch((err: BusinessError) => {
              console.info(`[mink-app] open files failed: ${err.message}`);
            });
          })
        Button('管理对话')
          .buttonStyle(ButtonStyleMode.TEXTUAL)
          .fontColor($r('sys.color.ohos_id_color_text_hyperlink'))
          .onClick(() => {
            router.pushUrl({ url: 'pages/Workspaces' }).catch((err: BusinessError) => {
              console.info(`[mink-app] open workspaces failed: ${err.message}`);
            });
          })
        Blank()
      }.width('100%')

      Text('运行期').fontSize(15).fontWeight(FontWeight.Medium).width('100%')
      Row({ space: 8 }) {
        Column({ space: 4 }) {
          Text('有会话在跑时保持屏幕常亮').fontSize(14)
            .fontColor($r('sys.color.ohos_id_color_text_primary'))
          Text('前台跑长任务时不让系统熄屏；切后台立即释放。默认关闭。')
            .fontSize(11).fontColor($r('sys.color.ohos_id_color_text_secondary'))
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Toggle({ type: ToggleType.Switch, isOn: this.keepScreenOn })
          .onChange((on: boolean) => {
            this.keepScreenOn = on;
            try {
              saveAppSettings(getContext(this).filesDir, { keep_screen_on: on });
            } catch (e) {
              console.info(`[mink-app] save keep screen on failed: ${(e as BusinessError).message}`);
            }
          })
      }
      .width('100%')
      .padding(12)
      .backgroundColor($r('sys.color.ohos_id_color_card_bg'))
      .borderRadius(10)

      Column({ space: 10 }) {
        Row({ space: 8 }) {
          Column({ space: 4 }) {
            Text('任务完成通知').fontSize(14)
              .fontColor($r('sys.color.ohos_id_color_text_primary'))
            Text('切后台后，会话完成、失败、中断或等待确认时发本地通知；点击通知直达该会话。默认关闭。')
              .fontSize(11).fontColor($r('sys.color.ohos_id_color_text_secondary'))
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)

          Toggle({ type: ToggleType.Switch, isOn: this.notifyOnFinish })
            .onChange((on: boolean) => {
              void this.toggleNotifyOnFinish(on);
            })
        }
        .width('100%')

        Row({ space: 8 }) {
          Column({ space: 4 }) {
            Text('通知横幅（条幅）').fontSize(14)
              .fontColor($r('sys.color.ohos_id_color_text_primary'))
            Text('用高优先级通道让系统在屏幕顶部弹出横幅；关闭后仅通知中心静默显示。')
              .fontSize(11).fontColor($r('sys.color.ohos_id_color_text_secondary'))
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)

          Toggle({ type: ToggleType.Switch, isOn: this.notifyBanner })
            .onChange((on: boolean) => {
              this.toggleNotifyBanner(on);
            })
        }
        .width('100%')

        if (this.notifyOnFinish && !this.systemNotifyEnabled) {
          Row({ space: 8 }) {
            Text('系统通知未开启，通知不会出现。').fontSize(11)
              .fontColor($r('sys.color.ohos_id_color_warning'))
              .layoutWeight(1)
            Button('开启系统通知')
              .buttonStyle(ButtonStyleMode.TEXTUAL)
              .fontColor($r('sys.color.ohos_id_color_text_hyperlink'))
              .onClick(() => { void this.requestSystemNotification(); })
          }
          .width('100%')
        } else if (this.notifyOnFinish && this.notifyBanner && !this.systemBannerEnabled) {
          Row({ space: 8 }) {
            Text('系统「横幅通知」已关闭，只能显示普通通知。').fontSize(11)
              .fontColor($r('sys.color.ohos_id_color_warning'))
              .layoutWeight(1)
            Button('去系统设置')
              .buttonStyle(ButtonStyleMode.TEXTUAL)
              .fontColor($r('sys.color.ohos_id_color_text_hyperlink'))
              .onClick(() => { void this.openNotificationSettings(); })
          }
          .width('100%')
        }
      }
      .width('100%')
      .padding(12)
      .backgroundColor($r('sys.color.ohos_id_color_card_bg'))
      .borderRadius(10)

      if (this.showHuaweiAccount) {
        Text('帐号').fontSize(15).fontWeight(FontWeight.Medium).width('100%')
        Column({ space: 8 }) {
          Row({ space: 10 }) {
            if (this.huaweiAvatarUri !== '') {
              Image(this.huaweiAvatarUri)
                .width(40).height(40).borderRadius(20).objectFit(ImageFit.Cover)
            } else {
              Text(this.huaweiNickName !== '' ? this.huaweiNickName.charAt(0) : '华')
                .width(40).height(40).borderRadius(20)
                .textAlign(TextAlign.Center).fontSize(16).fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.ohos_id_color_text_primary'))
                .backgroundColor($r('sys.color.ohos_id_color_sub_background'))
            }
            Column({ space: 4 }) {
              Text(this.huaweiNickName !== '' ? this.huaweiNickName : '华为帐号')
                .fontSize(14).fontColor($r('sys.color.ohos_id_color_text_primary'))
              Text(this.huaweiOpenID !== '' ? `已认证：${this.maskOpenId(this.huaweiOpenID)}` : '未登录')
                .fontSize(11).fontColor($r('sys.color.ohos_id_color_text_secondary'))
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            Button('退出登录')
              .buttonStyle(ButtonStyleMode.TEXTUAL)
              .fontColor($r('sys.color.ohos_id_color_warning'))
              .onClick(() => { this.logoutHuawei(); })
          }
          .width('100%')
        }
        .width('100%')
        .padding(12)
        .backgroundColor($r('sys.color.ohos_id_color_card_bg'))
        .borderRadius(10)
      }

      Text('用户配置（home/.minkrc）')
        .fontSize(15).fontWeight(FontWeight.Medium).width('100%')
      Text('也可以在会话页的「设置 → 模型服务」里直接编辑（作用域选「用户级」），保存后新会话立即生效。')
        .fontSize(12).fontColor($r('sys.color.ohos_id_color_text_secondary')).width('100%')
      Row({ space: 8 }) {
        Button('导入配置文件')
          .onClick(() => { void this.importConfig(); })
        Button('复制配置')
          .buttonStyle(ButtonStyleMode.TEXTUAL)
          .fontColor($r('sys.color.ohos_id_color_text_hyperlink'))
          .onClick(() => { void this.copyConfig(); })
        Blank()
        Text(this.configExists ? '已配置' : '未配置')
          .fontSize(12)
          .fontColor(this.configExists
            ? $r('sys.color.ohos_id_color_emphasize')
            : $r('sys.color.ohos_id_color_warning'))
      }.width('100%')

      Scroll() {
        Text(this.configText === '' ? '尚未导入配置文件' : this.configText)
          .fontSize(11)
          .fontColor($r('sys.color.ohos_id_color_text_primary'))
          .fontFamily('monospace')
          .width('100%')
      }
      .width('100%')
      .height(150)
      .padding(10)
      .backgroundColor($r('sys.color.ohos_id_color_card_bg'))
      .borderRadius(10)
      .align(Alignment.TopStart)
      // 内层滚到头后把剩下的手势交给页面，否则手指落在配置预览上就滚不动页面。
      .nestedScroll({
        scrollForward: NestedScrollMode.SELF_FIRST,
        scrollBackward: NestedScrollMode.SELF_FIRST,
      })

      Text('导入写入用户层，不写当前工作区；展示时 api_key 已掩码，复制为全文。')
        .fontSize(11).fontColor($r('sys.color.ohos_id_color_text_secondary')).width('100%')

      if (this.notice !== '') {
        Text(this.notice).fontSize(12).fontColor($r('sys.color.ohos_id_color_text_secondary')).width('100%')
      }
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
      }
      .layoutWeight(1)
      .width('100%')
      .align(Alignment.TopStart)
      .scrollBar(BarState.Auto)

      // 版本与工信部 ICP 备案号：备案过审后按要求在应用内展示（固定在页面底部）。
      Column({ space: 2 }) {
        Text(`Mink ${this.versionLabel()}`).fontSize(11).fontColor($r('sys.color.ohos_id_color_text_tertiary'))
        Text('浙ICP备2026110641号-2A').fontSize(11).fontColor($r('sys.color.ohos_id_color_text_tertiary'))
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
    .padding(16)
    .alignItems(HorizontalAlign.Start)
    // 系统配对：页面用 sub_background，卡片用 card_bg（见下方各 Column）。
    .backgroundColor($r('sys.color.ohos_id_color_sub_background'))
  }
}
