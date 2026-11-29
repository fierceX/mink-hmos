import { common } from '@kit.AbilityKit';
import mink from 'libmink_mobile.so';
import { IecRuntime } from '../service/IecRuntime';
import { fileIo } from '@kit.CoreFileKit';
import { BusinessError, zlib } from '@kit.BasicServicesKit';
import { webview } from '@kit.ArkWeb';
import router from '@ohos.router';
import { abilityAccessCtrl, bundleManager, Permissions } from '@kit.AbilityKit';
import { appSettingsPath, loadAppSettings } from './AppSettings';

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
    return configured ?? `${home}/workspace`;
  }

  /** 打开原生「工作区根目录」选择页（设置里的入口）。 */
  openWorkspaceRoot(): void {
    router.pushUrl({ url: 'pages/AppSettings' }).catch((err: BusinessError) => {
      console.info(`[mink-app] open settings failed: ${err.message}`);
    });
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
  private controller: webview.WebviewController = new webview.WebviewController();

  aboutToAppear(): void {
    // 让首帧先渲染：解压与 init/startServer 都是同步或长耗时操作。
    setTimeout(() => {
      void this.boot();
    }, 200);
  }

  /**
   * 随包配置写到**用户级**位置（`<filesDir>/home/.minkrc`），而不是工作区。
   *
   * 桌面端 `load_user_layer` 读 `$MINK_HOME/.minkrc`；手机端由 Rust 侧把
   * `MINK_HOME` 指到这个目录。这样新建的工作区不需要自带一份配置，
   * api_key / base_url 自动继承；工作区自己的 `.minkrc` 仍可覆盖单项。
   */
  private importBundledConfig(home: string): void {
    try {
      const configHome = `${home}/home`;
      if (!fileIo.accessSync(configHome)) {
        fileIo.mkdirSync(configHome, true);
      }
      const target = `${configHome}/.minkrc`;
      // 只做首次播种：用户改过（或 Web 设置页写过）的配置不能被每次启动
      // 覆盖掉，否则 api_key / 端点会被随包模板还原。
      if (fileIo.accessSync(target)) {
        return;
      }
      const data = getContext(this).resourceManager.getRawFileContentSync('minkrc');
      const file = fileIo.openSync(
        target,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC
      );
      fileIo.writeSync(file.fd, data.buffer as ArrayBuffer);
      fileIo.closeSync(file);
    } catch (e) {
      console.info(`[mink-app] config import skipped: ${(e as BusinessError).message}`);
    }
  }



  /**
   * 把随包的 Python 运行时释放到沙箱，返回 `PYTHONPATH`。
   *
   * - 标准库 / 三方纯 Python 包 / XlsxWriter 是 zip：zipimport 能直接用，复制即可。
   * - `extras.zip` 必须解压成目录：numpy/pandas/docx 的数据文件靠
   *   `os.path` 定位，zip 内路径一律 False。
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
   * 申请下载目录读写权限，并探测该目录是否真的可写。
   *
   * 手机端没有方便的文件管理器，把工作区放到公共下载目录后，用户能在系统
   * 文件应用里直接看到并往进放素材。受限权限：用户拒绝时安静降级，沙箱内
   * 工作区仍然可用。
   */
  private async ensureDownloadWorkspace(): Promise<void> {
    const permission: Permissions = 'ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY';
    try {
      const context = getContext(this) as common.UIAbilityContext;
      const token = abilityAccessCtrl.createAtManager();
      const status = await token.requestPermissionsFromUser(context, [permission]);
      const granted = status.authResults.length > 0 && status.authResults[0] === 0;
      if (!granted) {
        console.info('[mink-app] download dir permission denied; keeping sandbox workspace');
        return;
      }
      const dir = `${(context.applicationInfo as bundleManager.ApplicationInfo).name}`;
      // 公开下载目录的固定挂载点；真正的可写探测比版本判断可靠。
      const download = '/storage/Users/currentUser/Download';
      try {
        const probe = `${download}/.mink-probe`;
        const f = fileIo.openSync(
          probe,
          fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC
        );
        fileIo.writeSync(f.fd, 'ok');
        fileIo.closeSync(f);
        fileIo.unlinkSync(probe);
        console.info(`[mink-app] download workspace writable: ${download} (${dir})`);
      } catch (e) {
        console.info(`[mink-app] download dir not writable: ${(e as BusinessError).message}`);
      }
    } catch (e) {
      console.info(`[mink-app] permission request failed: ${(e as BusinessError).message}`);
    }
  }

  private async boot(): Promise<void> {
    const home = getContext(this).filesDir;
    const workspace = `${home}/workspace`;
    try {
      if (!fileIo.accessSync(workspace)) {
        fileIo.mkdirSync(workspace, true);
      }
      this.importBundledConfig(home);

      // 下载目录工作区：受限权限，用户拒绝时静默降级（沙箱内工作区仍可用）。
      void this.ensureDownloadWorkspace();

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
      console.info(`[mink-app] web ui at ${this.url}, python=${stdlib !== undefined}`);
    } catch (e) {
      this.error = (e as BusinessError).message;
      console.info(`[mink-app] boot failed: ${this.error}`);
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
    return false;
  }

  build() {
    Stack() {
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
            methodList: ['getWorkspaceRoot', 'openWorkspaceRoot', 'openWorkspaceFiles'],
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
