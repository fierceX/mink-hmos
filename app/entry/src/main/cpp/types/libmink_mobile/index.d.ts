/**
 * 嵌入式 mink 运行时的 NAPI 表面。
 *
 * 会话操作一律走 loopback HTTP（Web 工作台与 ArkTS 用的是同一套 API），
 * 这里只保留启动与自检所需的入口。
 */
export const init: (
  home: string,
  model: string,
  maxRunning: number,
  pythonStdlibZip: string | null,
  iecSocket: string | null,
  deviceName?: string | null,
) => void;

export const startServer: () => number;
export const probeNativePython: (stdlibZip: string) => string;
/** 是否有会话正在执行一轮；切后台时据此决定是否申请长时任务。 */
export const hasRunningSessions: () => boolean;
/** 返回当前正在执行一轮的会话 ID 列表，供切后台初始化通知基线。 */
export const runningSessionIds: () => string[];
export const version: () => string;
/** 校验 `.minkrc` 文本；空串表示通过，否则为解析错误。 */
export const validateConfig: (text: string) => string;
/** 重启 loopback 服务（重新读取配置），返回端口（保持不变）。 */
export const restartServer: () => number;
/** 热重载用户配置；只影响之后新建的会话。 */
export const reloadConfig: () => void;
