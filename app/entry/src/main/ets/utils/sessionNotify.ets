/**
 * 手机端本地通知：后台会话完成 / 失败 / 中断 / 等待确认时发通知（可选顶部条幅）。
 *
 * 触发源：切后台时 `EntryAbility` 在本进程还有运行中会话的前提下启动本模块，
 * 轮询 loopback HTTP 的 `GET /api/sessions`（与 Web 工作台同一份数据），做基线
 * 快照后对比每个会话的状态变化；回前台 / 销毁时停止。不依赖 Web 页面里的 JS，
 * 避免 ArkWeb 在后台被冻结时漏通知。
 *
 * 条幅：`SlotType.SERVICE_INFORMATION` 默认 LEVEL_HIGH（通知中心 + 状态栏图标 +
 * 横幅 + 提示音）；关闭条幅开关走 `CONTENT_INFORMATION`（LEVEL_MIN，仅通知中心、
 * 静默）。条幅最终仍受系统「横幅通知」开关控制。
 */
import { http } from '@kit.NetworkKit';
import { notificationManager } from '@kit.NotificationKit';
import { common, wantAgent } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';

const BUNDLE = 'com.fiercex.mink';
/** 后台轮询间隔：够快看到完成瞬间，又不至于在长任务里频繁扫会话列表。 */
const POLL_MS = 3000;
/** `/api/sessions` 一次全量扫描，单次请求超时压短，避免拖住下一轮。 */
const READ_TIMEOUT_MS = 5000;
const DIAG_FILE = 'diag-notify';
const DIAG_MAX_BYTES = 256 * 1024;

/** `/api/sessions` 返回摘要里本模块用到的字段。 */
interface SessionSummary {
  id: string;
  project_key: string;
  title?: string;
  first_prompt?: string;
  /** free | active | running */
  status: string;
  pending_input_count?: number;
  updated_at?: string;
  last_final?: TurnFinal | null;
}

interface TurnFinal {
  turn_id?: string;
  outcome?: TurnOutcome | null;
}

interface TurnOutcome {
  turn_id?: string;
  status?: string;
  error?: string | null;
  text?: string;
}

interface ApiEnvelope {
  code: number;
  message: string;
  data: SessionSummary[];
}

export type NotifyKind = 'done' | 'failed' | 'interrupted' | 'needs_input';

/** 通知权限与系统横幅开关状态（设置页展示/引导用）。 */
export interface NotificationAvailability {
  /** 应用通知总开关是否被用户开启。 */
  enabled: boolean;
  /** 系统级「横幅通知」开关（API 26 可读）；未知时按开启处理。 */
  banner: boolean;
}

/** 把一段文本压实到单行并截断，避免超长回复把通知正文撑爆。 */
function compact(text: string, limit: number): string {
  const single = text.replace(/\s+/g, ' ').trim();
  if (single.length <= limit) {
    return single;
  }
  return `${single.slice(0, limit)}…`;
}

/** 通知标题：会话标题优先，其次首条用户输入，最后回落固定文案。 */
function sessionTitle(session: SessionSummary): string {
  const title = (session.title ?? '').trim();
  if (title !== '') {
    return compact(title, 40);
  }
  const prompt = (session.first_prompt ?? '').trim();
  if (prompt !== '') {
    return compact(prompt, 40);
  }
  return '新对话';
}

/** 通知正文文案。 */
function notificationBody(kind: NotifyKind, outcome: TurnOutcome | null): string {
  if (kind === 'needs_input') {
    return '需要你的确认';
  }
  if (kind === 'interrupted') {
    return '任务已中断';
  }
  if (kind === 'failed') {
    const error = (outcome?.error ?? '').trim();
    return error !== '' ? `执行失败：${compact(error, 80)}` : '执行失败';
  }
  const text = (outcome?.text ?? '').trim();
  return text !== '' ? `任务已完成：${compact(text, 80)}` : '任务已完成';
}

/** 按会话 id 派生稳定通知 id：同会话新事件覆盖旧通知，避免通知中心堆积。 */
function sessionNotificationId(id: string): number {
  let hash = 0;
  for (let i = 0; i < id.length; i += 1) {
    hash = (hash * 31 + id.charCodeAt(i)) | 0;
  }
  // 抬到 100000 以上：与应用的长时任务等系统通知 id 拉开距离。
  return ((hash >>> 0) % 100000) + 100000;
}

/** 应用通知权限是否已开启；查询失败按未开启处理，不发通知。 */
export async function notificationsAllowed(): Promise<boolean> {
  try {
    return await notificationManager.isNotificationEnabled();
  } catch (e) {
    console.error(`[mink-notify] isNotificationEnabled failed: ${(e as BusinessError).message}`);
    return false;
  }
}

/** 读取通知总开关与系统横幅开关状态。 */
export async function queryNotificationAvailability(): Promise<NotificationAvailability> {
  const enabled = await notificationsAllowed();
  let banner = enabled;
  try {
    const setting = await notificationManager.getNotificationSetting();
    if (typeof setting.bannerEnabled === 'boolean') {
      banner = setting.bannerEnabled;
    }
  } catch (e) {
    // API 26 才返回横幅开关；读不到时不阻断页面，按「开启」展示。
    console.error(`[mink-notify] getNotificationSetting failed: ${(e as BusinessError).message}`);
  }
  const result: NotificationAvailability = { enabled, banner };
  return result;
}

/**
 * 申请通知权限（系统弹窗）。已授权时直接返回 true；用户拒绝/异常返回 false。
 * 必须在 UIAbility 上下文的用户操作里调用。
 */
export async function requestNotificationPermission(context: common.UIAbilityContext): Promise<boolean> {
  try {
    if (await notificationManager.isNotificationEnabled()) {
      return true;
    }
    await notificationManager.requestEnableNotification(context);
    return await notificationManager.isNotificationEnabled();
  } catch (e) {
    console.error(`[mink-notify] requestEnableNotification failed: ${(e as BusinessError).message}`);
    return false;
  }
}

/** 打开系统通知设置半模态页，返回关闭后的最新状态。 */
export async function openSystemNotificationSettings(
  context: common.UIAbilityContext,
): Promise<NotificationAvailability> {
  try {
    const setting = await notificationManager.openNotificationSettingsWithResult(context);
    let enabled = await notificationsAllowed();
    let banner = enabled;
    if (typeof setting.bannerEnabled === 'boolean') {
      banner = setting.bannerEnabled;
    }
    const result: NotificationAvailability = { enabled, banner };
    return result;
  } catch (e) {
    console.error(`[mink-notify] openNotificationSettings failed: ${(e as BusinessError).message}`);
    return await queryNotificationAvailability();
  }
}

/**
 * 后台通知轮询器。每个 Ability 一个实例：切后台启动、回前台停止，
 * 状态保存在实例字段里，跨前后台周期重新取基线。
 */
export class SessionNotifier {
  private context: common.UIAbilityContext | null = null;
  private home: string = '';
  private timer: number = -1;
  private active: boolean = false;
  private busy: boolean = false;
  private generation: number = 0;
  private initialized: boolean = false;
  private banner: boolean = true;
  private runningBefore: Map<string, boolean> = new Map();
  private pendingBefore: Map<string, number> = new Map();
  private notified: Set<string> = new Set();

  /**
   * 切后台时调用。设置未开或通知未授权时静默跳过（不占后台资源）。
   */
  start(
    context: common.UIAbilityContext,
    enabled: boolean,
    banner: boolean,
    seededRunningIds: string[] = [],
  ): void {
    this.stop('restart');
    if (!enabled) {
      this.writeDiag(context, 'skip start: notify_on_finish=false');
      return;
    }
    let allowed = false;
    try {
      allowed = notificationManager.isNotificationEnabledSync();
    } catch (e) {
      allowed = false;
      this.writeDiag(context, `isNotificationEnabledSync failed: ${(e as BusinessError).message}`);
    }
    if (!allowed) {
      this.writeDiag(context, 'skip start: notification disabled');
      return;
    }
    this.context = context;
    this.home = context.filesDir;
    this.banner = banner;
    this.generation += 1;
    this.active = true;
    this.busy = false;
    this.initialized = false;
    this.runningBefore = new Map();
    for (const id of seededRunningIds) {
      if (id !== '') {
        this.runningBefore.set(id, true);
      }
    }
    this.pendingBefore = new Map();
    this.notified = new Set();
    this.writeDiag(context, `start banner=${this.banner} seededRunning=${this.runningBefore.size}`);
    this.schedule(0);
  }

  /** 回前台 / 销毁时调用。 */
  stop(reason: string): void {
    if (!this.active && this.timer < 0) {
      return;
    }
    const wasActive = this.active;
    this.active = false;
    this.generation += 1;
    if (this.timer >= 0) {
      clearTimeout(this.timer);
      this.timer = -1;
    }
    if (wasActive) {
      this.writeDiag(this.context, `stop (${reason})`);
    }
  }

  private schedule(delay: number): void {
    if (!this.active) {
      return;
    }
    this.timer = setTimeout(() => {
      this.timer = -1;
      void this.tick();
    }, delay);
  }

  private writeDiag(context: common.UIAbilityContext | null, detail: string): void {
    const home = context?.filesDir ?? this.home;
    if (home === '') {
      return;
    }
    try {
      const path = `${home}/${DIAG_FILE}`;
      let mode = fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.APPEND;
      if (fileIo.accessSync(path) && fileIo.statSync(path).size > DIAG_MAX_BYTES) {
        mode = fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC;
      }
      const file = fileIo.openSync(path, mode);
      try {
        fileIo.writeSync(file.fd, `${new Date().toISOString()} ${detail}\n`);
      } finally {
        fileIo.closeSync(file);
      }
    } catch (e) {
      // 诊断日志失败不影响通知主路径。
    }
  }

  private async tick(): Promise<void> {
    if (!this.active) {
      return;
    }
    const generation = this.generation;
    if (this.busy) {
      this.schedule(POLL_MS);
      return;
    }
    const port = AppStorage.get<number>('minkPort') ?? 0;
    if (port <= 0) {
      this.writeDiag(this.context, 'wait: minkPort not ready');
      this.schedule(POLL_MS);
      return;
    }
    this.busy = true;
    let sessions: SessionSummary[] = [];
    let ok = false;
    const client = http.createHttp();
    try {
      const response = await client.request(`http://127.0.0.1:${port}/api/sessions`, {
        method: http.RequestMethod.GET,
        connectTimeout: 3000,
        readTimeout: READ_TIMEOUT_MS,
        expectDataType: http.HttpDataType.STRING,
      });
      const body = JSON.parse(response.result as string) as ApiEnvelope;
      if (body.code === 200 && body.data !== undefined) {
        sessions = body.data;
        ok = true;
      } else {
        this.writeDiag(this.context, `poll code=${body.code} message=${body.message}`);
      }
    } catch (e) {
      this.writeDiag(this.context, `poll failed: ${(e as BusinessError).message}`);
    } finally {
      client.destroy();
      this.busy = false;
    }
    if (!ok || !this.active || generation !== this.generation) {
      if (this.active && generation === this.generation) {
        this.schedule(POLL_MS);
      }
      return;
    }
    try {
      await this.evaluate(sessions);
    } catch (e) {
      this.writeDiag(this.context, `evaluate failed: ${(e as BusinessError).message}`);
    }
    if (!this.active || generation !== this.generation) {
      return;
    }
    let anyRunning = false;
    for (const session of sessions) {
      if (session.status === 'running') {
        anyRunning = true;
        break;
      }
    }
    if (!anyRunning) {
      // 没有运行中的会话了：通知已发，停止轮询省电（下一个后台周期重新取基线）。
      this.stop('no-running');
      return;
    }
    this.schedule(POLL_MS);
  }

  /**
   * 对比本轮快照与上一轮：首次只建基线；之后只在「运行→非运行」「待确认数增加」
   * 两种边沿上发通知。同一 tick 内两种边沿同时出现时优先「待确认」，不重复打扰。
   */
  private async evaluate(sessions: SessionSummary[]): Promise<void> {
    for (const session of sessions) {
      const id = session.id;
      const projectKey = session.project_key ?? '';
      if (id === '' || projectKey === '') {
        continue;
      }
      const isRunning = session.status === 'running';
      const pending = session.pending_input_count ?? 0;
      const seededRunning = !this.initialized && this.runningBefore.get(id) === true;
      if (!this.initialized && !seededRunning) {
        this.runningBefore.set(id, isRunning);
        this.pendingBefore.set(id, pending);
        continue;
      }
      const wasRunning = this.runningBefore.get(id) ?? false;
      const prevPending = this.pendingBefore.get(id) ?? pending;
      this.runningBefore.set(id, isRunning);
      this.pendingBefore.set(id, pending);

      if (this.initialized && pending > prevPending) {
        const signature = `input:${id}:${pending}`;
        if (!this.notified.has(signature)) {
          this.notified.add(signature);
          await this.notify(session, 'needs_input', null);
        }
        continue;
      }
      if (wasRunning && !isRunning) {
        const final = session.last_final ?? null;
        const outcome: TurnOutcome | null = final?.outcome ?? null;
        const status = outcome?.status ?? 'ok';
        const error = (outcome?.error ?? '').trim();
        let kind: NotifyKind = 'done';
        if (status === 'failed' || status === 'max_turns_exceeded') {
          kind = 'failed';
        } else if (status === 'interrupted') {
          kind = 'interrupted';
        } else if (error !== '') {
          kind = 'failed';
        }
        const turnKey = outcome?.turn_id ?? final?.turn_id ?? session.updated_at ?? '';
        const signature = `final:${id}:${turnKey}:${status}`;
        if (!this.notified.has(signature)) {
          this.notified.add(signature);
          await this.notify(session, kind, outcome);
        }
      }
    }
    if (!this.initialized) {
      this.initialized = true;
      let running = 0;
      for (const session of sessions) {
        if (session.status === 'running') {
          running += 1;
        }
      }
      this.writeDiag(this.context, `baseline sessions=${sessions.length} running=${running}`);
    }
  }

  private async notify(
    session: SessionSummary,
    kind: NotifyKind,
    outcome: TurnOutcome | null,
  ): Promise<void> {
    const context = this.context;
    if (context === null) {
      return;
    }
    const title = sessionTitle(session);
    const body = notificationBody(kind, outcome);
    this.writeDiag(context, `notify kind=${kind} session=${session.id} title=${title}`);
    try {
      await this.publish(context, session, title, body);
      this.writeDiag(context, `publish ok id=${sessionNotificationId(session.id)} banner=${this.banner}`);
    } catch (e) {
      this.writeDiag(
        context,
        `publish failed ${(e as BusinessError).code}: ${(e as BusinessError).message}`,
      );
    }
  }

  private async publish(
    context: common.UIAbilityContext,
    session: SessionSummary,
    title: string,
    body: string,
  ): Promise<void> {
    const slotType = this.banner
      ? notificationManager.SlotType.SERVICE_INFORMATION
      : notificationManager.SlotType.CONTENT_INFORMATION;
    try {
      // 重复创建同类型 slot 可能返回错误；slot 已存在即可继续发布。
      await notificationManager.addSlot(slotType);
    } catch (e) {
      console.error(`[mink-notify] addSlot failed: ${(e as BusinessError).message}`);
    }
    const requestCode = sessionNotificationId(session.id);
    const info: wantAgent.WantAgentInfo = {
      wants: [{
        bundleName: BUNDLE,
        abilityName: 'EntryAbility',
        parameters: {
          minkAction: 'open-session',
          minkSessionId: session.id,
          minkProjectKey: session.project_key,
        },
      }],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: requestCode,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG],
    };
    const agent = await wantAgent.getWantAgent(info);
    const request: notificationManager.NotificationRequest = {
      id: requestCode,
      notificationSlotType: slotType,
      content: {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
        normal: {
          title: title,
          text: body,
        },
      },
      wantAgent: agent,
      tapDismissed: true,
    };
    await notificationManager.publish(request);
  }
}
