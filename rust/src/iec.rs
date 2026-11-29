//! IEC exec 服务的 Rust 客户端。
//!
//! 协议来自 `third_party/bettersh/iec/common/sock_client.c` 与
//! `exec/shim.c`：
//!
//! ```text
//! 帧    = [total:u32 BE][hdr_len:u16 BE][version:u16 BE][op:u32 BE][rsv:u32 BE][body]
//! 执行  = [flags][call_method][argc][envc][fd_count]
//!         + fd_count × [target_fd:u32]
//!         + NUL 字符串：file, cwd, argv*, env*
//! 响应  = [pid:u32]（flags 带 EXEC_PID_REPLY）
//! 等待  = [pid:u32] -> [state:u32][status:u32]
//! ```
//!
//! 设备上 `execve` 被禁止（IEC 自报 `caps.exec = 0`），所以命令只能由 IEC
//! 执行核在 fork 出的子进程里 dlopen 随包签名的 `.so` 来跑。这里只做客户端，
//! 不复制它的 loader / fake root。

use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::net::UnixStream;
use std::time::{Duration, Instant};

const SOCK_HDR_LEN: usize = 16;
const SOCK_VERSION: u16 = 1;
const OP_EXECUTE: u32 = 201;
const OP_WAIT: u32 = 202;

// 程序化调用一律 flags=0（见 `encode_execute`）：`EXEC_FLAG_WAIT` 的语义是
// “替换调用方”，在 app 进程里必然失败，所以这里不再定义这两个标志。
const EXEC_PID_REPLY: usize = 4;

/// 一次命令执行的结果。
pub struct ShellOutcome {
    pub output: String,
    /// 进程退出码；被信号终止时为 128+signal。
    pub exit_code: i32,
    pub truncated: bool,
}

pub struct IecClient {
    socket: String,
}

impl IecClient {
    pub fn new(socket: impl Into<String>) -> Self {
        Self {
            socket: socket.into(),
        }
    }

    /// 执行一条命令，合并 stdout/stderr 返回。
    ///
    /// `cwd` 为工作目录（IEC 的 fake root 内路径），`max_output` 限制返回
    /// 字节数，超出部分丢弃并置 `truncated`。
    pub fn run(
        &self,
        command: &str,
        cwd: &str,
        max_output: usize,
        timeout: Duration,
    ) -> io::Result<ShellOutcome> {
        // 0 号 fd 给 /dev/null：命令不读 stdin（agent 场景没有交互输入）。
        let stdin = std::fs::OpenOptions::new().read(true).open("/dev/null")?;
        // 三个**各自独立**的 fd：SCM_RIGHTS 里重复的 fd 会让服务端的
        // fd_count 与 target 表对不上（参考实现同样是三条独立管道）。
        let (out_r, out_w) = pipe()?;
        let (err_r, err_w) = pipe()?;
        let out_r = std::fs::File::from(out_r);
        let err_r = std::fs::File::from(err_r);

        // 整个命令（含轮询等待）共用一个截止时间。
        let deadline = Instant::now() + timeout;
        let mut stream = UnixStream::connect(&self.socket)?;
        stream.set_read_timeout(Some(timeout))?;
        stream.set_write_timeout(Some(timeout))?;

        // argv 由 IEC 侧拼装：它需要一个 shell，让 `-lc` 语义（管道、
        // 重定向、通配符）由 mksh 提供，而不是我们解析。
        let argv = ["sh", "-lc", command];
        // PATH 必须是 fake root **内** 的路径：IEC 会把它重写到 fake root 下
        // （UnderFakeRoot）。写成宿主绝对路径会被二次加前缀，反而找不到
        // launcher。参考实现的默认值同样是 /usr/bin:/bin。
        let env = vec![
            "PATH=/bin:/usr/bin".to_string(),
            "HOME=/".to_string(),
            format!("IEC_JOB=mink-{}", std::process::id()),
        ];
        let request = encode_execute(&argv, cwd, &env, &[0, 1, 2]);
        let fds = [stdin.as_raw_fd(), out_w.as_raw_fd(), err_w.as_raw_fd()];
        send_frame(&mut stream, OP_EXECUTE, &request, &fds)?;

        let pid = {
            let (op, body) = recv_frame(&mut stream)?;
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
            if body.len() < EXEC_PID_REPLY {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "exec reply named no process".to_string(),
                ));
            }
            u32::from_be_bytes([body[0], body[1], body[2], body[3]])
        };

        // 父进程这侧的写端必须关掉，否则读端永远等不到 EOF。
        drop(out_w);
        drop(err_w);

        // 两个管道分别读，避免一边写满把子进程堵死。读线程用通道回传：
        // 先 join 会把“命令卡死”变成永久阻塞——子进程不退出就不会关闭
        // stdout/stderr 写端，读线程永远等不到 EOF。
        let (tx, rx) = std::sync::mpsc::channel::<(u8, Vec<u8>, bool, bool)>();
        let out_tx = tx.clone();
        std::thread::spawn(move || read_stream(out_r, max_output, 0, out_tx));
        std::thread::spawn(move || read_stream(err_r, max_output / 4, 1, tx));

        // 进程是否结束由控制通道确认（socket 上已有读写超时）。超时说明
        // 命令没结束：直接报错，不再等输出，否则又是一次无限阻塞。
        let exit_code = self.wait(&mut stream, pid, deadline).map_err(|error| {
            // 超时或控制通道异常：子进程可能还在跑（死循环、长命令）。
            // IEC 协议没有 kill 操作，同 UID 下 `SIGKILL` 是唯一兜底；
            // 失败也无妨，至少当前工具调用已经返回。
            //
            // `raw > 0` 是硬性护栏：POSIX 里 `kill(0, SIGKILL)` 会杀掉**当前
            // 进程组**（宿主 App 自己也在里面）。异常应答给出 pid == 0 时
            // 宁可不杀，也不能把宿主带走。
            if let Ok(raw) = i32::try_from(pid)
                && raw > 0
            {
                // SAFETY: pid 来自 IEC 的 exec 应答，与宿主同一 PID 命名空间。
                unsafe {
                    libc::kill(raw, libc::SIGKILL);
                }
            }
            io::Error::new(
                error.kind(),
                format!("command did not finish within the timeout: {error}"),
            )
        })?;

        // 进程退出后再给输出一个有界收尾窗口：`cmd &` 之类的后台子进程会
        // 继承并长期持有管道写端，不能无限等。
        let drain_deadline = Instant::now() + Duration::from_secs(1);
        let mut out_bytes = Vec::new();
        let mut err_bytes = Vec::new();
        let mut out_trunc = false;
        let mut err_trunc = false;
        let mut done = [false; 2];
        while !(done[0] && done[1]) {
            let Some(remaining) = drain_deadline.checked_duration_since(Instant::now()) else {
                break;
            };
            match rx.recv_timeout(remaining) {
                Ok((0, chunk, finished, truncated)) => {
                    out_bytes.extend_from_slice(&chunk);
                    out_trunc |= truncated;
                    if finished {
                        done[0] = true;
                    }
                }
                Ok((_, chunk, finished, truncated)) => {
                    err_bytes.extend_from_slice(&chunk);
                    err_trunc |= truncated;
                    if finished {
                        done[1] = true;
                    }
                }
                Err(_) => break,
            }
        }
        let mut collected = out_bytes;
        if !err_bytes.is_empty() {
            if !collected.is_empty() && !collected.ends_with(b"\n") {
                collected.push(b'\n');
            }
            collected.extend_from_slice(&err_bytes);
        }
        let truncated = out_trunc || err_trunc;

        Ok(ShellOutcome {
            output: String::from_utf8_lossy(&collected).into_owned(),
            exit_code,
            truncated,
        })
    }

    /// 等待进程结束。
    /// 轮询等待进程结束。
    ///
    /// `OP_WAIT` 是**轮询**语义（`exec/shim.c` 的 state 只有 1 才表示退出，
    /// 0 表示仍在运行）；只问一次就把状态当退出码会把长命令误判成瞬时成功。
    fn wait(&self, stream: &mut UnixStream, pid: u32, deadline: Instant) -> io::Result<i32> {
        let mut body = Vec::with_capacity(4);
        body.extend_from_slice(&pid.to_be_bytes());
        loop {
            send_frame(stream, OP_WAIT, &body, &[])?;
            let (op, reply) = recv_frame(stream)?;
            if op != OP_WAIT || reply.len() < 8 {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("unexpected wait reply: op={op} len={}", reply.len()),
                ));
            }
            let state = u32::from_be_bytes([reply[0], reply[1], reply[2], reply[3]]);
            let status = u32::from_be_bytes([reply[4], reply[5], reply[6], reply[7]]);
            if state == 1 {
                return Ok(status as i32);
            }
            let now = Instant::now();
            if now >= deadline {
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "command did not finish before the deadline",
                ));
            }
            // 与服务端轮询间隔对齐，别把控制通道打满。
            std::thread::sleep(Duration::from_millis(20).min(deadline - now));
        }
    }
}

/// 流式读取一个管道：每读到一段就立刻发给宿主线程。
///
/// 不能只在 EOF 时一次性回传——后台子进程（`cmd &`）会继承写端并长期持有，
/// 等 EOF 会把“命令已结束”变成“永远拿不到输出”。
fn read_stream(
    mut reader: std::fs::File,
    cap: usize,
    stream: u8,
    tx: std::sync::mpsc::Sender<(u8, Vec<u8>, bool, bool)>,
) {
    let mut kept = 0usize;
    let mut truncated = false;
    let mut chunk = [0u8; 8192];
    loop {
        match reader.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => {
                let room = cap.saturating_sub(kept);
                let take = room.min(n);
                if take > 0 {
                    kept += take;
                    let _ = tx.send((stream, chunk[..take].to_vec(), false, false));
                }
                if take < n {
                    truncated = true;
                }
            }
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => break,
        }
    }
    // 终帧带上截断标志；宿主据此告诉模型输出被限制过。
    let _ = tx.send((stream, Vec::new(), true, truncated));
}
fn pipe() -> io::Result<(OwnedFd, OwnedFd)> {
    let mut fds = [0 as RawFd; 2];
    // SAFETY: `fds` 是两个合法 `int` 的数组，pipe(2) 成功时填入两个 fd。
    let rc = unsafe { libc::pipe(fds.as_mut_ptr()) };
    if rc != 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: pipe(2) 返回的是本进程新拥有的描述符。
    Ok(unsafe { (OwnedFd::from_raw_fd(fds[0]), OwnedFd::from_raw_fd(fds[1])) })
}

/// `OP_EXECUTE` 的请求体。
fn encode_execute(argv: &[&str], cwd: &str, env: &[String], targets: &[u32]) -> Vec<u8> {
    // flags 必须为 0：EXEC_FLAG_WAIT 会让服务端按“替换调用方”的 execve 语义
    // 处理，而 app 进程不能替换自己（设备上 execve 本身也被禁），结果是
    // ENOEXEC。程序化调用一律走 fork + 显式 stdio（见 exec/exec_session.cpp）。
    let flags = 0u32;
    let mut body = Vec::with_capacity(64 + argv.iter().map(|a| a.len() + 1).sum::<usize>());
    body.extend_from_slice(&flags.to_be_bytes());
    // call_method = CALL_EXECVP(2)：按 PATH 查找程序，正是 shell 命令需要的。
    body.extend_from_slice(&2u32.to_be_bytes());
    body.extend_from_slice(&(argv.len() as u32).to_be_bytes());
    body.extend_from_slice(&(env.len() as u32).to_be_bytes());
    body.extend_from_slice(&(targets.len() as u32).to_be_bytes());
    for target in targets {
        body.extend_from_slice(&target.to_be_bytes());
    }
    // 字符串顺序：file, cwd, argv*, env*（全部 NUL 结尾）。
    push_cstr(&mut body, argv.first().copied().unwrap_or("sh"));
    push_cstr(&mut body, cwd);
    for arg in argv {
        push_cstr(&mut body, arg);
    }
    for entry in env {
        push_cstr(&mut body, entry);
    }
    body
}

fn push_cstr(out: &mut Vec<u8>, value: &str) {
    out.extend_from_slice(value.as_bytes());
    out.push(0);
}

fn send_frame(stream: &mut UnixStream, op: u32, body: &[u8], fds: &[RawFd]) -> io::Result<()> {
    let total = (SOCK_HDR_LEN + body.len()) as u32;
    let mut frame = Vec::with_capacity(total as usize);
    frame.extend_from_slice(&total.to_be_bytes());
    frame.extend_from_slice(&(SOCK_HDR_LEN as u16).to_be_bytes());
    frame.extend_from_slice(&SOCK_VERSION.to_be_bytes());
    frame.extend_from_slice(&op.to_be_bytes());
    frame.extend_from_slice(&0u32.to_be_bytes());
    frame.extend_from_slice(body);

    if fds.is_empty() {
        stream.write_all(&frame)?;
        return Ok(());
    }

    // 带 SCM_RIGHTS 发送：IEC 用它把 stdio 交接给子进程。
    let mut iov = libc::iovec {
        iov_base: frame.as_ptr() as *mut libc::c_void,
        iov_len: frame.len(),
    };
    // 控制消息缓冲区需要按 CMSG 对齐，用 8 字节对齐的数组。
    let mut control = vec![0u8; 64 + std::mem::size_of_val(fds)];
    // SAFETY: 下面按 sendmsg(2) 的要求手工填 cmsghdr；长度与 alignment 已保证。
    unsafe {
        let mut msg: libc::msghdr = std::mem::zeroed();
        msg.msg_iov = &mut iov;
        msg.msg_iovlen = 1;
        msg.msg_control = control.as_mut_ptr() as *mut libc::c_void;
        msg.msg_controllen = control.len() as _;
        let cmsg = libc::CMSG_FIRSTHDR(&msg);
        (*cmsg).cmsg_level = libc::SOL_SOCKET;
        (*cmsg).cmsg_type = libc::SCM_RIGHTS;
        (*cmsg).cmsg_len = libc::CMSG_LEN(std::mem::size_of_val(fds) as u32) as _;
        std::ptr::copy_nonoverlapping(
            fds.as_ptr() as *const u8,
            libc::CMSG_DATA(cmsg),
            std::mem::size_of_val(fds),
        );
        msg.msg_controllen = (*cmsg).cmsg_len as _;
        let sent = libc::sendmsg(stream.as_raw_fd(), &msg, 0);
        if sent < 0 {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}

fn recv_frame(stream: &mut UnixStream) -> io::Result<(u32, Vec<u8>)> {
    let mut header = [0u8; SOCK_HDR_LEN];
    stream.read_exact(&mut header)?;
    let total = u32::from_be_bytes([header[0], header[1], header[2], header[3]]) as usize;
    let hdr_len = u16::from_be_bytes([header[4], header[5]]) as usize;
    let op = u32::from_be_bytes([header[8], header[9], header[10], header[11]]);
    if total < hdr_len || hdr_len < SOCK_HDR_LEN {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("bad frame: total={total} hdr={hdr_len}"),
        ));
    }
    let body_len = total - hdr_len;
    let mut body = vec![0u8; body_len];
    if body_len > 0 {
        stream.read_exact(&mut body)?;
    }
    Ok((op, body))
}
