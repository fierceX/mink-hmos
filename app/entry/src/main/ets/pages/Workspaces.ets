/**
 * 工作区对话删除（原生页面）。
 *
 * 只删**对话记录**（`<filesDir>/.mink/projects/<project>/<id>`），工作区里的
 * 文件一概不动。删除走 loopback HTTP 的 `DELETE /api/sessions/{id}`，和 Web
 * 工作台是同一个入口：服务端会先优雅关闭运行中的会话，再把目录删掉，因此
 * 不会留下僵尸会话。
 *
 * 端口由首页写进 `AppStorage('minkPort')`；没有端口说明 server 还没起来，
 * 页面直接给出提示而不是静默失败。
 */
import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import router from '@ohos.router';

/** `/api/sessions` 返回的摘要（只取这个页面用到的字段）。 */
interface SessionSummary {
  id: string;
  cwd: string;
  project_key: string;
  status: string;
  updated_at: string;
  title?: string;
  alias?: string;
}

interface ApiEnvelope {
  code: number;
  message: string;
  data: SessionSummary[];
}

/** 页面上一行：一个工作区。 */
interface WorkspaceRow {
  cwd: string;
  sessions: number;
  running: number;
  updated: string;
}

@Entry
@Component
struct WorkspacesPage {
  @State rows: WorkspaceRow[] = [];
  @State notice: string = '';
  @State busy: boolean = false;
  /** 最近一次拉取的原始列表，删除时按 cwd 过滤。 */
  private sessions: SessionSummary[] = [];

  aboutToAppear(): void {
    void this.load();
  }

  private port(): number {
    return AppStorage.get<number>('minkPort') ?? 0;
  }

  private async request(method: http.RequestMethod, path: string): Promise<http.HttpResponse> {
    const client = http.createHttp();
    try {
      return await client.request(`http://127.0.0.1:${this.port()}${path}`, {
        method,
        connectTimeout: 8000,
        readTimeout: 30000,
        expectDataType: http.HttpDataType.STRING,
      });
    } finally {
      client.destroy();
    }
  }

  private async load(): Promise<void> {
    if (this.port() === 0) {
      this.notice = '服务还没就绪，稍后再试';
      return;
    }
    this.busy = true;
    try {
      const response = await this.request(http.RequestMethod.GET, '/api/sessions');
      const body = JSON.parse(response.result as string) as ApiEnvelope;
      if (body.code !== 200) {
        this.notice = `读取失败：${body.message}`;
        return;
      }
      this.sessions = body.data;
      this.rows = this.group(body.data);
      this.notice = '';
    } catch (e) {
      this.notice = `读取失败：${(e as BusinessError).message}`;
    } finally {
      this.busy = false;
    }
  }

  private group(sessions: SessionSummary[]): WorkspaceRow[] {
    const rows: WorkspaceRow[] = [];
    for (const session of sessions) {
      let row: WorkspaceRow | undefined = undefined;
      for (const candidate of rows) {
        if (candidate.cwd === session.cwd) {
          row = candidate;
          break;
        }
      }
      if (row === undefined) {
        row = { cwd: session.cwd, sessions: 0, running: 0, updated: '' };
        rows.push(row);
      }
      row.sessions += 1;
      if (session.status === 'running') {
        row.running += 1;
      }
      if (session.updated_at > row.updated) {
        row.updated = session.updated_at;
      }
    }
    rows.sort((a, b) => (a.updated < b.updated ? 1 : -1));
    return rows;
  }

  private confirm(row: WorkspaceRow): void {
    const running = row.running > 0 ? `（其中 ${row.running} 个正在运行，会被中断）` : '';
    AlertDialog.show({
      title: '删除对话',
      message: `${this.short(row.cwd)}\n将删除 ${row.sessions} 个对话${running}。\n\n工作区里的文件不会被删除。`,
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: {
        value: '删除',
        fontColor: $r('sys.color.ohos_id_color_alert'),
        action: () => {
          void this.remove(row);
        },
      },
    });
  }

  private async remove(row: WorkspaceRow): Promise<void> {
    const targets: SessionSummary[] = [];
    for (const session of this.sessions) {
      if (session.cwd === row.cwd) {
        targets.push(session);
      }
    }
    this.busy = true;
    this.notice = `正在删除 ${targets.length} 个对话…`;
    let deleted = 0;
    let failure = '';
    for (const session of targets) {
      try {
        const path = `/api/sessions/${encodeURIComponent(session.id)}?project=${encodeURIComponent(session.project_key)}`;
        const response = await this.request(http.RequestMethod.DELETE, path);
        if (response.responseCode === 200) {
          deleted += 1;
        } else {
          failure = `HTTP ${response.responseCode}`;
        }
      } catch (e) {
        failure = (e as BusinessError).message;
      }
    }
    // 回到首页时通知 Web 重取会话列表（Index 负责派发事件，不整页重载）。
    AppStorage.setOrCreate('minkSessionsChanged', 1);
    await this.load();
    // 放在 load 之后：load 成功时会清空 notice。
    this.notice = failure === ''
      ? `已删除 ${deleted} 个对话；工作区文件保留`
      : `已删除 ${deleted} 个，其余失败（${failure}）`;
    this.busy = false;
  }

  /** 只显示最后两段路径，手机上足够辨认。 */
  private short(cwd: string): string {
    const parts = cwd.split('/');
    if (parts.length <= 2) return cwd;
    return `…/${parts[parts.length - 2]}/${parts[parts.length - 1]}`;
  }

  private when(updated: string): string {
    if (updated === '') return '';
    const stamp = updated.includes('T') ? updated.slice(0, 16).replace('T', ' ') : updated;
    return `最近 ${stamp}`;
  }

  /** 消费系统返回键：退回上一页而不是整个 Ability。 */
  onBackPress(): boolean {
    router.back();
    return true;
  }

  build() {
    Column({ space: 0 }) {
      Row() {
        Text('工作区对话').fontSize(20).fontWeight(FontWeight.Medium)
        Blank()
        Button('刷新')
          .buttonStyle(ButtonStyleMode.TEXTUAL)
          .enabled(!this.busy)
          .onClick(() => { void this.load(); })
        Button('返回').buttonStyle(ButtonStyleMode.TEXTUAL).onClick(() => { router.back(); })
      }.width('100%').padding({ left: 16, right: 8, top: 12, bottom: 4 })

      Text('删除只清除对话记录，工作区里的文件不会被删除。')
        .fontSize(12).fontColor($r('sys.color.ohos_id_color_text_secondary'))
        .width('100%').padding({ left: 16, right: 16, bottom: 8 })

      if (this.notice !== '') {
        Text(this.notice).fontSize(12).fontColor($r('sys.color.ohos_id_color_warning'))
          .width('100%').padding({ left: 16, right: 16, bottom: 8 })
      }

      if (this.rows.length === 0) {
        Text(this.busy ? '读取中…' : '还没有对话')
          .fontSize(13).fontColor($r('sys.color.ohos_id_color_text_secondary'))
          .width('100%').padding({ left: 16, top: 24 })
      } else {
        List({ space: 1 }) {
          ForEach(this.rows, (row: WorkspaceRow) => {
            ListItem() {
              Row({ space: 12 }) {
                Column({ space: 2 }) {
                  Text(this.short(row.cwd)).fontSize(15).maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
                  Text(row.cwd).fontSize(11).maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .fontColor($r('sys.color.ohos_id_color_text_tertiary')).width('100%')
                  Text(`${row.sessions} 个对话${row.running > 0 ? `（${row.running} 个运行中）` : ''} · ${this.when(row.updated)}`)
                    .fontSize(11).fontColor($r('sys.color.ohos_id_color_text_secondary')).width('100%')
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)

                Button('删除')
                  .buttonStyle(ButtonStyleMode.TEXTUAL)
                  .fontColor($r('sys.color.ohos_id_color_alert'))
                  .enabled(!this.busy)
                  .onClick(() => { this.confirm(row); })
              }
              .width('100%')
              .padding({ left: 16, right: 12, top: 12, bottom: 12 })
            }
          }, (row: WorkspaceRow) => row.cwd)
        }
        .width('100%')
        .layoutWeight(1)
        .margin({ left: 12, right: 12, bottom: 12 })
        .borderRadius(12)
        .backgroundColor($r('sys.color.ohos_id_color_card_bg'))
        .divider({ strokeWidth: 0.5, color: $r('sys.color.ohos_id_color_list_separator'), startMargin: 16, endMargin: 16 })
      }
    }
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Start)
    .backgroundColor($r('sys.color.ohos_id_color_sub_background'))
  }
}
