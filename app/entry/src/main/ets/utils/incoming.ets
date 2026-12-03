/**
 * 「分享到 Mink」的入站暂存。
 *
 * 其他应用分享过来的 URI 带一次性读权限，必须在 `onCreate` / `onNewWant` 里
 * **立刻**拷进应用缓存；用户随后在保存页选目录时，原始授权早就没了。
 *
 * 两份状态：
 * - 磁盘：`<cacheDir>/incoming/` 里的临时文件（冷启动时先清空）
 * - 内存：`AppStorage('minkIncoming')` 里的清单，供保存页读取
 */
import { common, Want, wantConstant } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';

/** 一个待保存的分享文件。 */
export interface IncomingFile {
  name: string;
  path: string;
}

/** AppStorage 里的键。 */
export const INCOMING_KEY = 'minkIncoming';

const INCOMING_DIR = 'incoming';

/** 读取待保存清单；没有就是空数组。 */
export function readIncoming(): IncomingFile[] {
  const value = AppStorage.get<IncomingFile[]>(INCOMING_KEY);
  return value ?? [];
}

/** 保存完成或用户取消后清空。 */
export function clearIncoming(): void {
  AppStorage.delete(INCOMING_KEY);
}

/**
 * 从 URI 里取文件名。
 *
 * 外部 URI 不可信：先剥掉查询串与锚点，再解码；解码后出现的 `/`、`\` 和
 * 上跳段一律压平，否则拼出来的目标路径可能越出 incoming 目录。
 */
function nameOf(uri: string): string {
  const path = uri.split('?')[0].split('#')[0];
  const raw = path.slice(path.lastIndexOf('/') + 1);
  let decoded = raw;
  try {
    decoded = decodeURIComponent(raw);
  } catch {
    decoded = raw;
  }
  const safe = decoded.replace(/[/\\]/g, '_').trim();
  if (safe === '' || safe === '.' || safe === '..') {
    return 'shared';
  }
  return safe;
}

/** 目录内重名时加 `-1`、`-2`…… */
function uniquePath(dir: string, name: string): string {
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

/**
 * 拷贝一个分享 URI。
 *
 * 先按路径拷贝（picker/分享给的是 `file://docs/...`，`fileIo` 多半能直接
 * 解析）；不行再用 fd 拷贝兜底。
 */
function copyInto(uri: string, dest: string): void {
  try {
    fileIo.copyFileSync(uri, dest);
    return;
  } catch (e) {
    console.info(`[mink-app] copyFileSync(uri) failed: ${(e as BusinessError).message}`);
  }
  const input = fileIo.openSync(uri, fileIo.OpenMode.READ_ONLY);
  try {
    const output = fileIo.openSync(
      dest,
      fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC
    );
    try {
      fileIo.copyFileSync(input.fd, output.fd);
    } finally {
      fileIo.closeSync(output);
    }
  } finally {
    fileIo.closeSync(input);
  }
}

/** 冷启动时清掉上一次的残留。 */
function resetIncomingDir(dir: string): void {
  try {
    if (!fileIo.accessSync(dir)) {
      fileIo.mkdirSync(dir);
      return;
    }
    for (const name of fileIo.listFileSync(dir)) {
      try {
        fileIo.unlinkSync(`${dir}/${name}`);
      } catch (e) {
        console.info(`[mink-app] clean incoming failed: ${(e as BusinessError).message}`);
      }
    }
  } catch (e) {
    console.info(`[mink-app] reset incoming dir failed: ${(e as BusinessError).message}`);
  }
}

/**
 * 处理一个可能携带文件的 Want：把 URI 拷进缓存并写进 `AppStorage`。
 * @returns 是否真的收到了文件
 */
export function stageIncoming(context: common.UIAbilityContext, want: Want, coldStart: boolean): boolean {
  const uris: string[] = [];
  if (typeof want.uri === 'string' && want.uri !== '') {
    uris.push(want.uri);
  }
  // 多文件走 `ability.params.stream`（数组），单文件才在 `uri` 上。
  const stream: Object | undefined = want.parameters?.[wantConstant.Params.PARAMS_STREAM];
  if (Array.isArray(stream)) {
    const list = stream as string[];
    for (const item of list) {
      if (item !== '') {
        uris.push(item);
      }
    }
  }
  if (uris.length === 0) {
    return false;
  }
  const dir = `${context.cacheDir}/${INCOMING_DIR}`;
  if (coldStart) {
    resetIncomingDir(dir);
  } else if (!fileIo.accessSync(dir)) {
    fileIo.mkdirSync(dir);
  }
  const files: IncomingFile[] = [];
  for (const uri of uris) {
    const target = uniquePath(dir, nameOf(uri));
    try {
      copyInto(uri, target);
      files.push({ name: target.slice(dir.length + 1), path: target });
    } catch (e) {
      console.info(`[mink-app] stage ${uri} failed: ${(e as BusinessError).message}`);
    }
  }
  if (files.length === 0) {
    return false;
  }
  AppStorage.setOrCreate<IncomingFile[]>(INCOMING_KEY, files);
  return true;
}
