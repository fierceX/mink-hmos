/**
 * 工作区文件管理器（原生页面）。
 *
 * 预览交给系统应用（`startAbility(viewData)`）；这个页面只负责目录进出、
 * 打开、分享与删除。删除有三道闸：
 *
 * 1. 只有应用沙箱内（`filesDir` 下）的条目才有删除入口；
 * 2. 运行时目录（`home` / `.mink` / `python-runtime` / IEC sysroot）受保护；
 * 3. 目录只允许删空目录，符号链接只能删链接本身、不能进入。
 *
 * 列表用 `lstatSync`（不跟随链接）：`fileIo` 没有 realpath，若用 `statSync`，
 * 一个指向受保护目录的链接会以"目录"身份进入，前缀判定就被绕过了。
 */
import { common } from '@kit.AbilityKit';
import { fileIo, fileUri, picker } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';
import router from '@ohos.router';
import { clearIncoming, IncomingFile, readIncoming } from '../utils/incoming';
import { loadAppSettings, saveAppSettings } from './AppSettings';
import { canDelete, isProtected, normalizePath } from '../utils/protectedPaths';
import { openWithSystem, sharePath } from '../utils/fileActions';

/** 列表里的一行。 */
interface Entry {
  name: string;
  path: string;
  size: number;
  dir: boolean;
  /** 符号链接：不进入，只能删除链接本身。 */
  link: boolean;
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
  /** 保存模式：由「分享到 Mink」进入，选一个目录把待存文件放进去。 */
  @State saveMode: boolean = false;
  @State pending: IncomingFile[] = [];

  aboutToAppear(): void {
    console.info('[mink-app] T save-page-appear');
    // 归一化后再比较：`params.path` 可能带尾斜杠（`.../files/`），那样
    // `cwd === root` 判不出来，根级的运行时目录过滤就失效了。
    this.root = normalizePath(`${getContext(this).filesDir}`);
    // web 侧把当前浏览的目录带过来；没有就落在工作区根。
    const params = router.getParams() as Record<string, string> | undefined;
    this.pending = readIncoming();
    // 热启动由 `onNewWant` 带 `mode=save` 压栈；冷启动本页就是入口页。
    this.saveMode = params?.mode === 'save' || this.pending.length > 0;
    // 保存模式下默认落在工作区根（也就是 agent 的 cwd）。
    const initial = params?.path ?? '';
    this.cwd = initial !== '' ? normalizePath(initial) : this.defaultTarget();
    this.refresh();
  }

  /** 从其他页面返回时刷新（删除、外部写入都能立即反映）。 */
  onPageShow(): void {
    if (this.cwd !== '') {
      this.refresh();
    }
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
          // lstat：链接本身也作为一个条目，不跟随目标。
          const stat = fileIo.lstatSync(path);
          const link = stat.isSymbolicLink();
          rows.push({
            name,
            path,
            size: stat.size,
            dir: !link && stat.isDirectory(),
            link,
          });
        } catch {
          // 跳过读不到的条目。
        }
      }
      rows.sort((a, b) => {
        if (a.dir !== b.dir) return a.dir ? -1 : 1;
        if (a.link !== b.link) return a.link ? 1 : -1;
        return a.name.localeCompare(b.name);
      });
      this.entries = rows;
      this.notice = '';
    } catch (e) {
      this.notice = `读取失败：${(e as BusinessError).message}`;
    }
  }

  /** 保存模式的落点默认值：当前默认工作区，取不到就退回沙箱根。 */
  private defaultTarget(): string {
    const context = getContext(this) as common.UIAbilityContext;
    const settings = loadAppSettings(`${context.filesDir}`);
    const root = settings.workspace_root;
    return root !== null && fileIo.accessSync(root) ? normalizePath(root) : `${context.filesDir}/workspace`;
  }

  /** 相对根的路径；根显示为绝对路径。 */
  private relative(): string {
    if (this.cwd === this.root) return this.root;
    return this.cwd.startsWith(`${this.root}/`) ? this.cwd.slice(this.root.length) : this.cwd;
  }

  private activate(entry: Entry): void {
    if (entry.link) {
      this.notice = '符号链接不进入；可以从「…」里删除链接本身';
      return;
    }
    if (entry.dir) {
      this.cwd = entry.path;
      this.refresh();
      return;
    }
    openWithSystem(getContext(this) as common.UIAbilityContext, entry.path);
  }

  /** 每行的操作菜单：按条目类型与保护状态裁剪。 */
  private menuFor(entry: Entry): MenuElement[] {
    const items: MenuElement[] = [];
    if (entry.link) {
      items.push({ value: '符号链接（不进入）', enabled: false, action: () => {} });
    } else {
      items.push({
        value: entry.dir ? '进入' : '打开',
        action: () => {
          this.activate(entry);
        },
      });
      if (!entry.dir) {
        items.push({
          value: '分享',
          action: () => {
            sharePath(getContext(this) as common.UIAbilityContext, entry.path);
          },
        });
      }
    }
    if (canDelete(entry.path, this.root)) {
      items.push({
        value: '删除',
        action: () => {
          this.confirmDelete(entry);
        },
      });
    } else if (isProtected(entry.path, this.root)) {
      items.push({ value: '运行时目录，已保护', enabled: false, action: () => {} });
    } else {
      items.push({ value: '沙箱外，只读', enabled: false, action: () => {} });
    }
    return items;
  }

  /**
   * 把暂存文件逐个拷进当前目录。
   *
   * 成功后把该目录写成默认工作区，让 agent 下一次会话直接落在里面。
   */
  private saveHere(): void {
    if (this.pending.length === 0) {
      this.notice = '没有待保存的文件';
      return;
    }
    // 目标必须是沙箱内的普通目录：`<filesDir>` 本身和运行时目录都不能当
    // 工作区，否则 home/.minkrc、.mink/ 会直接暴露成工作区根。
    if (this.cwd === this.root || !this.cwd.startsWith(`${this.root}/`)
      || isProtected(this.cwd, this.root)) {
      this.notice = '这个目录不能作为保存位置（受保护或不在应用沙箱内）';
      return;
    }
    let saved = 0;
    const failures: string[] = [];
    for (const file of this.pending) {
      const target = this.uniqueTarget(this.cwd, file.name);
      try {
        fileIo.copyFileSync(file.path, target);
        saved += 1;
      } catch (e) {
        failures.push(`${file.name}：${(e as BusinessError).message}`);
      }
    }
    if (saved === 0) {
      this.notice = `保存失败：${failures.join('；')}`;
      return;
    }
    const context = getContext(this) as common.UIAbilityContext;
    try {
      const home = `${context.filesDir}`;
      // 工作区没变就不写设置、也不重启服务：重启会重建 Registry，活跃会话得重新
      // 打开（旧 Registry 不关会话时还会撞 session.lock）。存到当前工作区是最
      // 常见的路径，不该为它打断正在跑的对话。
      const previous = loadAppSettings(home).workspace_root ?? `${home}/workspace`;
      if (previous !== this.cwd) {
        saveAppSettings(home, { workspace_root: this.cwd });
        // Index 的 onPageShow 据此重启服务并重载 Web 页面。
        AppStorage.setOrCreate('minkWorkspaceChanged', 1);
      }
    } catch (e) {
      this.notice = `已保存 ${saved} 个文件，但工作区设置失败：${(e as BusinessError).message}`;
    }
    this.cleanupTemps(this.pending);
    clearIncoming();
    this.pending = [];
    // 不做 toast / 提示条：本应用的 toast 主题缺失、页面内浮层也实测会让
    // ArkUI abort。回到 Index 后欢迎页本身就会显示新工作区，反馈足够。
    if (failures.length > 0) {
      console.info(`[mink-app] save failures: ${failures.join('; ')}`);
    }
    this.leaveAfterSave();
  }

  /** 目录内重名时加 `-1`、`-2`…… */
  private uniqueTarget(dir: string, name: string): string {
    let candidate = `${dir}/${name}`;
    if (!fileIo.accessSync(candidate)) {
      return candidate;
    }
    const dot = name.lastIndexOf('.');
    const base = dot > 0 ? name.slice(0, dot) : name;
    const ext = dot > 0 ? name.slice(dot) : '';
    for (let i = 1; i < 1000; i += 1) {
      candidate = `${dir}/${base}-${i}${ext}`;
      if (!fileIo.accessSync(candidate)) {
        return candidate;
      }
    }
    return `${dir}/${base}-${Date.now()}${ext}`;
  }

  /** 取消保存：清掉待存清单与缓存里的临时拷贝，再离开。 */
  private cancelSave(): void {
    if (this.saveMode) {
      this.cleanupTemps(this.pending);
      clearIncoming();
      this.pending = [];
    }
    this.leaveAfterSave();
  }

  /** 删掉缓存里的临时拷贝（拷完/取消都要删，否则大文件会一直占着）。 */
  private cleanupTemps(files: IncomingFile[]): void {
    for (const file of files) {
      try {
        fileIo.unlinkSync(file.path);
      } catch (e) {
        console.info(`[mink-app] clean temp failed: ${(e as BusinessError).message}`);
      }
    }
  }

  /** 冷启动时本页是入口页，栈里没有上一页，只能换成 Index。 */
  private leaveAfterSave(): void {
    if (Number.parseInt(router.getLength(), 10) > 1) {
      router.back();
      return;
    }
    router.replaceUrl({ url: 'pages/Index' }).catch((error: BusinessError) => {
      console.info(`[mink-app] go to index failed: ${error.message}`);
    });
  }

  private pendingNames(): string {
    return this.pending.map((file: IncomingFile) => file.name).join('、');
  }

  private confirmDelete(entry: Entry): void {
    const kind = entry.dir ? '目录' : entry.link ? '符号链接' : this.human(entry.size);
    AlertDialog.show({
      title: entry.dir ? '删除目录' : '删除文件',
      message: `${entry.name}\n${kind}\n永久删除，无法恢复。${entry.dir ? '\n（只有空目录可以删除）' : ''}`,
      primaryButton: {
        value: '取消',
        action: () => {},
      },
      secondaryButton: {
        value: '删除',
        fontColor: $r('sys.color.ohos_id_color_alert'),
        action: () => {
          this.remove(entry);
        },
      },
    });
  }

  private remove(entry: Entry): void {
    try {
      if (entry.dir) {
        // 这个平台上的 `rmdirSync` 会**递归删掉整个目录**（实测），与
        // 文档里 "Directory not empty" 的预期相反。所以"只删空目录"必须
        // 自己做：先列一遍，非空直接拒绝。
        const children = fileIo.listFileSync(entry.path);
        if (children.length > 0) {
          this.notice = `目录非空（${children.length} 项），未删除：${entry.name}`;
          return;
        }
        fileIo.rmdirSync(entry.path);
      } else {
        fileIo.unlinkSync(entry.path);
      }
      this.refresh();
      // 放在 refresh 之后：refresh 成功时会清空 notice。
      this.notice = `已删除 ${entry.name}`;
    } catch (e) {
      this.notice = `删除失败：${(e as BusinessError).message}`;
    }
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
      this.cwd = normalizePath(target);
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
    // 保存模式的返回等于取消：同样要清待存清单，否则下次打开本页会被
    // 残留状态强行拉进保存模式。
    if (this.saveMode) {
      this.cancelSave();
      return true;
    }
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
        Text(this.saveMode ? '保存到工作区' : '工作区文件').fontSize(20).fontWeight(FontWeight.Medium)
        Blank()
        Button(this.saveMode ? '取消' : '返回').buttonStyle(ButtonStyleMode.TEXTUAL).onClick(() => { this.cancelSave(); })
      }.width('100%').padding({ left: 16, right: 16, top: 12, bottom: 4 })

      if (this.saveMode) {
        Column({ space: 6 }) {
          Text(`收到 ${this.pending.length} 个文件：${this.pendingNames()}`)
            .fontSize(13).width('100%').maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text('选一个目录，点「保存到当前目录」。保存后该目录会成为默认工作区。')
            .fontSize(12).fontColor($r('sys.color.ohos_id_color_text_secondary')).width('100%')
          Button('保存到当前目录')
            .width('100%')
            .enabled(this.pending.length > 0)
            .onClick(() => { this.saveHere(); })
        }
        .alignItems(HorizontalAlign.Start)
        .width('100%')
        .padding({ left: 16, right: 16, bottom: 8 })
      }

      Row({ space: 8 }) {
        Button('↑')
          .buttonStyle(ButtonStyleMode.TEXTUAL)
          .enabled(this.cwd !== '/')
          .onClick(() => { this.up(); })
        Text(this.relative()).fontSize(12).fontColor($r('sys.color.ohos_id_color_text_secondary')).layoutWeight(1)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        if (!this.saveMode) {
          // 系统选择器给的是 docs URI，按路径写不进去，保存模式下不提供。
          Button('目录…').buttonStyle(ButtonStyleMode.TEXTUAL)
            .onClick(() => { void this.pickFolder(); })
        }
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
                Text(entry.link ? '🔗' : entry.dir ? '📁' : '📄').fontSize(16)
                Column({ space: 1 }) {
                  Text(entry.name).fontSize(15).maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
                  if (!entry.dir) {
                    Text(entry.link ? '符号链接' : this.human(entry.size))
                      .fontSize(11).fontColor($r('sys.color.ohos_id_color_text_secondary')).width('100%')
                  }
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                .onClick(() => { this.activate(entry); })

                if (entry.dir) {
                  Text('›').fontSize(16).fontColor($r('sys.color.ohos_id_color_text_tertiary')).margin({ right: 4 })
                }
                Button('…')
                  .buttonStyle(ButtonStyleMode.TEXTUAL)
                  .fontSize(16)
                  .bindMenu(this.menuFor(entry))
              }
              .width('100%')
              .padding({ left: 16, right: 8, top: 8, bottom: 8 })
            }
          }, (entry: Entry) => entry.path)
        }
        .width('100%')
        .layoutWeight(1)
        .margin({ left: 12, right: 12, bottom: 12 })
        .borderRadius(12)
        .backgroundColor($r('sys.color.ohos_id_color_card_bg'))
        .divider({ strokeWidth: 0.5, color: $r('sys.color.ohos_id_color_list_separator'), startMargin: 42, endMargin: 16 })
      }
    }
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Start)
    .backgroundColor($r('sys.color.ohos_id_color_sub_background'))
  }
}
