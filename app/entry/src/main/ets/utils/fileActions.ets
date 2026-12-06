/**
 * 文件动作：把文件交给系统应用打开 / 分享。
 *
 * 原生文件管理器与 Web 桥（`minkNative.openFile` / `shareFile`）共用这里，
 * 免得两处各写一份 Want。
 *
 * 打开/分享都**不传 `type`**：鸿蒙文档里该字段可选，缺省时系统按 uri 的后缀名
 * 匹配；传笼统的 `general.file` 反而会把只注册具体类型的应用（如 WPS 之于
 * docx）过滤掉。
 */
import { common, Want } from '@kit.AbilityKit';
import { fileUri } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { isProtected, normalizePath } from './protectedPaths';

/**
 * 把外部传入的路径解析成沙箱内的绝对路径。
 *
 * Web 侧可能给绝对路径也可能给工作区相对路径；只接受 `<filesDir>/` 之内的
 * 文件——页面不该拿到"打开/分享任意沙盒文件"的能力。越界返回 `undefined`。
 */
export function sandboxPath(filesDir: string, raw: string): string | undefined {
  const trimmed = raw.trim();
  if (trimmed === '') {
    return undefined;
  }
  const root = normalizePath(filesDir);
  const target = trimmed.startsWith('/')
    ? normalizePath(trimmed)
    : normalizePath(`${root}/${trimmed}`);
  if (target === root || !target.startsWith(`${root}/`)) {
    return undefined;
  }
  // 运行时目录（home/.mink/python-runtime/…）也不给：`home/.minkrc` 里有明文
  // api_key，放行等于让页面把密钥分享出去。
  if (isProtected(target, root)) {
    return undefined;
  }
  return target;
}

/** 用系统应用打开（预览）。返回是否已经发起。 */
export function openWithSystem(context: common.UIAbilityContext, path: string): boolean {
  const want: Want = {
    action: 'ohos.want.action.viewData',
    uri: fileUri.getUriFromPath(path),
    flags: 0x00000001, // FLAG_AUTH_READ_URI_PERMISSION
  };
  try {
    context.startAbility(want).catch((error: BusinessError) => {
      console.info(`[mink-app] open failed: ${error.message}`);
    });
    return true;
  } catch (error) {
    console.info(`[mink-app] open threw: ${(error as BusinessError).message}`);
    return false;
  }
}

/** 走系统分享面板转发到其他应用。返回是否已经发起。 */
export function sharePath(context: common.UIAbilityContext, path: string): boolean {
  const want: Want = {
    action: 'ohos.want.action.sendData',
    uri: fileUri.getUriFromPath(path),
    flags: 0x00000001,
  };
  try {
    context.startAbility(want).catch((error: BusinessError) => {
      console.info(`[mink-app] share failed: ${error.message}`);
    });
    return true;
  } catch (error) {
    console.info(`[mink-app] share threw: ${(error as BusinessError).message}`);
    return false;
  }
}

/**
 * 打开导出的文件，没有应用承接时退回分享面板。
 *
 * 导出必须有**可见**结果：文件落在应用沙箱 `downloads/`，用户用文件管理器
 * 找不到它。所以下载完成后直接把文件交给系统（html 通常由浏览器渲染）；
 * `startAbility` 没人接时退到分享面板，至少能把它发出去。
 *
 * 这里等 promise 而不是像 `openWithSystem` 那样只报「已发起」：导出场景下
 * “以为打开了实际什么都没发生”就是原来的 bug。
 */
export function revealExport(context: common.UIAbilityContext, path: string): void {
  const want: Want = {
    action: 'ohos.want.action.viewData',
    uri: fileUri.getUriFromPath(path),
    flags: 0x00000001, // FLAG_AUTH_READ_URI_PERMISSION
  };
  try {
    context.startAbility(want).catch((error: BusinessError) => {
      console.info(`[mink-app] export open failed: ${error.message}; falling back to share`);
      sharePath(context, path);
    });
  } catch (error) {
    console.info(`[mink-app] export open threw: ${(error as BusinessError).message}`);
    sharePath(context, path);
  }
}
