/**
 * 工作区文件浏览器（真实目录树）。
 *
 * 根是应用沙箱的 files 目录：`workspace`、`workspaces/*` 以及历史遗留的
 * `workspace6` 之类都是它的**真实子目录**，按实际层级逐层进入。根级只过滤
 * 掉运行时自己用的资产目录，其余原样呈现——不存在"钉在每层"的假条目。
 *
 * 打开/分享都**不传 `type`**：鸿蒙文档说明该字段可选，缺省时系统按 uri 的
 * 后缀名匹配；传笼统的 `general.file` 会把只注册具体类型的应用（如 WPS 之于
 * docx）过滤掉。
 */
import { common, Want } from '@kit.AbilityKit';
import { fileIo, fileUri, picker } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';
import router from '@ohos.router';

/** 列表里的一行。 */
interface Entry {
  name: string;
  path: string;
  size: number;
  dir: boolean;
}

/** 打开或分享共用的 Want：只给 uri + action，类型交给系统按后缀判定。 */
function viewWant(path: string): Want {
  return {
    action: 'ohos.want.action.viewData',
    uri: fileUri.getUriFromPath(path),
    flags: 0x00000001, // FLAG_AUTH_READ_URI_PERMISSION
  };
}

function openWithSystem(context: common.UIAbilityContext, entry: Entry): void {
  context.startAbility(viewWant(entry.path)).catch((error: BusinessError) => {
    console.info(`[mink-app] open failed: ${error.message}`);
  });
}

function shareFile(context: common.UIAbilityContext, entry: Entry): void {
  const want: Want = {
    action: 'ohos.want.action.sendData',
    uri: fileUri.getUriFromPath(entry.path),
    flags: 0x00000001,
  };
  context.startAbility(want).catch((error: BusinessError) => {
    console.info(`[mink-app] share failed: ${error.message}`);
  });
}

/** 运行时资产目录：只在根级隐藏，不参与浏览。 */
const RUNTIME_DIRS: string[] = [
  'python-runtime', 'python-sandbox', 'bin', 'home', '.mink', 'libs', 'cache', 'files',
];

@Entry
@Component
struct WorkspaceFilesPage {
  /** 浏览根：应用沙箱的 files 目录。 */
  @State root: string = '';
  @State cwd: string = '';
  @State entries: Entry[] = [];
  @State notice: string = '';

  aboutToAppear(): void {
    this.root = `${getContext(this).filesDir}`;
    // web 侧把当前浏览的目录带过来；没有就落在工作区根。
    const params = router.getParams() as Record<string, string> | undefined;
    const initial = params?.path ?? '';
    this.cwd = initial !== '' ? initial : this.root;
    this.refresh();
  }

  private refresh(): void {
    try {
      if (!fileIo.accessSync(this.cwd)) {
        this.entries = [];
        return;
      }
      const atRoot = this.cwd === this.root;
      const rows: Entry[] = [];
      for (const name of fileIo.listFileSync(this.cwd)) {
        // 只在根级隐藏运行时资产；工作区内部的同名目录照常显示。
        if (atRoot && RUNTIME_DIRS.includes(name)) continue;
        const path = `${this.cwd}/${name}`;
        try {
          const stat = fileIo.statSync(path);
          rows.push({ name, path, size: stat.size, dir: stat.isDirectory() });
        } catch {
          // 跳过读不到的条目。
        }
      }
      rows.sort((a, b) => {
        if (a.dir !== b.dir) return a.dir ? -1 : 1;
        return a.name.localeCompare(b.name);
      });
      this.entries = rows;
      this.notice = '';
    } catch (e) {
      this.notice = `读取失败：${(e as BusinessError).message}`;
    }
  }

  /** 相对根的路径；根显示为 `/`。 */
  private relative(): string {
    if (this.cwd === this.root) return this.root;
    return this.cwd.startsWith(`${this.root}/`) ? this.cwd.slice(this.root.length) : this.cwd;
  }

  private activate(entry: Entry): void {
    if (entry.dir) {
      this.cwd = entry.path;
      this.refresh();
      return;
    }
    openWithSystem(getContext(this) as common.UIAbilityContext, entry);
  }

  /** 用系统文件选择器跳到任意目录（快捷展示，不是唯一入口）。 */
  private async pickFolder(): Promise<void> {
    try {
      const context = getContext(this) as common.UIAbilityContext;
      const documentPicker = new picker.DocumentViewPicker(context);
      const uris = await documentPicker.select({
        maxSelectNumber: 1,
        selectMode: picker.DocumentSelectMode.FOLDER,
      });
      if (uris.length === 0) return;
      // picker 返回 `file://docs/...` 形式的 URI。目录树是按字符串拼子路径的，
      // 直接拿 URI 拼会拼出 `file://docs/x/y` 这种非路径串；用 FileUri 的
      // `path` 还原成沙箱路径再浏览。
      const picked = uris[0];
      let target = picked;
      try {
        const parsed = new fileUri.FileUri(picked);
        if (parsed.path !== '') target = parsed.path;
      } catch (e) {
        console.info(`[mink-app] resolve picked uri failed: ${(e as BusinessError).message}`);
      }
      this.cwd = target;
      this.refresh();
    } catch (e) {
      this.notice = `选择目录失败：${(e as BusinessError).message}`;
    }
  }

  private up(): void {
    // 不限在初始根：从工作区一路上溯到 `/` 是合法操作，只是默认从工作区开始。
    if (this.cwd === '/') return;
    const idx = this.cwd.lastIndexOf('/');
    if (idx < 0) return;
    this.cwd = idx === 0 ? '/' : this.cwd.slice(0, idx);
    this.refresh();
  }

  /** 消费系统返回键：退回上一页而不是整个 Ability。 */
  onBackPress(): boolean {
    router.back();
    return true;
  }

  private human(bytes: number): string {
    if (bytes < 1024) return `${bytes} B`;
    if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
    return `${(bytes / 1024 / 1024).toFixed(1)} MB`;
  }

  build() {
    Column({ space: 0 }) {
      Row() {
        Text('工作区文件').fontSize(20).fontWeight(FontWeight.Medium)
        Blank()
        Button('返回').buttonStyle(ButtonStyleMode.TEXTUAL).onClick(() => { router.back(); })
      }.width('100%').padding({ left: 16, right: 16, top: 12, bottom: 4 })

      Row({ space: 8 }) {
        Button('↑')
          .buttonStyle(ButtonStyleMode.TEXTUAL)
          .enabled(this.cwd !== '/')
          .onClick(() => { this.up(); })
        Text(this.relative()).fontSize(12).fontColor($r('sys.color.ohos_id_color_text_secondary')).layoutWeight(1)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        Button('目录…').buttonStyle(ButtonStyleMode.TEXTUAL)
          .onClick(() => { void this.pickFolder(); })
        Button('刷新').buttonStyle(ButtonStyleMode.TEXTUAL).onClick(() => { this.refresh(); })
      }.width('100%').padding({ left: 12, right: 12, bottom: 6 })

      if (this.notice !== '') {
        Text(this.notice).fontSize(12).fontColor($r('sys.color.ohos_id_color_warning'))
          .width('100%').padding({ left: 16, right: 16, bottom: 6 })
      }

      if (this.entries.length === 0) {
        Text('这个目录是空的').fontSize(13).fontColor($r('sys.color.ohos_id_color_text_secondary'))
          .width('100%').padding({ left: 16, top: 24 })
      } else {
        List({ space: 1 }) {
          ForEach(this.entries, (entry: Entry) => {
            ListItem() {
              Row({ space: 10 }) {
                Text(entry.dir ? '📁' : '📄').fontSize(16)
                Column({ space: 1 }) {
                  Text(entry.name).fontSize(15).maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
                  if (!entry.dir) {
                    Text(this.human(entry.size)).fontSize(11).fontColor($r('sys.color.ohos_id_color_text_secondary')).width('100%')
                  }
                }.alignItems(HorizontalAlign.Start).layoutWeight(1)
                if (entry.dir) {
                  Text('›').fontSize(16).fontColor('#BBB')
                }
              }
              .width('100%')
              .padding({ left: 16, right: 16, top: 12, bottom: 12 })
              .onClick(() => { this.activate(entry); })
              .gesture(
                LongPressGesture().onAction(() => {
                  if (!entry.dir) {
                    shareFile(getContext(this) as common.UIAbilityContext, entry);
                  }
                })
              )
            }
          }, (entry: Entry) => entry.path)
        }
        .width('100%')
        .layoutWeight(1)
        .divider({ strokeWidth: 0.5, color: '#EEE', startMargin: 42, endMargin: 16 })
      }
    }
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Start)
  }
}
