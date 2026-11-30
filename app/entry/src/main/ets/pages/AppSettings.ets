/**
 * 应用级设置（原生页面）。
 *
 * 与 Web 设置的分工：Web 管 agent 配置（模型 / 端点 / api_key / 工具），
 * 这里只展示这台设备的工作区位置与版本信息。
 *
 * 公共下载目录选项已移除：`READ_WRITE_DOWNLOAD_DIRECTORY` 是受限权限，
 * 上架版本不申请 ACL，工作区固定在本应用沙箱内。
 */
import { appRecovery, common } from '@kit.AbilityKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { BusinessError, pasteboard } from '@kit.BasicServicesKit';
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
  @State notice: string = '';
  /** 展示用（api_key 掩码）；复制时用 rawConfig 的全文。 */
  @State configText: string = '';
  @State rawConfig: string = '';
  @State configExists: boolean = false;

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
    this.loadConfig();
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
      const uris = await documentPicker.select({ maxSelectNumber: 1 });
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
      this.notice = '导入成功，正在重启应用…';
      // 配置在 init() 时读取；不重启会继续用旧配置，首轮对话被拒。
      setTimeout(() => {
        try {
          appRecovery.restartApp();
        } catch (e) {
          console.info(`[mink-app] restart failed: ${(e as BusinessError).message}`);
          // 自动重启不可用时退回退出；用户重新打开即加载新配置。
          try {
            (getContext(this) as common.UIAbilityContext).terminateSelf();
          } catch (inner) {
            console.info(`[mink-app] terminate failed: ${(inner as BusinessError).message}`);
          }
        }
      }, 900);
    } catch (e) {
      this.notice = `导入失败：${(e as BusinessError).message}`;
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


      Text('用户配置（home/.minkrc）')
        .fontSize(15).fontWeight(FontWeight.Medium).width('100%')
      Row({ space: 8 }) {
        Button('导入配置文件')
          .onClick(() => { void this.importConfig(); })
        Button('复制配置')
          .enabled(this.rawConfig !== '')
          .onClick(() => { void this.copyConfig(); })
        Blank()
        Text(this.configExists ? '已配置' : '未配置')
          .fontSize(12).fontColor(this.configExists ? '#2E7D32' : '#B26A00')
      }.width('100%')

      Scroll() {
        Text(this.configText === '' ? '尚未导入配置文件' : this.configText)
          .fontSize(11)
          .fontFamily('monospace')
          .width('100%')
      }
      .width('100%')
      .height(150)
      .padding(10)
      .backgroundColor('#F5F5F5')
      .borderRadius(10)
      .align(Alignment.TopStart)

      Text('导入写入用户层，不写当前工作区；展示时 api_key 已掩码，复制为全文。')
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
