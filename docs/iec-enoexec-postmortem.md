# 事故复盘：`IEC exec failed: Exec format error (os error 8)`

**结论一句话**：App 那个进程启动时能力探针拿到 `fork=0`，IEC 仅剩的退路 NCP（native child process）又被平台以 `16010004` 拒掉，于是每一次 exec 都终止在 `spawn failed: no launch route (fork=0, ncp=1)`；服务端把这个拒绝编码成 errno 8，Rust 侧翻译成 `Exec format error`。重启后探针拿到 `fork=1`，一切恢复。

> **自审修正**（详见 §10）：初稿曾把「launcher 指纹不含能力位」写成直接成因。该结论**证据不足，已降级为潜在缺陷**——同为 `#IECSOv2` 形态、完全不依赖 fork 的 `python3` 在同一个进程里一样失败。

| 项目 | 值 |
|---|---|
| 会话 | `20261207-140934-1b8565d4`（UTC 14:09:34 = 本地 **22:09:34**，UTC+8） |
| 失败窗口 | 本地 22:09:37 – 22:17:23（约 7 分 46 秒） |
| 承载进程 | `iec-17694`，本地 **22:06:26** 启动（比我第一次调用早 **3 分 11 秒**） |
| 恢复进程 | `iec-31207`，本地 **22:18:26** 启动（App 重启） |
| 代码基线 | `fierceX/mink-hmos` @ `ff59f75` |
| 日志目录 | `/data/storage/el2/base/files/logs/`（381 个进程日志） |

---

## 1. 现象与时间线

### 1.1 本会话工具调用统计

`../.mink/projects/data-storage-el2-base-haps-entry-files-workspace--cc1fd03fa2dad823/20261207-140934-1b8565d4/events.jsonl`
共 67 次工具调用，其中 **10 次执行层失败**：

| 时刻（本地） | 工具 | 耗时 | 失败原文 |
|---|---|---|---|
| 22:09:37.471 | RunCode | 33 ms | `RunCode failed (sandbox_unavailable): cannot start python3: No such file or directory (os error 2)` |
| 22:09:38.846 | Bash | 32 ms | `IEC exec failed: Exec format error (os error 8)` |
| 22:09:39.774 | Bash | 3 ms | 同上 |
| 22:09:41.157 | Python | 3 ms | `failed to start python3: No such file or directory (os error 2)` |
| 22:13:26.273 | Bash | 8 ms | `IEC exec failed: Exec format error (os error 8)` |
| 22:13:29.246 | Python | 3 ms | `failed to start python3: …` |
| 22:13:58.028 | Bash | 2 ms | `IEC exec failed: Exec format error (os error 8)` |
| 22:16:43.352 | Bash | 16 ms | 同上 |
| 22:17:02.767 | Bash | 5 ms | 同上 |
| 22:17:23.383 | Bash | 11 ms | 同上 |

期间 `Read` / `Glob` / `Grep` 共 **30 次调用、29 次成功**，唯一失败是 `Read(/etc/hosts)`（沙箱范围外，`file not found or unreadable`）——文件层从未受影响。

耗时只有 2–33 ms，这个数字本身就是线索：任何真实的 `execve` + 动态链接都会超过它。**命令没有进入执行阶段**。

### 1.2 进程与调用者的对应关系

失败进程 `iec-17694-20261207-220626.log` 中，每一次 exec 请求的 `caller=` 都是 `17694`——即宿主 App 进程自己：

```
[I] [exec] file=sh cwd=/data/storage/el2/base/haps/entry/files/workspace2 flags=0x0 method=2 caller=17694 argc=3 envc=3 fds=3 235->0 236->1 237->2
```

同一进程的日志里，`file=` 记录 **10 条**（`7 × sh` + `3 × python3`），`spawn failed` **3 次**，`native child process refused` **1 次**。作为对比，恢复后的 `iec-31207-…` 日志里 `file=` 记录 **1017 条**（含 `sh → mksh` 这类多级 spawn），全部成功。

---

## 2. 根因证据：能力探针 `fork=0`

IEC 服务启动时会探测平台能力，并在每个进程日志的第一行打印：

**失败进程（22:06:26）**

```
[I] [exec] capabilities (probe): chmod=1 fork=0 exec=0 jit=3 path=0 ncp=1 (0x110030)
[I] [server] listening on /data/storage/el2/base/files/iec-tty.sock
[I] [server] listening on /data/storage/el2/base/files/iec-exec.sock
[I] [iec] server started: tty=…/iec-tty.sock exec=…/iec-exec.sock
```

**恢复进程（22:18:26）**

```
[I] [exec] capabilities (probe): chmod=1 fork=1 exec=0 jit=3 path=0 ncp=1 (0x111030)
```

两行只差一位：`0x110030` → `0x111030`，差的是 **0x1000 这一位 = `fork`**。

统计范围与结果：

```sh
$ ls iec-*.log | wc -l
381
$ ls iec-*.log | sed 's|.*iec-\([0-9]*\)-.*|\1|' | sort -u | wc -l
380                                  # 381 个日志文件，380 个不同 pid
$ grep -l 'capabilities (probe).*fork=0' iec-*.log
iec-17694-20261207-220626.log        # 唯一一个真实 fork=0 的进程
iec-31207-20261207-221826.log        # 假阳性：我自己的 grep 命令文本被写进了它的日志
```

**381 个进程里只有 1 个 `fork=0`，就是承载这次会话的那个。**

---

## 3. 因果链（逐环，带源码与日志）

### 3.1 第一环：IEC 的两条启动通道

`app/entry/src/main/cpp/types/libiec_server/index.d.ts` 里定义了 launcher 的「进程关系」：

```ts
// Writes an #IECSOv2 launcher file at `target`. 0 on success, 1 on failure.
// `primary` is the process relationship the launcher asks for: 0 = the server
// decides (also what an absent line means), 1 = fork, 2 = HarmonyOS native child
// process, 3 = in this process.
export const writeSoLauncher: (target: string, so: string, entry: string,
                               arity: number, primary?: number) => number;
```

即：`fork`（fork 出子进程后 dlopen 命令 `.so`）与 **NCP**（HarmonyOS native child process）是两条独立通道。

### 3.2 第二环：两条通道同时不可用

失败进程日志原文：

```
[W] [exec] native child process refused: start native child failed: 16010004, pid -1
[E] [exec] spawn failed: no launch route (fork=0, ncp=1)
```

`fork=0` 让第一条路直接不存在；`ncp` 试了一次，被平台以 `16010004` 拒掉（`pid -1`）。于是**每一次** exec 都终止在同一行 `spawn failed: no launch route (fork=0, ncp=1)`，共 3 条（日志做了 `[previous line repeated 2 times]` 折叠）。

### 3.3 第三环：磁盘上的 `/bin/sh` 是需要 fork 的那种 launcher

设备上 `/bin/sh` 只有 **149 字节**，内容与 `IecRuntime.ets:339-341` 的 `SH_WRAPPER` **逐字节相同**：

```
$ od -c /data/storage/el2/base/files/bin/sh
0000000   #   !   /   d   a   t   a   /   s   t   o   r   a   g   e   /
…
0000140   e  \n   e   x   e   c       /   d   a   t   a   /   s   t   o
0000160   r   a   g   e   /   e   l   2   /   b   a   s   e   /   f   i
0000200   l   e   s   /   b   i   n   /   m   k   s   h       -   U
0000220   "   $   @   "  \n
```

源码：

```ts
// IecRuntime.ets:339-341
private static readonly SH_WRAPPER: string = '#!' + SYSROOT + '/bin/mksh\n' +
  '# 统一 UTF-8：mksh 对脚本/-c 默认关闭 utf8-mode\n' +
  'exec ' + SYSROOT + '/bin/mksh -U "$@"\n';
```

而写这个包装器的分支，**取决于 `forkCapable`**：

```ts
// IecRuntime.ets:383-391
// 返回 0 表示成功；写不了包装器（或无 fork 渠道）时退回直接 launcher：
// 脚本仍能跑，只是 UTF-8 不统一。
private static writeSh(path: string): number {
  if (IecRuntime.forkCapable) {
    const rc: number = writeTxtFile(path, IecRuntime.SH_WRAPPER);
    if (rc === 0) {
      return 0;
    }
  }
  return writeSoLauncher(path, BUNDLE_LIBS + 'libmksh.so', 'main', 2, 0);
}
```

`forkCapable` 来自探针：

```ts
// IecRuntime.ets:249-253
const caps = probeCaps();
IecRuntime.forkCapable = caps.fork === 1;
hilog.info(DOMAIN, TAG,
  'caps packed=0x%{public}s chmod=%{public}d fork=%{public}d exec=%{public}d jit=%{public}d path=%{public}d',
  caps.packed.toString(16), caps.chmod, caps.fork, caps.exec, caps.jit, caps.path);
```

`sh` 就是经由它写的（`IecRuntime.ets:504-506`）：

```ts
// 用包装器而不是直接 launcher，见 SH_WRAPPER 的注释。
essentialFails += IecRuntime.writeSh(BIN_DIR + 'sh');
essentialFails += writeSoLauncher(BIN_DIR + 'mksh', BUNDLE_LIBS + 'libmksh.so', 'main', 2, 0);
```

**注意**：shebang 脚本要跑起来，必须先有 fork 通道去启动解释器，`fork=0` 时这条路径必然断。但**本次失败不能只归因于 launcher 形态**——见 §3.4 末尾的反证。

### 3.4 第四环（潜在缺陷，非本次成因）：launcher 形态依赖 caps，指纹却只看 libs

因为 launcher 有缓存，而**缓存指纹不含能力位**：

```ts
// IecRuntime.ets:192
private static readonly LAUNCHER_STAMP: string = SYSROOT + '/.launcher-stamp';

// IecRuntime.ets:201-202
private static launcherFingerprint(): string {
  const parts: string[] = ['launcher-v1'];

// IecRuntime.ets:224-232
private static launchersFresh(fingerprint: string): boolean {
  …
  if (!fileIo.accessSync(IecRuntime.LAUNCHER_STAMP)) {
  …
  if (fileIo.readTextSync(IecRuntime.LAUNCHER_STAMP).trim() !== fingerprint) {
```

指纹 = `launcher-v1` + **bundle 里 `.so` 的大小与 mtime**（`IecRuntime.ets:202-216`）。它不含 `caps`。

于是 `doEnsure()` 的顺序变成：

```ts
// IecRuntime.ets:255-261
const fingerprint: string = IecRuntime.launcherFingerprint();
if (IecRuntime.launchersFresh(fingerprint)) {
  hilog.info(DOMAIN, TAG, 'launchers cached; skip rewrite');
} else {
  const launcherErr: string = IecRuntime.writeLaunchers();   // ← 只有这里才会按 forkCapable 重写
```

实测这台设备上的状态：

| 项 | 数值 |
|---|---|
| `.launcher-stamp` 条目 | 86 条 + `launcher-v1` 标记 |
| 与 `bundle/libs/arm64` 比对 | **86/86 尺寸一致，0 不一致，0 缺失** |
| `.launcher-stamp` mtime | 2026-12-06 23:54（上一次释放） |
| `/bin` 下桩数量 | 265 |
| `bundle/libs/arm64` 文件数 | 113 |

也就是说：**12-06 23:54 那次写下了 shebang 版 `sh`——写它的进程是 `iec-7879-20261206-235421.log`，探针为 `fork=1`，`.launcher-stamp` 的 mtime 正是 23:54:22**。此后 libs 没变、指纹一直命中，`writeLaunchers()` 再没执行过。

22:06:26 这次启动拿到 `fork=0` 时，代码**照旧走 `launchers cached; skip rewrite`**——`bin/sh`、`bin/python3`、`bin/ls` 的 mtime 全都是 **2026-12-06 23:54:21**，`.launcher-stamp` 是 23:54:22，此后一个字节都没动过。

**但这条线索解释不了本次失败**，两条反证：

1. `python3` / `mksh` / `ls` / `git` / `typst` 都是 4 行的 `#IECSOv2` launcher（第 4 行是 arity=2，**没有第 5 行 `primary`**，即「服务端自己决定」），根本不依赖 fork；它在同一个进程里一样死在 `no launch route (fork=0, ncp=1)`。
2. 失败帧说的是「两条路都没有」：`fork=0` + NCP 被 `16010004` 拒绝。换 launcher 形态**不会凭空多出第三条路**。

所以：launcher 指纹不含 caps 是真实的设计缺陷（能力变化后 launcher 不会随之重写），但它**不是本次事故的成因**；只有在「服务端本来可以走 `primary=3`（进程内 dlopen）」的场景里，它才可能造成差别。

### 3.5 第五环：服务端拒绝 → errno 8 → `Exec format error`

`rust/src/iec.rs:460-478`：

```rust
fn recv_pid(stream: &mut UnixStream) -> io::Result<u32> {
    let (op, body) = recv_frame(stream)?;
    if op != OP_EXECUTE {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("unexpected exec reply op={op}"),
        ));
    }
    // 8 字节 = 拒绝执行，第 5..8 字节是 errno（见 exec/shim.c：
    // PATH 找不到程序时用这个更长的应答，好让调用方拿到 ENOENT）。
    if body.len() >= 8 {
        let errno = u32::from_be_bytes([body[4], body[5], body[6], body[7]]);
        return Err(io::Error::from_raw_os_error(errno as i32));
    }
    …
}
```

服务端在拒绝帧里放的 errno 是 **8 = `ENOEXEC`**。Rust 侧再包一层：

```rust
// rust/src/shell_backend.rs:37
.map_err(|error| anyhow!("IEC exec failed: {error}"))?;
```

拼起来就是用户看到的：

```
Error: Error: tool execution failed: IEC exec failed: Exec format error (os error 8)
```

`python3` 那条 `No such file or directory (os error 2)` 来自 Python 后端那一层（措辞是 `failed to start python3:`，不是 `IEC exec failed:`）。但失败进程日志显示它的 exec 同样终止在 `spawn failed: no launch route`——两个表面错误、同一个根因。下面这段只说明 `ENOENT` 在客户端还有另一条产生路径：

```rust
// rust/src/iec.rs:73-90
fn connect_with_retry(socket: &str, deadline: std::time::Duration) -> std::io::Result<UnixStream> {
    …
    let transient = matches!(
        error.kind(),
        std::io::ErrorKind::NotFound | std::io::ErrorKind::ConnectionRefused
    );
```

---

## 4. 为什么这个错误信息具有极强的误导性

`ENOEXEC` 在 POSIX 语义里意味着「文件不是可执行格式」。而这里：

1. **文件没坏**——重启后同一个 149 字节的 `/bin/sh` 原样就能跑；
2. **失败发生在服务端**，不是内核 `execve` 的返回值，而是协议帧里的一个 4 字节 errno；
3. **真实原因（没有启动通道）在这个 errno 里完全丢失**。

源码里其实留下了这个坑的注脚，但它解释的是**另一个**触发点（`flags` 用错），反而更像在暗示"ENOEXEC 是常态"：

```rust
// rust/src/iec.rs:485-490
// flags 必须为 0：EXEC_FLAG_WAIT 会让服务端按“替换调用方”的 execve 语义
// 处理，而 app 进程不能替换自己（设备上 execve 本身也被禁），结果是 ENOEXEC。
```

而 `docs/troubleshooting.md` 里**没有**这一条：既没有 `Exec format error`，也没有 `no launch route`，也没有「重启后恢复」的任何提示。整个排查期我无法从文档里得到任何指向。

---

## 5. 排除项：为什么不是证书、不是网络、不是我动了文件

| 假设 | 检验 | 结论 |
|---|---|---|
| TLS 证书缺失导致 | `Read`/`Glob` 全部正常；失败耗时 2–33 ms，早于任何网络 I/O；无 CA 时报文是 `curl: (60)` 或 `SSL certificate …`，与 `Exec format error` 不同 | **排除**（但证书问题是**真实存在**的第二个坑，见 §6） |
| 网络 / 代理 | 环境里 `http_proxy`/`https_proxy` **均为空**；恢复后 `curl https://github.com/` 直连 `200`，5.19 s | **排除** |
| 我修改了系统文件 | 失败窗口内 `Write` = 0 次、`Edit` = 0 次；恢复后的写操作只有 `rm -rf` + `git clone`（`mink-clone/`、`mink-hmos/`，均在 `workspace2/` 内）；本报告文件本身是本会话唯一的文本写入，也发生在恢复之后 | **排除** |
| 我破坏了 IEC 运行时 | 7 个历史会话命令审计：无任何 `rm`/`mv`/`cp`/重定向指向 `/data/storage/el2/base/files` 或 `python-runtime`；20261201 那次只是在 `base/files` 里 `cd` 跑基准 + `ls` | **排除** |
| 会话首个调用就触发 | 首次调用 22:09:37.471，工具自报耗时 **33 ms** 即返回 `cannot start python3`——子进程尚未创建；而 App 进程 22:06:26 就已启动（早 3 分 11 秒） | **排除** |
| 文件被删导致重启也修不好 | 重启后立刻恢复，说明磁盘内容完好，坏的是**进程内的能力状态** | **排除** |

---

## 6. 恢复后实测（同时暴露了第二个坑）

重启后同一批命令的表现（`mink-clone/`、`mink-hmos/` 均留在 `workspace2/`）：

```
git version 2.56.0
typst 0.15.1 (mink-iec 0.1.0)

$ CURL_CA_BUNDLE=<certifi> curl https://github.com/     → github=200 t=5.192s
$ GIT_SSL_CAINFO=<certifi> git ls-remote --heads …mink.git
b44e04fc015004a791c255cab50c447f2e68d051  refs/heads/main
$ git clone --depth 1 --filter=blob:none …             → 9.71s，977 文件，23 MB，HEAD b44e04f
```

对照实验（去掉 CA 变量，同一条 `ls-remote`）：

```
fatal: unable to access '…': SSL certificate OpenSSL verify result:
       unable to get local issuer certificate (20)
```

所以两个问题是**独立**的：

| 问题 | 症状 | 修法 |
|---|---|---|
| 证书 | `(60) unable to get local issuer certificate`，`http_code=000` | `GIT_SSL_CAINFO=/data/storage/el2/base/haps/entry/files/python-runtime/extras/certifi/cacert.pem` |
| IEC 能力 | `IEC exec failed: Exec format error (os error 8)`，2–33 ms | 重启 App 让探针重跑 |

---

## 7. 排查过程中我给出的错误结论与纠正

保留这一段，因为错误本身比结论更有信息量。

| # | 我的错误结论 | 触发原因 | 纠正依据 |
|---|---|---|---|
| 1 | "设备执行层坏了 / 这台设备不能执行程序" | 连续 4 次同错，把"会话级故障"当成了"设备级缺陷" | 381 个进程日志里只有 1 个 `fork=0`；历史会话 Bash 一直正常 |
| 2 | 把 `Exec format error` 当作 ELF/架构问题去查 `/bin/sh` 的头部 | 字面语义误导 | `/bin/sh` 是 149 字节脚本；失败发生在服务端而非 `execve` |
| 3 | 一度认为"clone 失败是证书导致" | 上一会话确实先撞 `(60)` | 加 CA 后那次 clone 没有 SSL 报错，是传输中断；本次 `--filter=blob:none` 9.7 s 完成 |
| 4 | 未第一时间去看 `base/files/logs/` | 默认去读 `.mink` 会话记录与源码 | 日志目录里第一行就是 `capabilities (probe)`，一句话锁定根因 |

教训很具体：**当工具错误串是"格式/权限"这类通用 errno 时，先找产生它的那一层有没有自己的日志，而不是按 errno 字面去解释。**

---

## 8. 缺陷清单（可提交给 mink-hmos 的 5 条）

1. **launcher 指纹必须纳入 caps**
   `IecRuntime.ets:201-216` 的指纹只含 `launcher-v1` + libs 大小/mtime。launcher 的**内容**依赖 `forkCapable`（`writeSh` 两个分支、`writeIdentityWrappers` 整体 return），但指纹不知道这件事。建议把 `caps.packed`（或至少 `fork` 位）加入 `parts`，否则能力变化后必然沿用错误形态的 launcher。**注意**：这是潜在缺陷，不是本次事故的成因（反证见 §3.4）。

2. **探针失败没有重试、没有降级、没有上报**
   `probeCaps()` 在 `doEnsure()` 里只跑一次（`IecRuntime.ets:249`），`fork=0` 时只写了一行 `hilog.info`，既不改 `startError`，也不禁用/降级工具，UI 无任何提示。建议：`fork=0` 时把原因写进 `startError` 并在会话里显式告知"Bash/Python 当前不可用"。

3. **`no launch route` 被压成 `ENOEXEC`**
   服务端（`exec/shim.c`、`exec_session.cpp`，**不在本仓库**）在无启动通道时回 errno 8。客户端 `recv_pid`（`iec.rs:468-473`）只能照单翻译，最终用户看到 `Exec format error`。建议服务端使用专用 errno 或扩展帧带上原因字符串，客户端映射成 `IEC 无可用启动通道（fork=0, ncp=…)`。

4. **`docs/troubleshooting.md` 缺这一条**
   现表里有 `IEC exec failed: command did not finish…`，但没有 `Exec format error` / `no launch route` / "重启即可恢复"。建议补一行：症状 → `capabilities (probe)` 里 `fork=0` → 重启。

5. **能力状态不可观测**
   `caps` 只进 hilog（release 包里 info 级日志会被吞，见 troubleshooting「release 包里看不到任何 mink-app 日志」）。建议把 `caps.packed` 放进 `/api/version` 或诊断页，让用户和排障者一眼看到。

---

## 9. 附录

### A. 失败进程日志骨架（原文，已去 argv/env）

```
[I] [exec] capabilities (probe): chmod=1 fork=0 exec=0 jit=3 path=0 ncp=1 (0x110030)
[I] [server] listening on /data/storage/el2/base/files/iec-tty.sock
[I] [server] listening on /data/storage/el2/base/files/iec-exec.sock
[I] [iec] server started: tty=…/iec-tty.sock exec=…/iec-exec.sock
[I] [exec] file=python3 cwd=…/workspace2 flags=0x0 method=2 caller=17694 argc=6 envc=3 …
[I] [exec] python3 resolved to /data/storage/el2/base/files/bin/python3
[W] [exec] native child process refused: start native child failed: 16010004, pid -1
[E] [exec] spawn failed: no launch route (fork=0, ncp=1)
[I] [exec] file=sh cwd=…/workspace2 flags=0x0 method=2 caller=17694 argc=3 envc=3 …
[I] [exec] sh resolved to /data/storage/el2/base/files/bin/sh
[E] [exec] spawn failed: no launch route (fork=0, ncp=1)
  [previous line repeated 2 times]
```

### B. 恢复进程日志首屏（原文）

```
[I] [exec] capabilities (probe): chmod=1 fork=1 exec=0 jit=3 path=0 ncp=1 (0x111030)
[I] [server] listening on /data/storage/el2/base/files/iec-tty.sock
[I] [server] listening on /data/storage/el2/base/files/iec-exec.sock
[I] [iec] server started: …
[I] [exec] file=sh cwd=…/workspace2 flags=0x0 method=2 caller=31207 argc=3 envc=3 …
[I] [exec] sh resolved to /data/storage/el2/base/files/bin/sh
[W] [exec] native child process refused: only so file for now!
[I] [exec] spawned pid 31704
[I] [exec] file=/data/storage/el2/base/files/bin/mksh … flags=0x3 method=0 caller=31704 …
```

注意 `fork=1` 时的告警是 `only so file for now!` 并**继续 spawn 成功**——这正是两条路径的分水岭：有 fork 时退回 SO launcher，无 fork 时直接 `no launch route`。

### C. 源码片段索引

| 片段 | 位置 |
|---|---|
| 探针取值与 `forkCapable` | `mink-hmos/app/entry/src/main/ets/service/IecRuntime.ets:249-253` |
| `forkCapable` 字段 | `…/IecRuntime.ets:137` |
| `SH_WRAPPER` 常量 | `…/IecRuntime.ets:339-341` |
| `writeSh()` 的 fork 分支 | `…/IecRuntime.ets:383-391` |
| `writeSh(BIN_DIR + 'sh')` 调用点 | `…/IecRuntime.ets:504-506` |
| 指纹构成 | `…/IecRuntime.ets:201-216` |
| 指纹命中判定 | `…/IecRuntime.ets:224-232` |
| 命中则跳过重写 | `…/IecRuntime.ets:255-261` |
| 清陈旧 socket | `…/IecRuntime.ets:268` |
| `writeSoLauncher` 的 `primary` 语义 | `…/cpp/types/libiec_server/index.d.ts` |
| errno 解析 | `mink-hmos/rust/src/iec.rs:460-478` |
| `connect_with_retry` | `mink-hmos/rust/src/iec.rs:73-90` |
| `IEC exec failed:` 前缀 | `mink-hmos/rust/src/shell_backend.rs:37` |
| flags 与 ENOEXEC 的注脚 | `mink-hmos/rust/src/iec.rs:485-490` |

### D. 复现与再次取证

```sh
L=/data/storage/el2/base/files/logs

# 1) 看当前进程能力（新进程第一行）
grep -m1 'capabilities (probe)' $(ls -t $L/iec-*.log | head -1)

# 2) 全量统计：是否存在 fork=0 的进程
grep -l 'capabilities (probe).*fork=0' $L/iec-*.log

# 3) 是否出现过无启动通道
grep -l 'no launch route' $L/iec-*.log

# 4) 确认磁盘上的 sh 是哪一版（shebang 包装器 vs SO launcher）
head -c 2 /data/storage/el2/base/files/bin/sh | od -An -c     # '#!' = 包装器
head -c 2 /data/storage/el2/base/files/bin/python3 | od -An -c # '#I' = #IECSOv2

# 5) 指纹是否含 caps（应为「否」，见缺陷 1）
grep -n "parts: string\[\] = \['launcher-v1'\]" -A12 \
  mink-hmos/app/entry/src/main/ets/service/IecRuntime.ets
```

### E. 一句话小结

> **`fork=0` 是根因，NCP 的 `16010004` 让退路也没了，errno 8 的错误翻译是信息损失点。**
> launcher 指纹不含 caps 是同时存在的潜在缺陷，但本次事故与它无关（`python3` 反证）。
> 三者叠加，把一个"进程启动瞬间没拿到 fork 能力"的瞬时状态，包装成了看起来像"文件格式错误"的持久故障；而它唯一的恢复方式（重启重新探针）在文档、UI 和错误串里都没有任何线索。

---

## 10. 自审记录（本报告的修订历史）

初稿完成后按「每条结论是否有证据支撑」逐条回查，发现 **1 处实质性错误、4 处表述不精确**，均已改正。

| # | 初稿写法 | 自审结论 | 处理 |
|---|---|---|---|
| 1 | 「launcher 指纹不含能力位是本次事故的**直接成因**」 | **错误**。`python3` 是不依赖 fork 的 `#IECSOv2` launcher（4 行、无 `primary`），同一进程里同样失败；失败帧只列了 fork 与 NCP 两条路，换 launcher 形态不增加路径 | 降级为潜在缺陷，改写摘要 / §3.3 / §3.4 / §8.1 |
| 2 | 「`file=` 有 1017 次」 | 不精确：1017 是日志行数，含 `sh → mksh` 多级 spawn，不等于 exec 请求数 | 改为「`file=` 记录 1017 条」 |
| 3 | 「381 个进程日志」 | 381 个文件，但只有 **380** 个不同 pid | 已注明 |
| 4 | 「`python3` 的 ENOENT 由 `connect_with_retry` / 拒绝帧产生」 | 未证实。该错误来自 Python 后端层，日志只能证明它同样终止在 `no launch route` | 改为「同一根因、两条产生路径」 |
| 5 | 「`Read`/`Glob`/`Grep` 全部成功」 | 实际有 1 次失败（`Read(/etc/hosts)`，沙箱范围外） | 改为「30 次调用、29 次成功」 |

复核过、确认无误的项：

| 项 | 复核方式 |
|---|---|
| 两个进程的 `capabilities (probe)` 原文 | 对两个日志文件 `grep -m1` |
| `fork=0` 在 381 个日志中唯一 | `grep -l 'capabilities (probe).*fork=0'` |
| `no launch route` 只出现在失败进程 | `grep -l`（另一处为自身命令文本污染，已剔除） |
| `/bin/sh` == `SH_WRAPPER` | `od -c` 逐字节对照 `IecRuntime.ets:339-341` |
| launcher 无 `primary` 行 | 对 6 个 launcher `wc -l` + `tail -1` |
| launcher mtime 停在 23:54:21 | `stat` 四个文件 + `.launcher-stamp` |
| stamp 86/86 尺寸一致 | 逐条 `os.stat` 比对 `bundle/libs/arm64` |
| 源码行号 | 按 §C 索引逐条 `grep -n` 回原文件 |
| 会话失败 10 次 | 解析 `events.jsonl` 的 67 条 tool_call / tool_result 配对 |
