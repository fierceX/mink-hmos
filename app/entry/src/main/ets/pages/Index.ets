import { common, ConfigurationConstant, Want } from '@kit.AbilityKit';
import { bundleManager } from '@kit.AbilityKit';
import { display } from '@kit.ArkUI';
import { OnLoadInterceptEvent, promptAction, window } from '@kit.ArkUI';
import { util } from '@kit.ArkTS';
import { systemShare } from '@kit.ShareKit';
import mink from 'libmink_mobile.so';
import { IecRuntime } from '../service/IecRuntime';
import { fileIo } from '@kit.CoreFileKit';
import { BusinessError, deviceInfo, zlib } from '@kit.BasicServicesKit';
import { scanBarcode, scanCore } from '@kit.ScanKit';
import { webview } from '@kit.ArkWeb';
import router from '@ohos.router';
import { appSettingsPath, loadAppSettings } from './AppSettings';
import { openWithSystem, revealExport, sandboxPath, sharePath } from '../utils/fileActions';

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
   * Web 的主题选择同步给原生：整应用切换色彩模式，原生页面的
   * `$r('sys.color…')` 资源随之变成深/浅色系。
   *
   * 接受两种形态：
   * - 旧前端（v0.13.0 及更早）传**已解析的明暗** boolean —— 只能钉死色系；
   * - 新前端传**原始偏好** `'system' | 'light' | 'dark'` —— `system` 时保持
   *   `COLOR_MODE_NOT_SET`（跟随系统）。
   *
   * 为什么要区分：WebView 的 `prefers-color-scheme` 跟随系统（`darkMode(Auto)`），
   * 一旦原生按解析结果钉死色系，系统后续切换就再也传不进来 —— 表现就是
   * “有深浅色但不跟随系统”。
   */
  setThemeMode(mode: boolean | string): void {
    const follow = mode === 'system';
    const dark = mode === true || mode === 'dark';
    AppStorage.setOrCreate('minkDark', dark);
    try {
      const context = getContext(this) as common.UIAbilityContext;
      context.getApplicationContext().setColorMode(
        follow
          ? ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET
          : (dark
            ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK
            : ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT),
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

  /**
   * 把一段纯文本交给系统分享面板（备忘录 / 微信 …），省掉“复制 → 切 App → 粘贴”。
   *
   * 零权限：分享面板由系统拉起，不需要声明任何权限。分享数据走 IPC 有 200 KB
   * 上限，所以超长回复直接返回 false，由 web 侧回退到复制。
   */
  shareText(text: string): boolean {
    if (text === '' || text.length > 60000) {
      console.info(`[mink-app] shareText rejected: length=${text.length}`);
      return false;
    }
    try {
      const record: systemShare.SharedRecord = { utd: 'general.plain-text', content: text };
      const controller = new systemShare.ShareController(new systemShare.SharedData(record));
      controller.show(getContext(this) as common.UIAbilityContext, {
        previewMode: systemShare.SharePreviewMode.DETAIL,
        selectionMode: systemShare.SelectionMode.SINGLE,
      }).catch((error: BusinessError) => {
        console.info(`[mink-app] shareText failed: ${error.message}`);
      });
      return true;
    } catch (e) {
      console.info(`[mink-app] shareText threw: ${(e as BusinessError).message}`);
      return false;
    }
  }

  /**
   * 运行期防熄屏：web 侧按“有没有运行中会话”驱动。
   *
   * 开关在原生设置页（默认关）；页面不可见时一律释放，所以 web 侧不配对调
   * `false` 也不会把常亮留在后台。
   */
  setKeepScreenOn(on: boolean): void {
    keepScreenOnWanted = on;
    syncKeepScreenOn(getContext(this) as common.UIAbilityContext, true);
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

  /**
   * 把外链交给系统浏览器。
   *
   * ArkWeb 没开 `onWindowNew`，`target="_blank"` / `window.open` 会被静默吞掉，
   * 所以会话里的外链必须由宿主拉起。只收 `http` / `https`：其余（`file:`、
   * `javascript:`、`data:` …）一律返回 false，web 侧据此回退到 `window.open`。
   */
  openUrl(url: string): boolean {
    const trimmed = url.trim();
    if (!/^https?:\/\//i.test(trimmed)) {
      console.info(`[mink-app] openUrl rejected: ${url}`);
      return false;
    }
    const want: Want = {
      action: 'ohos.want.action.viewData',
      uri: trimmed,
    };
    try {
      (getContext(this) as common.UIAbilityContext).startAbility(want).catch(
        (error: BusinessError) => {
          console.info(`[mink-app] openUrl failed: ${error.message}`);
        },
      );
      return true;
    } catch (e) {
      console.info(`[mink-app] openUrl threw: ${(e as BusinessError).message}`);
      return false;
    }
  }

  /**
   * 宿主能不能接住下载（轨迹的「导出 HTML」）。
   *
   * web 侧用它做能力门控：没有下载委托时 ArkWeb 会把点击静默吞掉，按钮不该
   * 出现。`Index` 注册成功后才置位。
   */
  canDownload(): boolean {
    return downloadDelegateReady;
  }

  /**
   * 启动系统 Scan Kit 扫码界面读取 `mink-pair-v2` 邀请二维码。
   *
   * ArkWeb 的 asyncMethodList 不会等待异步方法返回的 Promise（实测 JS 立即
   * 拿到空结果，扫码完成后的值再无人接收），因此这里改为同步启动 + 由页面
   * 轮询 `takeScanResult()` 取结果。
   */
  scanQrCode(): boolean {
    if (this.scanPending && Date.now() - this.scanStartedAt < MinkBridge.SCAN_LOCK_TIMEOUT_MS) {
      return false;
    }
    this.scanSeq += 1;
    const seq = this.scanSeq;
    this.scanPending = true;
    this.scanStartedAt = Date.now();
    this.scanValue = '';
    try {
      const options: scanBarcode.ScanOptions = {
        scanTypes: [scanCore.ScanType.QR_CODE],
        enableMultiMode: false,
        enableAlbum: true,
      };
      scanBarcode.startScanForResult(getContext(this) as common.UIAbilityContext, options)
        .then((result: scanBarcode.ScanResult): void => {
          if (seq !== this.scanSeq) {
            return;
          }
          this.scanValue = result.originalValue ?? '';
          this.scanPending = false;
        })
        .catch((error: BusinessError): void => {
          if (seq !== this.scanSeq) {
            return;
          }
          this.scanPending = false;
          this.scanValue = '';
          console.info(`[mink-app] scanQrCode failed: ${error.code} ${error.message}`);
        });
      return true;
    } catch (e) {
      const err = e as BusinessError;
      this.scanPending = false;
      this.scanValue = '';
      console.info(`[mink-app] scanQrCode threw: ${err.message}`);
      return false;
    }
  }

  /** 读取扫码状态：`pending` / `ok:<内容>` / `empty`（已取消或失败）。 */
  takeScanResult(): string {
    if (this.scanPending && Date.now() - this.scanStartedAt < MinkBridge.SCAN_LOCK_TIMEOUT_MS) {
      return 'pending';
    }
    if (this.scanPending) {
      this.scanPending = false;
      this.scanStartedAt = 0;
    }
    if (this.scanValue !== '') {
      const value = this.scanValue;
      this.scanValue = '';
      return `ok:${value}`;
    }
    return 'empty';
  }

  /** 页面销毁时复位扫码状态，防止回调丢失导致后续无法再次扫码。 */
  resetScanState(): void {
    this.scanSeq += 1;
    this.scanPending = false;
    this.scanStartedAt = 0;
    this.scanValue = '';
  }

  private static readonly SCAN_LOCK_TIMEOUT_MS = 10 * 60_000;
  private scanPending = false;
  private scanStartedAt = 0;
  private scanSeq = 0;
  private scanValue = '';
}

/** 下载委托是否已注册；`MinkBridge.canDownload` 据此回答。 */
let downloadDelegateReady = false;

/**
 * `Content-Disposition` 给的文件名不能带路径：只留最后一段并去掉控制字符，
 * 免得一个构造出来的文件名把下载写到 `downloads/` 之外。
 */
function safeDownloadName(suggested: string): string {
  const base = suggested.split(/[\\/]/).pop() ?? '';
  const cleaned = base.replace(/[\u0000-\u001f]/g, '').trim();
  return cleaned === '' || cleaned === '.' || cleaned === '..' ? 'download' : cleaned;
}

const NATIVE_BRIDGE = new MinkBridge();

/** URL 是不是 http(s)；其余 scheme（`about:` / `blob:` / `data:` / `file:` …）不归外链守卫管。 */
function isHttpUrl(url: string): boolean {
  return /^https?:\/\//i.test(url.trim());
}

/**
 * 本机服务地址：只有这几个 host 的主帧导航才放行。
 *
 * 端口会变（首选 18765，被占时换），所以只比 host、不比端口。
 */
function isLoopbackUrl(url: string): boolean {
  const match = /^https?:\/\/(\[[0-9a-fA-F:]+\]|[^/?#:]+)(?::\d+)?(?:[/?#]|$)/i.exec(url.trim());
  if (match === null) {
    return false;
  }
  const host = match[1].toLowerCase();
  return host === '127.0.0.1' || host === 'localhost' || host === '[::1]';
}

/** 通知点击携带的会话定位参数（EntryAbility 写入 AppStorage）。 */
interface OpenSessionPayload {
  session?: string;
  project?: string;
}

/** web 侧想要的防熄屏状态（有运行中会话）。 */
let keepScreenOnWanted = false;

/**
 * 把防熄屏落到窗口上：开关关闭、web 没要求、或页面不可见时一律释放。
 *
 * 页面不可见时必须释放：常亮只对“看着它跑”有意义，放后台还常亮是纯耗电。
 */
function syncKeepScreenOn(context: common.UIAbilityContext, visible: boolean): void {
  const wanted = visible && keepScreenOnWanted
    && loadAppSettings(context.filesDir).keep_screen_on === true;
  try {
    window.getLastWindow(context).then((win: window.Window) => {
      win.setWindowKeepScreenOn(wanted).catch((error: BusinessError) => {
        console.info(`[mink-app] keep screen on failed: ${error.message}`);
      });
    }).catch((error: BusinessError) => {
      console.info(`[mink-app] get last window failed: ${error.message}`);
    });
  } catch (e) {
    console.info(`[mink-app] keep screen on threw: ${(e as BusinessError).message}`);
  }
}

@Entry
@Component
struct Index {
  /**
   * 解压标记的版本号：用应用自己的 `versionCode`，不再手写计数。
   *
   * 原先是一个手工递增的常量（投放一次改一次），实际只有本机反复装包时
   * 才会想起它，发版时反而容易忘。versionCode 每次发版必递增，用它既
   * 不用维护，又保证新包一定能覆盖设备上的旧解压目录。
   */
  /**
   * 递归删除一个目录。
   *
   * `zlib.decompressFile` 是**合并**语义：只覆盖同名文件，不会删掉新包里已经没有的
   * 旧文件。于是一个装过旧版本的设备，解压出来的可能是 3.9 和 3.11 两代 matplotlib
   * 混在一起的残缺包 —— 同一份 hap 在新机器上正常、在复用过的机器上崩。
   * 所以解压前先把目标目录清干净。
   */
  private static removeTree(path: string): void {
    let names: string[] = [];
    try {
      names = fileIo.listFileSync(path);
    } catch (e) {
      return;
    }
    for (const name of names) {
      const child = `${path}/${name}`;
      try {
        if (fileIo.statSync(child).isDirectory()) {
          Index.removeTree(child);
        } else {
          fileIo.unlinkSync(child);
        }
      } catch (e) {
        // 单个失败不影响其余。
      }
    }
    try {
      fileIo.rmdirSync(path);
    } catch (e) {
      // 非空或已不存在。
    }
  }

  private static unpackStamp(): string {
    let code = '0';
    try {
      const info = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      code = String(info.versionCode);
    } catch (e) {
      // 读不到就用固定值：宁可少一次重解，也不要因抛错阻断启动。
      code = '0';
    }
    // 只靠 versionCode 不够：改了 `extras.zip` 却忘了提版本号时，`.so` 会随包换掉、
    // 解压出来的 `.py` 还是旧的，症状是「同一个二进制 A 机器正常、B 机器崩」。
    // 把三个归档的字节数并进标记，归档一变就重解，不依赖人记得提版本号。
    const parts: string[] = [];
    for (const name of ['extras.zip', 'fonts.zip', 'site-packages.zip']) {
      try {
        const fd = getContext().resourceManager.getRawFdSync(name);
        parts.push(`${fd.length}`);
        getContext().resourceManager.closeRawFdSync(name);
      } catch (e) {
        parts.push('x');
      }
    }
    return `${code}-${parts.join('-')}`;
  }

  @State url: string = '';
  @State error: string = '';
  /** 一次性事件标志：原生页面改完会话数据（如删除对话）置 1，返回时通知 Web。 */
  @StorageLink('minkSessionsChanged') sessionsChanged: number = 0;
  /** 保存页切换了默认工作区：需要重建服务并重载页面。 */
  @StorageLink('minkWorkspaceChanged') workspaceChanged: number = 0;
  /** 桌面快捷方式带来的动作（`EntryAbility` 写入）；派发给 web 后清空。 */
  @StorageLink('minkLaunchAction') launchAction: string = '';
  /** 通知点击带来的会话定位（`EntryAbility` 写入）；本页消费后清空。 */
  @StorageLink('minkOpenSession') @Watch('consumeOpenSession') openSessionPayload: string = '';
  /** WebView 首次绘制完成后才揭开：之前用同色遮罩盖住白屏/半成品。 */
  @State revealed: boolean = false;
  /** 运行时准备只做一次（首屏绘制完成后开始）。 */
  private runtimesPrepared: boolean = false;
  private controller: webview.WebviewController = new webview.WebviewController();
  /** 下载委托：`Content-Disposition: attachment` 的响应（轨迹 HTML）由它承接。 */
  private downloadDelegate: webview.WebDownloadDelegate = new webview.WebDownloadDelegate();
  private downloadDelegateInstalled: boolean = false;
  /** 已开始的下载：guid → 目标绝对路径。完成时用它打开导出文件。 */
  private downloadTargets: Map<string, string> = new Map();
  /** boot() 未完成时先挂起的通知会话查询串（`session=…&project=…`）。 */
  private pendingOpenQuery: string = '';

  /**
   * 注册下载委托。
   *
   * 没有委托时 ArkWeb 会把下载点击静默吞掉，所以轨迹的「导出 HTML」在原生
   * 宿主里一直是隐藏的。落到 `<filesDir>/downloads`（不在受保护前缀里），
   * 用户可以从原生文件管理器再分享出去。
   *
   * `setDownloadDelegate` 要求 controller 已经绑定到 Web 组件，所以只能在
   * 页面加载之后调；重复注册无意义，只装一次。
   */
  private installDownloadDelegate(): void {
    if (this.downloadDelegateInstalled) {
      return;
    }
    try {
      this.downloadDelegate.onBeforeDownload((item: webview.WebDownloadItem) => {
        const dir = `${getContext(this).filesDir}/downloads`;
        try {
          if (!fileIo.accessSync(dir)) {
            fileIo.mkdirSync(dir, true);
          }
        } catch (e) {
          console.info(`[mink-app] download dir failed: ${(e as BusinessError).message}`);
          item.cancel();
          return;
        }
        const target = `${dir}/${safeDownloadName(item.getSuggestedFileName())}`;
        console.info(`[mink-app] download → ${target}`);
        this.downloadTargets.set(item.getGuid(), target);
        item.start(target);
      });
      // 下载**必须**有可见结果：文件落在应用沙箱，用户从文件管理器找不到它。
      // 所以完成后直接交给系统打开（通常是浏览器渲染这份自包含报告），
      // 并先给一条 toast 确认——否则就是“点了没反应”。
      this.downloadDelegate.onDownloadFinish((item: webview.WebDownloadItem) => {
        const target = this.downloadTargets.get(item.getGuid());
        this.downloadTargets.delete(item.getGuid());
        console.info(`[mink-app] download done: ${item.getSuggestedFileName()}`);
        if (target === undefined) {
          return;
        }
        promptAction.showToast({ message: `已导出：${safeDownloadName(item.getSuggestedFileName())}` });
        revealExport(getContext(this) as common.UIAbilityContext, target);
      });
      this.downloadDelegate.onDownloadFailed((item: webview.WebDownloadItem) => {
        this.downloadTargets.delete(item.getGuid());
        console.info(
          `[mink-app] download failed: ${item.getSuggestedFileName()} code=${item.getLastErrorCode()}`,
        );
        promptAction.showToast({
          message: `导出失败（${item.getLastErrorCode()}）`,
          duration: 3000,
        });
      });
      this.controller.setDownloadDelegate(this.downloadDelegate);
      this.downloadDelegateInstalled = true;
      downloadDelegateReady = true;
    } catch (e) {
      console.info(`[mink-app] download delegate failed: ${(e as BusinessError).message}`);
    }
  }

  aboutToAppear(): void {
    // 冷启动由通知拉起时，载荷在组件创建前已写入 AppStorage；@Watch 不会为
    // 初始值触发，先主动消费一次（boot() 尚未跑，会挂起到拼 URL）。
    this.consumeOpenSession();
    // 键盘避让保持系统默认（OFFSET：整页上移、WebView 尺寸不变、不重排）。
    // 不要改成 RESIZE：前端自己用 `visualViewport` 适配键盘（`useVisualViewport`
    // 发布 `--mk-viewport-height` / `--mk-viewport-top`），ArkUI 再压缩一次视口会
    // 叠成瞬时重排 —— 表现为键盘弹起时"移得太快 + 露出 WebView / 窗口的白底"。
    // 页面实例重建时 controller 是新的，委托还没装：先把能力位归零，
    // 否则 `canDownload()` 会误报 true（按钮可见、点了没反应），
    // 直到新的 `onPageEnd` 重新注册。
    downloadDelegateReady = false;
    // 首帧就要按真实尺寸排版：从 display 同步取屏幕宽度（vp ≈ CSS px），
    // 交给 `javaScriptOnDocumentStart` 在页面脚本之前注入。`window.innerWidth`
    // 在某些时机是 0 或旧值，会让手机上先按宽屏画一帧侧栏再收回（闪一下）。
    try {
      const screen = display.getDefaultDisplaySync();
      if (screen.densityPixels > 0) {
        AppStorage.setOrCreate('minkViewportWidth',
          Math.round(screen.width / screen.densityPixels));
      }
    } catch (e) {
      console.info(`[mink-app] viewport probe failed: ${(e as BusinessError).message}`);
    }
    // 让出首帧即可，不必硬等 200ms：`ensure*` 都是 await（不阻塞 UI 线程），
    // 真正同步的只有 init + startServer（实测 ~45ms）。
    setTimeout(() => {
      void this.boot();
    }, 0);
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
  /**
   * Python 的 `PYTHONPATH`：运行时 zip 列表 + 应用 lib 目录（C 扩展）。
   *
   * 启动时**不等**解压完成也要给 `init` 一个正确的值：路径是固定的，先登记
   * 好，解压由后台补；`init` 只是把它设成环境变量。
   */
  private pythonPath(home: string): string {
    const runtime = `${home}/python-runtime`;
    // 标准库不在 PYTHONPATH 里：它由 `python-stdlib.tar.gz` 解到 `<home>/python`，
    // 由 `PYTHONHOME`（`rust/src/lib.rs`）指向，与参考项目的布局一致。
    //
    // 与参考项目同构的分工：
    //   - 包本体（`.py` + 数据文件）在 `extras-N` 解压目录，**排在前面**
    //   - C 扩展（`.so`）在应用 lib 目录，**排在最后**
    //   - `sitecustomize.py`（也在 extras 里）负责把两半拼起来：它把 lib 目录追到
    //     `sys.path` 末尾，并在 `sys.meta_path` 末尾挂一个只找扩展模块的 finder。
    //     所以 `numpy.__init__` 来自 extras、`numpy._core._multiarray_umath` 来自 libs。
    //
    // lib 目录不能放前面：hvigor 打包时会把 `libs/` 里的 `.py` 删掉（实测 pandas
    // 在 hap 里是 45 个 `.so` / 0 个 `.py`），先命中它就会拿到只有 `.so` 的命名空间包。
    //
    // 同时它也不能放动态标准库扩展（`_ssl.cpython-312-*.so` 等）：那些链
    // `libpython3.12.so`，会在一个进程里载入第二份 CPython → SIGSEGV。新形态已把
    // 标准库扩展静态链进 `libpython.so`，所以这里只留第三方包的 `.so` 子树。
    // 不再挂 `${runtime}/extras`（无版本号的旧目录）：它一旦存在就永不被覆盖，
    // 里面的旧包（sympy/mpmath/networkx 等）会绕过裁切继续被 import 到。
    return [
      `${runtime}/extras`,
      `${runtime}/site-packages.zip`,
      `${runtime}/xlsxwriter.zip`,
      '/data/storage/el1/bundle/libs/arm64'
    ].join(':');
  }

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

    const copyRaw = (name: string, targetName?: string, force?: boolean): boolean => {
      const target = `${runtime}/${targetName ?? name}`;
      try {
        if (!force && fileIo.accessSync(target)) {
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
      // `site-packages.zip` 解到固定文件名。历史版本曾按 `EXTRAS_VERSION` 生成带后缀的
      // 副本，结果每次投放都留一份旧 zip 在设备上；改回固定名 + 强制覆盖。
      copyRaw('site-packages.zip', 'site-packages.zip', true);
      copyRaw('xlsxwriter.zip');
      // extras 解到固定目录 `extras/`；是否重解只看`.ready-<版本>`标记。
      // 之前用 `extras-N/` 版本化目录，每投一次包就在设备上多留一份完整副本
      // （单份 ~100 MB），实测装机后沙箱膨胀到数 GB——这就是换回固定名的原因。
      const extrasDir = `${runtime}/extras`;
      const extrasReady = `${extrasDir}/.ready-${Index.unpackStamp()}`;
      if (!fileIo.accessSync(extrasReady)) {
        if (copyRaw('extras.zip')) {
          // 先清干净：decompressFile 只覆盖同名文件，不会删旧包里的多余文件。
          Index.removeTree(extrasDir);
          try {
            fileIo.mkdirSync(extrasDir, true);
          } catch (e) {
            // 已存在。
          }
          console.info(`[mink-app] unpacking extras.zip (v${Index.unpackStamp()})`);
          await zlib.decompressFile(`${runtime}/extras.zip`, extrasDir);
          fileIo.unlinkSync(`${runtime}/extras.zip`);
          const handle = fileIo.openSync(extrasReady,
            fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
          fileIo.writeSync(handle.fd, '1');
          fileIo.closeSync(handle);
        }
      }
      // 字体：IEC 的 `typst` 命令与 Python 的 matplotlib/Pillow 共用同一份。
      // 位置固定为 `runtime/fonts/`（`guncat_fonts` 在 python312.zip 同级找它）。
      // 完成标记放在目录里：解压到一半被强停时目录已存在、字体却不全，
      // 只看目录会让一次失败永久生效。
      const fontsDir = `${runtime}/fonts`;
      const fontsReady = `${fontsDir}/.ready-${Index.unpackStamp()}`;
      if (!fileIo.accessSync(fontsReady)) {
        if (copyRaw('fonts.zip')) {
          Index.removeTree(fontsDir);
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
    return this.pythonPath(home);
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

      // 两个运行时路径都是**可推算的**，没必要等它们真正就绪才起服务：
      // 先用 init + startServer（~45ms 同步）把 WebView 挂上，Python 解压与
      // IEC launcher 铺路放到后台并行。`IecClient` 连接失败会自动重试，
      // `Python` 真要跑时运行时通常已经解好了。
      const stdlib = this.pythonPath(home);
      const iecSocket = '/data/storage/el2/base/files/iec-exec.sock';

      // launcher 指纹没命中（首装/刚更新）时，IEC 要重写 200+ 个 launcher 并
      // 枚举 toybox applet —— 这件事必须在安静窗口做：放到首屏之后会和
      // WebView 抢 CPU，枚举超时的结果是整轮会话都没有 `ls` 之类的基础命令。
      // 指纹命中时准备只剩探针 + 起服务（~65ms），延后到首屏之后。
      const warmRuntimes = IecRuntime.launchersCached();
      if (!warmRuntimes) {
        const context = getContext(this) as common.UIAbilityContext;
        const err: string = await IecRuntime.ensure(context);
        if (err !== '') {
          console.info(`[mink-app] IEC runtime unavailable: ${err}`);
        }
      }
      const deviceName = (deviceInfo.marketName || deviceInfo.productModel || '').trim();
      mink.init(home, 'deepseek-v4-flash', 2, stdlib, iecSocket, deviceName !== '' ? deviceName : null);
      const port = mink.startServer();

      let initial = `http://127.0.0.1:${port}/`;
      if (this.pendingOpenQuery !== '') {
        initial = `${initial}?${this.pendingOpenQuery}`;
        this.pendingOpenQuery = '';
      }
      this.url = initial;
      // 兜底：页面加载失败/回调不来时，别让遮罩一直盖着。
      setTimeout(() => { this.revealed = true; }, 5000);
      // 原生页面通过 loopback HTTP 调会话 API（与 Web 工作台同一套），
      // 端口放 AppStorage 里共享，省得每个页面都从 URL 里解析。
      AppStorage.setOrCreate('minkPort', port);
      console.info(`[mink-app] web ui at ${this.url}`);

    } catch (e) {
      this.error = (e as BusinessError).message;
      console.info(`[mink-app] boot failed: ${this.error}`);
    }
  }

  /**
   * 后台准备重资产：原生 CPython 运行时（首次安装要解 147MB）与 IEC 执行核
   * （launcher 指纹命中时只做探针 + 起服务）。失败只记日志，不影响 Web UI。
   */
  private async prepareRuntimes(home: string): Promise<void> {
    // 两者互不依赖：并行启动，免得某次升级重解 fonts.zip 时把 IEC 也拖住。
    await Promise.all([
      this.ensurePythonRuntime(home).then(
        (stdlib: string | undefined): void => {
          if (stdlib === undefined) {
            console.info('[mink-app] python runtime missing');
          }
        },
        (e: BusinessError): void => {
          console.info(`[mink-app] python prepare failed: ${e.message}`);
        },
      ),
      IecRuntime.ensure(getContext(this) as common.UIAbilityContext).then(
        (iecErr: string): void => {
          if (iecErr !== '') {
            console.info(`[mink-app] IEC runtime unavailable: ${iecErr}`);
          }
        },
        (e: BusinessError): void => {
          console.info(`[mink-app] iec prepare failed: ${e.message}`);
        },
      ),
    ]);
  }

  /** 页面实例销毁：模块级能力位不随实例消亡，离开时一并复位。 */
  aboutToDisappear(): void {
    downloadDelegateReady = false;
    NATIVE_BRIDGE.resetScanState();
    syncKeepScreenOn(getContext(this) as common.UIAbilityContext, false);
  }

  /** 页面不可见（切后台 / 被原生页盖住）：常亮立刻释放。 */
  onPageHide(): void {
    syncKeepScreenOn(getContext(this) as common.UIAbilityContext, false);
  }

  /**
   * 从原生页面返回：原生页面改过会话数据时通知 Web 重新拉列表。
   *
   * 只派发事件、不整页重载 —— Web 侧的 `useSessionCatalog` 监听
   * `mink:sessions-changed` 后重取 `/api/sessions`，滚动位置与 SSE 都保留。
   */
  onPageShow(): void {
    // 回到前台：按 web 当前想要的会话状态恢复常亮（开关仍由设置页管）。
    syncKeepScreenOn(getContext(this) as common.UIAbilityContext, true);
    // 热启动走快捷方式：页面已经加载过，直接派发。
    this.flushLaunchAction();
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
   * 消费通知点击带来的会话定位参数：冷启在 boot() 拼进初始 URL；页面已加载
   * 则直接 loadUrl 带参数重载，Web 按已有的 `?session&project` 恢复会话。
   */
  private consumeOpenSession(): void {
    const payload = this.openSessionPayload;
    if (payload === '') {
      return;
    }
    this.openSessionPayload = '';
    let parsed: OpenSessionPayload | null = null;
    try {
      parsed = JSON.parse(payload) as OpenSessionPayload;
    } catch (e) {
      return;
    }
    const session = parsed?.session ?? '';
    const project = parsed?.project ?? '';
    if (session === '' || project === '') {
      return;
    }
    const query = `session=${encodeURIComponent(session)}&project=${encodeURIComponent(project)}`;
    if (this.url === '') {
      this.pendingOpenQuery = query;
      return;
    }
    const base = this.url.split('?')[0];
    try {
      this.controller.loadUrl(`${base}?${query}`);
      console.info(`[mink-app] open session from notification: ${session}`);
    } catch (e) {
      console.info(`[mink-app] open session failed: ${(e as BusinessError).message}`);
    }
  }

  /**
   * 把原生侧收到的快捷方式动作派发给 web（派发后清空，避免重复触发）。
   *
   * 动作值在 `EntryAbility` 已经过白名单，这里拼进 JS 是安全的；冷启动时页面
   * 还没加载完，所以 `onPageEnd` 也要调一次。
   */
  private flushLaunchAction(): void {
    if (this.launchAction === '' || this.url === '') {
      return;
    }
    const action = this.launchAction;
    this.launchAction = '';
    this.controller
      .runJavaScript(`window.dispatchEvent(new CustomEvent('mink:action', { detail: '${action}' }))`)
      .catch((err: BusinessError) => {
        console.info(`[mink-app] dispatch launch action failed: ${err.message}`);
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

  /** 文档开始前注入的脚本：把原生测得的窗口宽度交给前端首帧排版。 */
  private static viewportScript(): ScriptItem[] {
    const width: number = AppStorage.get<number>('minkViewportWidth') ?? 0;
    // `scriptRules` 在这个 SDK 里是 URL 规则字符串数组，`*` 表示所有来源。
    const script: string = `window.__minkViewportWidth=${width};`;
    const item: ScriptItem = {
      script: script,
      scriptRules: ['*'],
    };
    return [item];
  }

  build() {
    Stack({ alignContent: Alignment.Top }) {
      if (this.url !== '') {
        // `Web` 的 `src` 只在创建时读取（状态变化不会触发导航），控制器也要
        // 等组件创建后才可用，所以只能等 url 就绪再创建（引擎本身已由
        // `EntryAbility.onCreate` 的 `initializeWebEngine()` 预热）。
        // React 前端需要 localStorage / IndexedDB 才能持久化 UI 状态。
        Web({ src: this.url, controller: this.controller })
          .onPageEnd(() => {
            // 下载委托要 controller 已绑定到 Web 组件才能装，所以放在这里。
            this.installDownloadDelegate();
            // 冷启动走快捷方式：页面加载完才能派发动作。
            this.flushLaunchAction();
            // 重资产放到首屏之后：IEC / Python 的准备都在 JS 主线程上，
            // 放在 WebView 创建前后会直接拖慢首屏。
            // `onPageEnd` 仍早于首次内容绘制：再让出 800ms，等首屏稳定后
            // 才铺 IEC / Python，避免和绘制抢主线程。
            if (!this.runtimesPrepared) {
              this.runtimesPrepared = true;
              setTimeout(() => {
                void this.prepareRuntimes(`${getContext(this).filesDir}`);
              }, 800);
            }
          })
          // 长按菜单兜底：部分机型的系统菜单只给“自动填充”，没有粘贴。
          // 缺标准 `PASTE` 条目时补一个；点击返回 false = 先跑自定义逻辑再走
          // 系统默认（标准 id 由系统执行），自己读剪贴板要 READ_PASTEBOARD，不申请。
          .editMenuOptions({
            onCreateMenu: (items: Array<TextMenuItem>): Array<TextMenuItem> => {
              if (items.some((item: TextMenuItem) => item.id.equals(TextMenuItemId.PASTE))) {
                return items;
              }
              const paste: TextMenuItem = { id: TextMenuItemId.PASTE, content: '粘贴' };
              return items.concat([paste]);
            },
            onMenuItemClick: (_item: TextMenuItem, _range: TextRange): boolean => false,
          })
          // 主帧导航守卫：会话里的普通外链不能把整个 WebView 顶掉成外部网页
          // （ArkWeb 没开 `onWindowNew`，`target="_blank"` 会被静默吞掉，
          // 裸的同 frame 导航又会把应用换成外部页面）。
          // 只拦「主帧 + http(s) + 非回环」：iframe、`about:blank`、`blob:`
          // （导出 HTML）、`data:`、`file:` 一律放行。
          .onLoadIntercept((event: OnLoadInterceptEvent): boolean => {
            const request = event.data;
            if (!request.isMainFrame()) {
              return false;
            }
            const url: string = request.getRequestUrl();
            if (!isHttpUrl(url) || isLoopbackUrl(url)) {
              return false;
            }
            console.info(`[mink-app] intercept main-frame external: ${url}`);
            NATIVE_BRIDGE.openUrl(url);
            return true;
          })
          .onFirstContentfulPaint(() => {
            // 必须等这个回调：首次绘制之前 WebView 的表面是空的（实测每轮
            // `first-paint` 与 `first-contentful-paint` 同值，加一个真实底色
            // 元素也不会提前；页面在画出内容前一个像素都不上屏），提前揭开
            // 就是一块空白，深色模式下就是白闪。
            this.revealed = true;
          })
          // 在任何页面脚本之前注入窗口宽度（vp ≈ CSS px）：前端首帧就按真实
          // 尺寸排版，不依赖 `window.innerWidth` 的可用时机。
          .javaScriptOnDocumentStart(Index.viewportScript())
          .domStorageAccess(true)
          .databaseAccess(true)
          .javaScriptAccess(true)
          // WebView 的深色模式跟随系统：默认是 Off，页面的 `prefers-color-scheme`
          // 恒为浅色，web 侧“跟随系统”就永远解析成浅色，再把原生钉死在浅色。
          .darkMode(WebDarkMode.Auto)
          // 把应用设置/文件浏览入口交给 web 设置页与侧边栏渲染，
          // 桌面端没有这个对象，对应入口自然不出现。
          .javaScriptProxy({
            object: NATIVE_BRIDGE,
            name: 'minkNative',
            methodList: [
              'getWorkspaceRoot', 'openWorkspaceRoot', 'openWorkspaceFiles',
              'closeApp', 'setThemeMode', 'openFile', 'shareFile', 'shareText',
              'openUrl', 'canDownload', 'setKeepScreenOn', 'scanQrCode', 'takeScanResult',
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
      // 遮罩必须是 Stack 的**最后一个**子组件：Stack 里后声明的盖住先声明的，
      // 放在 Web 之前它永远盖不住 Web（这层防白屏遮罩此前从未生效）。
      // 也只由 `onFirstContentfulPaint` 揭开：`onPageEnd` 早于首次绘制。
      if (this.url !== '' && !this.revealed) {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor($r('app.color.app_background'))
      }
    }
    .width('100%')
    .height('100%')
  }
}
