/**
 * 应用级设置（原生页面）。
 *
 * 与 Web 设置的分工：Web 管 agent 配置（模型 / 端点 / api_key / 工具），
 * 这里管**这台设备的平台能力**——工作区落在哪个目录、下载目录权限、
 * 运行时实况。后者没法在 Web 层表达（桌面端根本不存在这些概念）。
 */
import { common } from '@kit.AbilityKit';
import { abilityAccessCtrl, bundleManager, Permissions } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';
import router from '@ohos.router';
import mink from 'libmink_mobile.so';

/** 公开下载目录的固定挂载点；可写性以探测结果为准。 */
const DOWNLOAD_ROOT = '/storage/Users/currentUser/Download';

/** 设置文件的形状（与 Rust 侧读取的字段保持一致）。 */
export interface AppSettings {
  /** 工作区根目录；`null` 表示使用沙箱内的 `workspace`。 */
  workspace_root: string | null;
}

/** 设置文件路径：与用户级 `.minkrc` 同目录，随 app 私有数据一起备份。 */
export function appSettingsPath(home: string): string {
  return `${home}/home/app-settings.json`;
}

/** 读设置；文件缺失或损坏时回落到默认值。 */
export function loadAppSettings(home: string): AppSettings {
  const path = appSettingsPath(home);
  try {
    if (!fileIo.accessSync(path)) {
      return { workspace_root: null };
    }
    const text = fileIo.readTextSync(path);
    const parsed = JSON.parse(text) as AppSettings;
    const root = parsed.workspace_root;
    return { workspace_root: typeof root === 'string' && root !== '' ? root : null };
  } catch (e) {
    console.info(`[mink-app] app settings unreadable: ${(e as BusinessError).message}`);
    return { workspace_root: null };
  }
}

function saveAppSettings(home: string, settings: AppSettings): void {
  const path = appSettingsPath(home);
  const file = fileIo.openSync(
    path,
    fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC
  );
  fileIo.writeSync(file.fd, JSON.stringify(settings, null, 2));
  fileIo.closeSync(file);
}

/** 探测一个目录能否创建并写入文件；不依赖权限位推断。 */
function probeWritable(dir: string): boolean {
  const probe = `${dir}/.mink-probe-${Date.now()}`;
  try {
    const file = fileIo.openSync(
      probe,
      fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC
    );
    fileIo.writeSync(file.fd, 'ok');
    fileIo.closeSync(file);
    fileIo.unlinkSync(probe);
    return true;
  } catch (e) {
    console.info(`[mink-app] not writable: ${dir}: ${(e as BusinessError).message}`);
    return false;
  }
}

@Entry
@Component
struct AppSettingsPage {
  @State workspaceRoot: string | null = null;
  @State sandboxRoot: string = '';
  @State downloadGranted: boolean = false;
  @State busy: boolean = false;
  @State notice: string = '';

  aboutToAppear(): void {
    const home = getContext(this).filesDir;
    this.sandboxRoot = `${home}/workspace`;
    const settings = loadAppSettings(home);
    this.workspaceRoot = settings.workspace_root;
    // 重新进入页面时回查真实授权状态：只靠内存标志会把“已授权”显示成未授权。
    this.refreshDownloadState();
  }

  /** 回查下载目录权限，并在已授权时做一次真实可写探测。 */
  private refreshDownloadState(): void {
    try {
      const manager = abilityAccessCtrl.createAtManager();
      const info = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION
      );
      const status = manager.checkAccessTokenSync(
        info.appInfo.accessTokenId,
        'ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY' as Permissions
      );
      if (status !== abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
        this.downloadGranted = false;
        return;
      }
      // 权限可能是用户在系统设置里手动给的：子目录还没建时 probe 会因
      // ENOENT 直接失败，页面就会误显“未授权”。先补建再探测。
      const minkDir = `${DOWNLOAD_ROOT}/mink`;
      if (!fileIo.accessSync(minkDir)) {
        fileIo.mkdirSync(minkDir, true);
      }
      this.downloadGranted = probeWritable(minkDir);
    } catch (e) {
      console.info(`[mink-app] check download permission failed: ${(e as BusinessError).message}`);
      this.downloadGranted = false;
    }
  }

  /** 申请下载目录权限：授权后立刻做一次可写探测，结果写回界面。 */
  private async requestDownload(): Promise<void> {
    this.busy = true;
    this.notice = '';
    try {
      const context = getContext(this) as common.UIAbilityContext;
      const permission: Permissions = 'ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY';
      const manager = abilityAccessCtrl.createAtManager();
      const status = await manager.requestPermissionsFromUser(context, [permission]);
      const granted = status.authResults.length > 0 && status.authResults[0] === 0;
      if (!granted) {
        this.downloadGranted = false;
        this.notice = '未授权：仍可使用沙箱内工作区';
        return;
      }
      const minkDir = `${DOWNLOAD_ROOT}/mink`;
      try {
        if (!fileIo.accessSync(minkDir)) {
          fileIo.mkdirSync(minkDir, true);
        }
      } catch (e) {
        this.downloadGranted = false;
        this.notice = `无法创建 ${minkDir}：${(e as BusinessError).message}`;
        return;
      }
      this.downloadGranted = probeWritable(minkDir);
      this.notice = this.downloadGranted ? `下载目录可用：${minkDir}` : '授权成功但目录不可写';
    } catch (e) {
      this.downloadGranted = false;
      this.notice = `申请失败：${(e as BusinessError).message}`;
    } finally {
      this.busy = false;
    }
  }

  /** 写设置并提示需要重启会话（工作区根只在 server 启动时读取）。 */
  private choose(root: string | null): void {
    const home = getContext(this).filesDir;
    try {
      saveAppSettings(home, { workspace_root: root });
      this.workspaceRoot = root;
      this.notice = '已保存；重启 App 后生效';
    } catch (e) {
      this.notice = `保存失败：${(e as BusinessError).message}`;
    }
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
          .onClick(() => { router.back(); })
      }.width('100%')

      Text('工作区根目录').fontSize(15).fontWeight(FontWeight.Medium).width('100%')
      Text('新建会话默认落在这里。改动在下次启动 App 时生效。')
        .fontSize(12).fontColor('#666').width('100%')

      Column({ space: 8 }) {
        Row({ space: 10 }) {
          Radio({ value: 'sandbox', group: 'workspace' })
            .checked(this.workspaceRoot === null)
            .onChange((checked: boolean) => { if (checked) this.choose(null); })
          Column() {
            Text('沙箱内（默认）').fontSize(14)
            Text(this.sandboxRoot).fontSize(11).fontColor('#888').maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        }.width('100%')

        Row({ space: 10 }) {
          Radio({ value: 'download', group: 'workspace' })
            .checked(this.workspaceRoot !== null)
            // 未授权时整个选项禁用：`READ_WRITE_DOWNLOAD_DIRECTORY` 是受限权限，
            // debug 签名下系统直接拒绝且不弹窗，让用户反复点只会困惑。
            .enabled(this.downloadGranted)
            .onChange((checked: boolean) => {
              if (!checked) return;
              if (!this.downloadGranted) {
                this.notice = '请先授权下载目录';
                return;
              }
              this.choose(`${DOWNLOAD_ROOT}/mink`);
            })
          Column() {
            Text('下载目录').fontSize(14).fontColor(this.downloadGranted ? '#000' : '#AAA')
            Text(`${DOWNLOAD_ROOT}/mink`).fontSize(11).fontColor('#888').maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        }.width('100%')
      }.width('100%').padding(12).backgroundColor('#F5F5F5').borderRadius(10)

      Row({ space: 8 }) {
        Button(this.busy ? '申请中…' : '申请下载目录权限')
          .enabled(!this.busy)
          .onClick(() => { void this.requestDownload(); })
        Text(this.downloadGranted ? '已授权' : '未授权')
          .fontSize(12).fontColor(this.downloadGranted ? '#2E7D32' : '#B26A00')
      }.width('100%')

      Text('下载目录属于受限权限（system_basic）：debug 签名下系统不会弹授权框，需要正式证书并在 AppGallery Connect 申请 ACL 后才可用。当前请使用沙箱内工作区，素材用“上传文件”带进来。')
        .fontSize(11).fontColor('#888').width('100%')

      if (this.notice !== '') {
        Text(this.notice).fontSize(12).fontColor('#444').width('100%')
      }

      Blank()
      Text(`Mink ${mink.version()}`).fontSize(11).fontColor('#AAA')
    }
    .width('100%')
    .height('100%')
    .padding(16)
    .alignItems(HorizontalAlign.Start)
  }
}
