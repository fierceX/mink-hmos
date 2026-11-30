/**
 * 应用级设置（原生页面）。
 *
 * 与 Web 设置的分工：Web 管 agent 配置（模型 / 端点 / api_key / 工具），
 * 这里只展示这台设备的工作区位置与版本信息。
 *
 * 公共下载目录选项已移除：`READ_WRITE_DOWNLOAD_DIRECTORY` 是受限权限，
 * 上架版本不申请 ACL，工作区固定在本应用沙箱内。
 */
import { fileIo } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';
import router from '@ohos.router';
import mink from 'libmink_mobile.so';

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

@Entry
@Component
struct AppSettingsPage {
  @State sandboxRoot: string = '';

  aboutToAppear(): void {
    const home = getContext(this).filesDir;
    this.sandboxRoot = `${home}/workspace`;
    // 旧版本可能把工作区设到公共下载目录；该选项已移除，迁移回沙箱。
    const settings = loadAppSettings(home);
    if (settings.workspace_root !== null) {
      try {
        saveAppSettings(home, { workspace_root: null });
      } catch (e) {
        console.info(`[mink-app] workspace migration failed: ${(e as BusinessError).message}`);
      }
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

      Text('工作区').fontSize(15).fontWeight(FontWeight.Medium).width('100%')
      Text('工作区固定在本应用沙箱内。素材可通过“上传文件”带入，产物可用系统分享导出。')
        .fontSize(12).fontColor('#666').width('100%')

      Column({ space: 4 }) {
        Text('沙箱工作区').fontSize(14)
        Text(this.sandboxRoot)
          .fontSize(11).fontColor('#888')
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .padding(12)
      .backgroundColor('#F5F5F5')
      .borderRadius(10)
      .alignItems(HorizontalAlign.Start)

      Blank()
      Text(`Mink ${mink.version()}`).fontSize(11).fontColor('#AAA')
    }
    .width('100%')
    .height('100%')
    .padding(16)
    .alignItems(HorizontalAlign.Start)
  }
}
