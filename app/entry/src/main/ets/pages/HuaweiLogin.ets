/**
 * 商店版登录页：用华为帐号（Account Kit）完成认证登录。
 *
 * 只在 `BuildProfile.MINK_HUAWEI_LOGIN=true` 的 product（store）下由
 * EntryAbility 作为入口页；开源/侧载版不会路由到这里，直接进 Index。
 *
 * 点击官方 `LoginWithHuaweiIDButton` 完成华为帐号登录后，再调用 Account Kit
 * 授权接口申请 `profile` scope，拉起系统授权窗口（获取头像和昵称），拿到
 * openID / unionID / avatarUri / nickName 后弹应用内确认框展示头像昵称，
 * 用户确认后保存本地登录态并进入工作台。
 */
import { BusinessError } from '@kit.BasicServicesKit';
import { authentication, LoginWithHuaweiIDButton, loginComponentManager } from '@kit.AccountKit';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import router from '@ohos.router';
import { readIncoming } from '../utils/incoming';
import { huaweiLoginRequired, saveHuaweiAuth } from '../utils/huaweiAuth';

/** 登录确认弹窗：展示华为帐号头像和昵称，确认后才落本地登录态。 */
@CustomDialog
struct HuaweiAccountConfirmDialog {
  controller?: CustomDialogController;
  avatarUri: string = '';
  nickName: string = '';
  onConfirm: () => void = () => {};
  onCancel: () => void = () => {};

  build() {
    Column({ space: 14 }) {
      if (this.avatarUri !== '') {
        Image(this.avatarUri)
          .width(72)
          .height(72)
          .borderRadius(36)
          .objectFit(ImageFit.Cover)
      } else {
        Text(this.nickName !== '' ? this.nickName.charAt(0) : '华')
          .width(72)
          .height(72)
          .borderRadius(36)
          .textAlign(TextAlign.Center)
          .fontSize(28)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.ohos_id_color_text_primary'))
          .backgroundColor($r('sys.color.ohos_id_color_sub_background'))
      }

      Text(this.nickName !== '' ? this.nickName : '华为帐号用户')
        .fontSize(18)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.ohos_id_color_text_primary'))
        .textAlign(TextAlign.Center)

      Text('已获取华为帐号头像和昵称，确认登录 Mink？')
        .fontSize(13)
        .lineHeight(20)
        .fontColor($r('sys.color.ohos_id_color_text_secondary'))
        .textAlign(TextAlign.Center)

      Row({ space: 12 }) {
        Button('取消')
          .layoutWeight(1)
          .backgroundColor($r('sys.color.ohos_id_color_sub_background'))
          .fontColor($r('sys.color.ohos_id_color_text_primary'))
          .onClick(() => {
            this.controller?.close();
            this.onCancel();
          })
        Button('确认登录')
          .layoutWeight(1)
          .backgroundColor('#E84026')
          .fontColor(Color.White)
          .onClick(() => {
            this.controller?.close();
            this.onConfirm();
          })
      }
      .width('100%')
      .margin({ top: 4 })
    }
    .width('100%')
    .padding(24)
    .alignItems(HorizontalAlign.Center)
  }
}

@Entry
@Component
struct HuaweiLoginPage {
  private readonly buttonController: loginComponentManager.LoginWithHuaweiIDButtonController =
    new loginComponentManager.LoginWithHuaweiIDButtonController();
  private readonly buttonParams: loginComponentManager.LoginWithHuaweiIDButtonParams = {
    style: loginComponentManager.Style.BUTTON_RED,
    loginType: loginComponentManager.LoginType.ID,
    supportDarkMode: true,
    borderRadius: 24,
    extraStyle: {
      buttonStyle: new loginComponentManager.ButtonStyle().loadingStyle({ show: true }),
    },
  };
  @State notice: string = '';
  @State busy: boolean = false;
  private pendingOpenID: string = '';
  private pendingUnionID: string = '';
  private pendingAvatarUri: string = '';
  private pendingNickName: string = '';
  private accountDialog: CustomDialogController | null = null;

  aboutToAppear(): void {
    // 开源版误入登录页时直接放行；正常入口由 EntryAbility 决定，不会走到这里。
    if (!huaweiLoginRequired()) {
      this.enterApp();
      return;
    }
    this.buttonController.onClickLoginWithHuaweiIDButton(
      (err: BusinessError, credential: loginComponentManager.HuaweiIDCredential) => {
        if (err) {
          const message = this.describeError(err);
          console.info(`[mink-app] huawei login failed: ${err.code} ${err.message}`);
          this.notice = message;
          return;
        }
        if (credential === undefined || credential === null
          || typeof credential.openID !== 'string' || credential.openID === '') {
          this.notice = '登录结果缺少帐号标识，请重试';
          return;
        }
        this.requestProfileAuthorization(credential.openID, credential.unionID ?? '');
      }
    );
  }

  /** 请求头像昵称授权：首次会拉起系统授权窗口，返回后展示确认弹窗。 */
  private requestProfileAuthorization(fallbackOpenID: string, fallbackUnionID: string): void {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.notice = '';
    try {
      const authRequest = new authentication.HuaweiIDProvider().createAuthorizationWithHuaweiIDRequest();
      authRequest.scopes = ['profile', 'openid'];
      authRequest.permissions = ['serviceauthcode'];
      authRequest.forceAuthorization = true;
      const state = util.generateRandomUUID();
      authRequest.state = state;

      const hostContext = this.getUIContext().getHostContext();
      if (hostContext === undefined) {
        this.busy = false;
        this.notice = '获取应用上下文失败，请重试';
        return;
      }
      const controller = new authentication.AuthenticationController(
        hostContext as common.UIAbilityContext
      );
      controller.executeRequest(authRequest).then((data: authentication.AuthenticationResponse) => {
        const response = data as authentication.AuthorizationWithHuaweiIDResponse;
        this.busy = false;
        if ((response.state ?? '') !== state) {
          console.info('[mink-app] huawei profile auth state mismatch');
          this.notice = '授权校验失败，请重试';
          return;
        }
        const credential = response.data;
        const openID = (credential?.openID ?? '') !== '' ? credential?.openID ?? '' : fallbackOpenID;
        const unionID = (credential?.unionID ?? '') !== '' ? credential?.unionID ?? '' : fallbackUnionID;
        if (openID === '') {
          this.notice = '登录结果缺少帐号标识，请重试';
          return;
        }
        this.showAccountConfirmDialog(
          openID,
          unionID,
          credential?.avatarUri ?? '',
          credential?.nickName ?? ''
        );
      }).catch((error: BusinessError) => {
        this.busy = false;
        console.info(`[mink-app] huawei profile auth failed: ${error.code} ${error.message}`);
        this.notice = this.describeError(error);
      });
    } catch (error) {
      this.busy = false;
      const err = error as BusinessError;
      console.info(`[mink-app] huawei profile auth exception: ${err.code} ${err.message}`);
      this.notice = this.describeError(err);
    }
  }

  private showAccountConfirmDialog(
    openID: string,
    unionID: string,
    avatarUri: string,
    nickName: string
  ): void {
    this.pendingOpenID = openID;
    this.pendingUnionID = unionID;
    this.pendingAvatarUri = avatarUri;
    this.pendingNickName = nickName;
    this.accountDialog = new CustomDialogController({
      builder: HuaweiAccountConfirmDialog({
        avatarUri: avatarUri,
        nickName: nickName,
        onConfirm: () => {
          this.completeLogin();
        },
        onCancel: () => {
          this.notice = '已取消登录，可重新点击按钮授权';
        },
      }),
      autoCancel: false,
      alignment: DialogAlignment.Center,
    });
    this.accountDialog.open();
  }

  /** 用户确认头像昵称后落本地登录态并进入工作台。 */
  private completeLogin(): void {
    try {
      saveHuaweiAuth(
        getContext(this).filesDir,
        this.pendingOpenID,
        this.pendingUnionID,
        this.pendingAvatarUri,
        this.pendingNickName
      );
      this.notice = '';
      console.info('[mink-app] huawei login ok');
      this.enterApp();
    } catch (e) {
      this.notice = `保存登录状态失败：${(e as BusinessError).message}`;
    }
  }

  /** 把常见 Account Kit / 系统错误码转成用户能照做的提示。 */
  private describeError(err: BusinessError): string {
    switch (err.code) {
      case 1001500001:
        return '应用签名证书指纹校验失败，请使用已登记指纹的正式签名包';
      case 1001500003:
        return '当前应用未开通头像昵称授权能力，请稍后重试';
      case 1001502001:
        return '当前设备未登录华为帐号，请先在系统设置中登录华为帐号后重试';
      case 1001502002:
        return '应用未获得授权，请稍后重试';
      case 1001502005:
        return '网络异常，请检查网络后重试';
      case 1001502009:
        return '华为帐号服务异常，请稍后重试';
      case 1001502012:
        return '已取消华为帐号授权，请点击按钮重新登录';
      case 1001502014:
        return '应用未获得头像昵称权限，请稍后重试';
      case 1005300001:
        return '未同意协议，无法完成登录';
      case 12300001:
        return '系统服务异常，请稍后重试';
      default:
        return `登录失败（${err.code}）：${err.message}`;
    }
  }

  /** 登录成功后进入工作台；分享进来的文件优先去保存页。 */
  private enterApp(): void {
    if (readIncoming().length > 0) {
      router.replaceUrl({ url: 'pages/WorkspaceFiles', params: { mode: 'save' } })
        .catch((err: BusinessError) => {
          console.info(`[mink-app] route to workspace files failed: ${err.message}`);
        });
      return;
    }
    router.replaceUrl({ url: 'pages/Index' })
      .catch((err: BusinessError) => {
        console.info(`[mink-app] route to index failed: ${err.message}`);
      });
  }

  /** 未登录时不能返回绕过登录页。 */
  onBackPress(): boolean {
    return true;
  }

  build() {
    Column({ space: 16 }) {
      Blank()
      Text('Mink').fontSize(28).fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.ohos_id_color_text_primary'))
      Text('使用华为帐号完成身份认证后继续使用')
        .fontSize(14)
        .fontColor($r('sys.color.ohos_id_color_text_secondary'))
        .textAlign(TextAlign.Center)
        .padding({ left: 24, right: 24 })

      Column() {
        LoginWithHuaweiIDButton({
          params: this.buttonParams,
          controller: this.buttonController,
        })
      }
      .width('100%')
      .height(48)
      .margin({ top: 12 })

      if (this.busy) {
        Text('正在验证华为帐号…')
          .fontSize(12)
          .fontColor($r('sys.color.ohos_id_color_text_secondary'))
          .textAlign(TextAlign.Center)
      } else if (this.notice !== '') {
        Text(this.notice)
          .fontSize(12)
          .fontColor($r('sys.color.ohos_id_color_warning'))
          .textAlign(TextAlign.Center)
          .padding({ left: 24, right: 24 })
      }
      Text('登录状态仅保存在本机，不会上传服务器。')
        .fontSize(11)
        .fontColor($r('sys.color.ohos_id_color_text_tertiary'))
        .textAlign(TextAlign.Center)
        .padding({ left: 24, right: 24 })
      Blank()
    }
    .width('100%')
    .height('100%')
    .padding(16)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .backgroundColor($r('sys.color.ohos_id_color_sub_background'))
  }
}
