/**
 * 应用运行时目录的保护判定（文件管理器与删除操作共用同一份规则）。
 *
 * 文件管理器能浏览到沙箱外的任意路径（系统选择器、`↑` 爬到 `/`、以及 Web
 * 传进来的 `params.path`），所以"列表里看不见"不能当成保护手段 —— 判定必须
 * 落在规范化后的路径上。
 *
 * `fileIo` 没有 `realpath`，因此无法解析符号链接：目录列表统一用 `lstatSync`
 * 识别链接、不给"进入"，从源头上避免"链接指向受保护目录、前缀判定被绕过"。
 */

/** 规范化：折叠 `//`、解析 `.` 与 `..`、去掉尾斜杠（保留根 `/`）。 */
export function normalizePath(path: string): string {
  const absolute = path.startsWith('/');
  const parts: string[] = [];
  for (const segment of path.split('/')) {
    if (segment === '' || segment === '.') {
      continue;
    }
    if (segment === '..') {
      if (parts.length > 0 && parts[parts.length - 1] !== '..') {
        parts.pop();
      } else if (!absolute) {
        parts.push('..');
      }
      continue;
    }
    parts.push(segment);
  }
  return `${absolute ? '/' : ''}${parts.join('/')}`;
}

/**
 * 受保护前缀（均已规范化）。
 *
 * 注意这是**两棵**树：`.mink` 在 Registry home（`filesDir`）下，`.minkrc`
 * 在 `MINK_HOME`（`filesDir/home`）下，两者都要保护。
 */
export function protectedPrefixes(filesDir: string): string[] {
  const root = normalizePath(filesDir);
  return [
    // MINK_HOME：.minkrc / app-settings.json / mcp.json（用户数据，不可重建）
    `${root}/home`,
    // Registry home：projects（全部对话）/ AGENTS.md
    `${root}/.mink`,
    // Python 运行时与字体（重启可重建，但不该从文件页动）
    `${root}/python-runtime`,
    // IEC sysroot：bin/ usr/ npm/ launcher / socket（重启可重建）
    '/data/storage/el2/base/files',
  ];
}

/** 是否落在受保护目录内（含目录本身）。 */
export function isProtected(path: string, filesDir: string): boolean {
  const target = normalizePath(path);
  return protectedPrefixes(filesDir).some(
    (prefix: string) => target === prefix || target.startsWith(`${prefix}/`),
  );
}

/** 可删除：位于应用沙箱内，且不是受保护目录。 */
export function canDelete(path: string, filesDir: string): boolean {
  const root = normalizePath(filesDir);
  const target = normalizePath(path);
  if (!target.startsWith(`${root}/`)) {
    return false;
  }
  return !isProtected(target, root);
}
