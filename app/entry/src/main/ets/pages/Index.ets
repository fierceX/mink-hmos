import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import mink from 'libmink_mobile.so';
import { IecRuntime } from '../service/IecRuntime';
import { fileIo } from '@kit.CoreFileKit';
import { BusinessError, zlib } from '@kit.BasicServicesKit';
import { webview } from '@kit.ArkWeb';
import router from '@ohos.router';
import { appSettingsPath, loadAppSettings } from './AppSettings';
import { openWithSystem, sandboxPath, sharePath } from '../utils/fileActions';

/**
 * 暴露给 Web 的原生能力。
 *
 * 只注入到 ArkWeb 的 `window.minkNative`：桌面浏览器没有这个对象，web 侧的
 * 入口会自然不渲染，不需要为平台准备两套界面。
 */
class MinkBridge {
  private home(): string {
    return `${getContext()?.filesDir ?? ''}`;
  }

  /** 当前工作区根（绝对路径）；未设置时回落到沙箱内 `workspace`。 */
  getWorkspaceRoot(): string {
    const home = this.home();
    const configured = loadAppSettings(home).workspace_root;
    // 下载目录工作区已下线：旧设置若指向公共下载目录，回落到沙箱。
    if (configured !== null && configured.startsWith('/storage/Users/currentUser/Download')) {
      return `${home}/workspace`;
    }
    return configured ?? `${home}/workspace`;
  }

  /** 打开原生「工作区根目录」选择页（设置里的入口）。 */
  openWorkspaceRoot(): void {
    router.pushUrl({ url: 'pages/AppSettings' }).catch((err: BusinessError) => {
      console.info(`[mink-app] open settings failed: ${err.message}`);
    });
  }

  /** Web 没有可处理的返回时退出应用。 */
  closeApp(): void {
    (getContext(this) as common.UIAbilityContext).terminateSelf();
  }

  /**
   * Web 的主题选择（已解析成明暗）同步给原生：整应用切换色彩模式，
   * 原生页面的 `$r('sys.color…')` 资源随之变成深/浅色系。
   */
  setThemeMode(dark: boolean): void {
    AppStorage.setOrCreate('minkDark', dark);
    try {
      const context = getContext(this) as common.UIAbilityContext;
      context.getApplicationContext().setColorMode(
        dark
          ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK
          : ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT,
      );
    } catch (e) {
      console.info(`[mink-app] setColorMode failed: ${(e as BusinessError).message}`);
    }
  }

  /**
   * Web 请求系统预览一个工作区文件；`path` 可以是绝对路径或工作区相对路径。
   * 只接受沙箱内的文件，越界返回 false（页面据此回退到文件管理器）。
   */
  openFile(path: string): boolean {
    const context = getContext(this) as common.UIAbilityContext;
    const resolved = sandboxPath(`${context.filesDir}`, path);
    if (resolved === undefined) {
      console.info(`[mink-app] openFile rejected: ${path}`);
      return false;
    }
    return openWithSystem(context, resolved);
  }

  /** Web 请求把工作区文件分享到其他应用；校验规则同 `openFile`。 */
  shareFile(path: string): boolean {
    const context = getContext(this) as common.UIAbilityContext;
    const resolved = sandboxPath(`${context.filesDir}`, path);
    if (resolved === undefined) {
      console.info(`[mink-app] shareFile rejected: ${path}`);
      return false;
    }
    return sharePath(context, resolved);
  }

  /** 打开原生文件浏览页；`path` 是 web 当前所在目录，作为初始位置。 */
  openWorkspaceFiles(path?: string): void {
    router.pushUrl({
      url: 'pages/WorkspaceFiles',
      params: { path: path ?? '' },
    }).catch((err: BusinessError) => {
      console.info(`[mink-app] open files failed: ${err.message}`);
    });
  }
}

const NATIVE_BRIDGE = new MinkBridge();

@Entry
@Component
struct Index {
  @State url: string = '';
  @State error: string = '';
  /** 一次性事件标志：原生页面改完会话数据（如删除对话）置 1，返回时通知 Web。 */
  @StorageLink('minkSessionsChanged') sessionsChanged: number = 0;
  /** 保存页切换了默认工作区：需要重建服务并重载页面。 */
  @StorageLink('minkWorkspaceChanged') workspaceChanged: number = 0;
  private controller: webview.WebviewController = new webview.WebviewController();

  aboutToAppear(): void {
    // 让首帧先渲染：解压与 init/startServer 都是同步或长耗时操作。
    setTimeout(() => {
      void this.boot();
    }, 200);
  }

  /**
   * 把随包的 Python 运行时释放到沙箱，返回 `PYTHONPATH`。
   *
   * - 标准库 / 三方纯 Python 包 / XlsxWriter 是 zip：zipimport 能直接用，复制即可。
   * - `extras.zip` 必须解压成目录：numpy/pandas/docx 的数据文件靠
   *   `os.path` 定位，zip 内路径一律 False。
   * - `fonts.zip` 解到 `runtime/fonts/`：中文字体是 IEC 的 `typst` 命令与
   *   matplotlib/Pillow 共用的，`guncat_fonts` 就是在 python312.zip 同级找
   *   `fonts/`，所以这个位置不能改。
   * - C 扩展（含 numpy/pandas/scipy 的 `.so`）在 app 的 lib 目录，
   *   那是设备上唯一允许 `dlopen` 的位置，直接写进 `PYTHONPATH`。
   */
  private async ensurePythonRuntime(home: string): Promise<string | undefined> {
    const runtime = `${home}/python-runtime`;
    const marker = `${runtime}/.ready`;
    try {
      if (!fileIo.accessSync(runtime)) {
        fileIo.mkdirSync(runtime, true);
      }
    } catch (e) {
      console.info(`[mink-app] python runtime mkdir failed: ${(e as BusinessError).message}`);
      return undefined;
    }

    const copyRaw = (name: string): boolean => {
      const target = `${runtime}/${name}`;
      try {
        if (fileIo.accessSync(target)) {
          return true;
        }
        const data = getContext(this).resourceManager.getRawFileContentSync(name);
        const file = fileIo.openSync(
          target,
          fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC
        );
        fileIo.writeSync(file.fd, data.buffer as ArrayBuffer);
        fileIo.closeSync(file);
        return true;
      } catch (e) {
        console.info(`[mink-app] ${name} copy failed: ${(e as BusinessError).message}`);
        return false;
      }
    };

    try {
      copyRaw('python312.zip');
      copyRaw('site-packages.zip');
      copyRaw('xlsxwriter.zip');
      // extras 解压成目录（只解一次）。
      const extrasDir = `${runtime}/extras`;
      if (!fileIo.accessSync(extrasDir)) {
        if (copyRaw('extras.zip')) {
          try {
            fileIo.mkdirSync(extrasDir, true);
          } catch (e) {
            // 已存在。
          }
          console.info('[mink-app] unpacking extras.zip');
          await zlib.decompressFile(`${runtime}/extras.zip`, extrasDir);
          fileIo.unlinkSync(`${runtime}/extras.zip`);
        }
      }
      // 字体：IEC 的 `typst` 命令与 Python 的 matplotlib/Pillow 共用同一份。
      // 位置固定为 `runtime/fonts/`（`guncat_fonts` 在 python312.zip 同级找它）。
      // 完成标记放在目录里：解压到一半被强停时目录已存在、字体却不全，
      // 只看目录会让一次失败永久生效。
      const fontsDir = `${runtime}/fonts`;
      const fontsReady = `${fontsDir}/.ready`;
      if (!fileIo.accessSync(fontsReady)) {
        if (copyRaw('fonts.zip')) {
          try {
            fileIo.mkdirSync(fontsDir, true);
          } catch (e) {
            // 已存在。
          }
          console.info('[mink-app] unpacking fonts.zip');
          await zlib.decompressFile(`${runtime}/fonts.zip`, fontsDir);
          fileIo.unlinkSync(`${runtime}/fonts.zip`);
          const handle = fileIo.openSync(fontsReady,
            fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
          fileIo.writeSync(handle.fd, '1');
          fileIo.closeSync(handle);
        }
      }
      if (!fileIo.accessSync(marker)) {
        const handle = fileIo.openSync(marker, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY);
        fileIo.writeSync(handle.fd, '1');
        fileIo.closeSync(handle);
      }
    } catch (e) {
      console.info(`[mink-app] python runtime prepare failed: ${(e as BusinessError).message}`);
    }

    // C 扩展：应用安装后的 lib 目录（真实路径，Python 可直接 import）。
    return [
      `${runtime}/python312.zip`,
      `${runtime}/site-packages.zip`,
      `${runtime}/extras`,
      `${runtime}/xlsxwriter.zip`,
      '/data/storage/el1/bundle/libs/arm64'
    ].join(':');
  }

  /**
   * 播种/更新设备说明：`<home>/.mink/AGENTS.md` 里的 `mink:device-env` 标记块。
   *
   * mink 把这份文件作为**全局指令**注入系统提示，与工作区自己的 `AGENTS.md`
   * 并列（两份都进 `<instruction-files>`，互不覆盖）。设备能力会随版本变化，
   * 所以不能"只在缺失时写"，只替换标记块、块外的用户指令原样保留：
   *
   * - 文件不存在 → 整份写入
   * - 有标记块 → 只换块内内容
   * - 是上一版的中文说明（无标记）→ 备份 `.bak` 后整份替换
   * - 用户自己写的 → 末尾追加标记块，原文不动
   */
  private seedInstructions(home: string): void {
    const dir = `${home}/.mink`;
    const target = `${dir}/AGENTS.md`;
    const begin = '<!-- mink:device-env:begin -->';
    const end = '<!-- mink:device-env:end -->';
    try {
      const data = getContext(this).resourceManager.getRawFileContentSync('AGENTS.md');
      const seed = util.TextDecoder.create('utf-8')
        .decodeToString(new Uint8Array(data.buffer as ArrayBuffer));
      // `mkdirSync(…, true)` 在目录已存在时仍会抛 File exists，必须先判存在。
      if (!fileIo.accessSync(dir)) {
        fileIo.mkdirSync(dir, true);
      }
      const write = (text: string): void => {
        const file = fileIo.openSync(
          target,
          fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC
        );
        fileIo.writeSync(file.fd, text);
        fileIo.closeSync(file);
      };
      if (!fileIo.accessSync(target)) {
        write(seed);
        return;
      }
      const current = fileIo.readTextSync(target);
      const head = current.indexOf(begin);
      const tail = current.indexOf(end);
      if (head >= 0 && tail > head) {
        const next = `${current.slice(0, head)}${seed}${current.slice(tail + end.length)}`;
        if (next !== current) {
          write(next);
        }
        return;
      }
      // 上一版播种的中文说明：整份是我们的，备份后替换。
      if (current.trimStart().startsWith('# 设备环境')) {
        fileIo.copyFileSync(target, `${target}.bak`);
        write(seed);
        return;
      }
      // 用户自己的 AGENTS.md：只在末尾追加我们的块。
      write(`${current.trimEnd()}\n\n${seed}`);
    } catch (e) {
      console.info(`[mink-app] seed AGENTS.md failed: ${(e as BusinessError).message}`);
    }
  }

  private async boot(): Promise<void> {
    const home = getContext(this).filesDir;
    const workspace = `${home}/workspace`;
    try {
      if (!fileIo.accessSync(workspace)) {
        fileIo.mkdirSync(workspace, true);
      }
      this.seedInstructions(home);

      // 原生 CPython：解释器随包（libpython3.12.so），运行时全套（标准库 /
      // 三方包 / C 扩展）释放到沙箱后作为 PYTHONPATH 交给 Rust 侧。
      const stdlib = await this.ensurePythonRuntime(home);

      // IEC 执行核：整套初始化（fake root 目录、launcher、toybox applet
      // 枚举、/bin/sh 包装器）由搬来的 IecRuntime 完成，与参考项目一致。
      let iecReady: string | undefined = undefined;
      try {
        const context = getContext(this) as common.UIAbilityContext;
        const iecErr: string = await IecRuntime.ensure(context);
        if (iecErr === '') {
          iecReady = '/data/storage/el2/base/files/iec-exec.sock';
          console.info('[mink-app] IEC runtime ready');
        } else {
          console.info(`[mink-app] IEC runtime failed: ${iecErr}`);
        }
      } catch (e) {
        console.info(`[mink-app] IEC ensure threw: ${(e as BusinessError).message}`);
      }

      // d.ts 声明的是 `string | null`：显式归一，避免 ArkTS 严格模式下的
      // `undefined` 不兼容。
      mink.init(home, 'deepseek-v4-flash', 2, stdlib ?? null, iecReady ?? null);

      if (stdlib !== undefined) {
        try {
          console.info(`[mink-app] native python: ${mink.probeNativePython(stdlib)}`);
        } catch (e) {
          console.info(`[mink-app] native python failed: ${(e as BusinessError).message}`);
        }
      }

      const port = mink.startServer();
      this.url = `http://127.0.0.1:${port}/`;
      // 原生页面通过 loopback HTTP 调会话 API（与 Web 工作台同一套），
      // 端口放 AppStorage 里共享，省得每个页面都从 URL 里解析。
      AppStorage.setOrCreate('minkPort', port);
      console.info(`[mink-app] web ui at ${this.url}, python=${stdlib !== undefined}`);
    } catch (e) {
      this.error = (e as BusinessError).message;
      console.info(`[mink-app] boot failed: ${this.error}`);
    }
  }

  /**
   * 从原生页面返回：原生页面改过会话数据时通知 Web 重新拉列表。
   *
   * 只派发事件、不整页重载 —— Web 侧的 `useSessionCatalog` 监听
   * `mink:sessions-changed` 后重取 `/api/sessions`，滚动位置与 SSE 都保留。
   */
  onPageShow(): void {
    if (this.workspaceChanged !== 0) {
      this.workspaceChanged = 0;
      // 冷启动进 Index 时 `boot()` 还没跑完（url 为空）：新工作区已被 boot()
      // 读取，这里再调 restartServer 只会抛 "runtime not initialised"。
      if (this.url !== '') {
        this.applyWorkspaceChange();
      }
    }
    if (this.sessionsChanged === 0) {
      return;
    }
    this.sessionsChanged = 0;
    if (this.url === '') {
      return;
    }
    this.controller
      .runJavaScript("window.dispatchEvent(new Event('mink:sessions-changed'))")
      .catch((err: BusinessError) => {
        console.info(`[mink-app] notify sessions changed failed: ${err.message}`);
      });
  }

  /**
   * 分享保存后把某个目录设成了默认工作区：重建 Registry（`restartServer`
   * 会重新读 `app-settings.json`），再让 Web 页面按新端口重载。
   *
   * 会话会在重建时关闭 —— 这发生在刚分享完、尚未开工的时候。
   */
  private applyWorkspaceChange(): void {
    try {
      const port = mink.restartServer();
      if (port <= 0) {
        return;
      }
      AppStorage.setOrCreate('minkPort', port);
      const next = `http://127.0.0.1:${port}/`;
      if (next === this.url) {
        this.controller.refresh();
        return;
      }
      this.url = next;
    } catch (e) {
      console.info(`[mink-app] apply workspace change failed: ${(e as BusinessError).message}`);
    }
  }

  /** 系统返回键：先让 WebView 回退历史，退不动才交给系统。 */
  onBackPress(): boolean {
    if (this.url === '') return false;
    // accessBackward 只查询不动作：只 return 它会把返回键吃掉却什么都不做，
    // 表现为“按了没反应”。有历史才回退并消费事件。
    if (this.controller.accessBackward()) {
      this.controller.backward();
      return true;
    }
    // Web 没有历史时，把返回交给 Web：先关弹层，无弹层再由 Web 调用 closeApp。
    this.controller.runJavaScript("window.dispatchEvent(new Event('mink-back'))");
    return true;
  }

  build() {
    Stack({ alignContent: Alignment.Top }) {
      if (this.url !== '') {
        // React 前端需要 localStorage / IndexedDB 才能持久化 UI 状态。
        Web({ src: this.url, controller: this.controller })
          .domStorageAccess(true)
          .databaseAccess(true)
          .javaScriptAccess(true)
          // 把应用设置/文件浏览入口交给 web 设置页与侧边栏渲染，
          // 桌面端没有这个对象，对应入口自然不出现。
          .javaScriptProxy({
            object: NATIVE_BRIDGE,
            name: 'minkNative',
            methodList: [
              'getWorkspaceRoot', 'openWorkspaceRoot', 'openWorkspaceFiles',
              'closeApp', 'setThemeMode', 'openFile', 'shareFile',
            ],
            controller: this.controller,
          })
          .width('100%')
          .height('100%')
      } else {
        Column({ space: 8 }) {
          LoadingProgress().width(48).height(48)
          Text(this.error === '' ? 'starting mink…' : `start failed: ${this.error}`)
            .fontSize(14)
            .textAlign(TextAlign.Center)
            .padding(24)
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
      }
    }
    .width('100%')
    .height('100%')
  }
}
