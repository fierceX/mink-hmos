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
//!
//! 三条使用路径：
//!
//! * [`IecClient::run`]：shell 命令（`sh -lc`），stdout/stderr 合并 —— `Bash` 用；
//! * [`IecClient::run_argv`]：直接给 argv，不经过 shell，输出分两路 —— `Python`
//!   工具用（桌面端就是 `python3 -c <script>`，这里等价）；
//! * [`IecClient::spawn`] + [`IecClient::wait`]：调用方自己在进程运行期间驱动
//!   别的协议（PTC 的 bootstrap 控制通道走 fd 3），跑完再收尸。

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

/// 一次 shell 命令的结果（stdout/stderr 已合并）。
pub struct ShellOutcome {
    pub output: String,
    /// 进程退出码；被信号终止时为 128+signal。
    pub exit_code: i32,
    pub truncated: bool,
}

/// 一次 argv 调用的结果（stdout/stderr 分开）。
pub struct SplitOutcome {
    pub stdout: String,
    pub stderr: String,
    pub exit_code: i32,
    pub truncated: bool,
    /// 超时被杀：调用方据此把输出当“部分结果”而不是错误。
    pub timed_out: bool,
}

/// 已经起来的子进程：控制通道 + 两条输出管道。
pub struct Spawned {
    pub pid: u32,
    stream: UnixStream,
    out: Option<std::fs::File>,
    err: Option<std::fs::File>,
}

pub struct IecClient {
    socket: String,
}

/// 连接 IEC socket；运行时可能还在后台准备（宿主把 ensure 挪出了启动路径），
/// 短时间内轮询等待而不是直接失败。
fn connect_with_retry(socket: &str, deadline: std::time::Duration) -> std::io::Result<UnixStream> {
    let start = std::time::Instant::now();
    loop {
        match UnixStream::connect(socket) {
            Ok(stream) => return Ok(stream),
            Err(error) => {
                let transient = matches!(
                    error.kind(),
                    std::io::ErrorKind::NotFound | std::io::ErrorKind::ConnectionRefused
                );
                if !transient || start.elapsed() >= deadline {
                    return Err(error);
                }
                std::thread::sleep(std::time::Duration::from_millis(50));
            }
        }
    }
}

impl IecClient {
    pub fn new(socket: impl Into<String>) -> Self {
        Self {
            socket: socket.into(),
        }
    }

    /// 执行一条 shell 命令，合并 stdout/stderr 返回。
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
        // argv 由 IEC 侧拼装：它需要一个 shell，让 `-lc` 语义（管道、
        // 重定向、通配符）由 mksh 提供，而不是我们解析。
        let argv = ["sh".to_string(), "-lc".to_string(), command.to_string()];
        let mut spawned = self.spawn(&argv, cwd, &base_env(), Vec::new(), None, timeout)?;
        let deadline = Instant::now() + timeout;
        let readers = Readers::start(
            spawned.out.take(),
            spawned.err.take(),
            max_output,
            max_output / 4,
        );

        let exit_code = self
            .wait(&mut spawned.stream, spawned.pid, deadline)
            .map_err(|error| {
                // 超时或控制通道异常：子进程可能还在跑（死循环、长命令）。
                // IEC 协议没有 kill 操作，同 UID 下 `SIGKILL` 是唯一兜底；
                // 失败也无妨，至少当前工具调用已经返回。
                kill(spawned.pid);
                io::Error::new(
                    error.kind(),
                    format!("command did not finish within the timeout: {error}"),
                )
            })?;

        let (out_bytes, err_bytes, truncated) = readers.drain(Duration::from_secs(1));
        let mut collected = out_bytes;
        if !err_bytes.is_empty() {
            if !collected.is_empty() && !collected.ends_with(b"\n") {
                collected.push(b'\n');
            }
            collected.extend_from_slice(&err_bytes);
        }

        Ok(ShellOutcome {
            output: String::from_utf8_lossy(&collected).into_owned(),
            exit_code,
            truncated,
        })
    }

    /// 直接执行 argv（不经过 shell），stdout/stderr 分开返回。
    ///
    /// 与桌面端的 `Command::new(prog).args(argv)` 等价：没有引号/转义问题，
    /// `-c <script>` 这种大参数也能原样传过去。
    ///
    /// 超时不返回错误：杀掉子进程后把已经收到的输出当作结果交回（`timed_out`
    /// 置真），与桌面后端的“部分输出 + 超时提示”一致。
    pub fn run_argv(
        &self,
        argv: &[String],
        cwd: &str,
        max_output: usize,
        timeout: Duration,
    ) -> io::Result<SplitOutcome> {
        let mut spawned = self.spawn(argv, cwd, &base_env(), Vec::new(), None, timeout)?;
        let deadline = Instant::now() + timeout;
        let readers = Readers::start(
            spawned.out.take(),
            spawned.err.take(),
            max_output,
            max_output,
        );

        let (exit_code, timed_out) = match self.wait(&mut spawned.stream, spawned.pid, deadline) {
            Ok(code) => (code, false),
            Err(error) if error.kind() == io::ErrorKind::TimedOut => {
                kill(spawned.pid);
                (-1, true)
            }
            Err(error) => {
                kill(spawned.pid);
                return Err(error);
            }
        };

        // 被杀的进程不会体面退出：给它一个短窗口把管道里的尾巴收完。
        let grace = if timed_out {
            Duration::from_millis(200)
        } else {
            Duration::from_secs(1)
        };
        let (out_bytes, err_bytes, truncated) = readers.drain(grace);
        Ok(SplitOutcome {
            stdout: String::from_utf8_lossy(&out_bytes).into_owned(),
            stderr: String::from_utf8_lossy(&err_bytes).into_owned(),
            exit_code,
            truncated,
            timed_out,
        })
    }

    /// 起一个子进程，把 stdio 接到管道上，`extra` 里的 fd 按各自的 target 号
    /// 交给子进程（PTC 用它把控制 socket 传成 fd 3）。
    pub fn spawn(
        &self,
        argv: &[String],
        cwd: &str,
        env: &[String],
        extra: Vec<(OwnedFd, u32)>,
        stdio: Option<(OwnedFd, OwnedFd)>,
        timeout: Duration,
    ) -> io::Result<Spawned> {
        // stdio 可以被调用方接管（PTC 用：fd 0/1 接同一个 socketpair，走
        // bootstrap 的 stdio 控制模式）。不接管时 stdin 给 /dev/null——
        // 命令不读交互输入。
        let (stdin, out_w, out_r) = match stdio {
            Some((stdin, stdout)) => (stdin, stdout, None),
            None => {
                let stdin = std::fs::OpenOptions::new().read(true).open("/dev/null")?;
                let (out_r, out_w) = pipe()?;
                (stdin.into(), out_w, Some(out_r))
            }
        };
        // 三个**各自独立**的 fd：SCM_RIGHTS 里重复的 fd 会让服务端的
        // fd_count 与 target 表对不上（参考实现同样是三条独立管道）。
        let (err_r, err_w) = pipe()?;

        let mut targets: Vec<u32> = vec![0, 1, 2];
        let mut raw: Vec<RawFd> = vec![stdin.as_raw_fd(), out_w.as_raw_fd(), err_w.as_raw_fd()];
        // extra 的所有权要活到 sendmsg 之后。
        let mut keep: Vec<OwnedFd> = Vec::with_capacity(extra.len());
        for (fd, target) in extra {
            targets.push(target);
            raw.push(fd.as_raw_fd());
            keep.push(fd);
        }

        let mut stream = connect_with_retry(&self.socket, std::time::Duration::from_secs(5))?;
        stream.set_read_timeout(Some(timeout))?;
        stream.set_write_timeout(Some(timeout))?;

        let request = encode_execute(argv, cwd, env, &targets);
        send_frame(&mut stream, OP_EXECUTE, &request, &raw)?;
        let pid = recv_pid(&mut stream)?;

        // 父进程这侧的写端必须关掉，否则读端永远等不到 EOF。
        drop(out_w);
        drop(err_w);
        drop(keep);
        drop(stdin);

        Ok(Spawned {
            pid,
            stream,
            out: out_r.map(std::fs::File::from),
            err: Some(std::fs::File::from(err_r)),
        })
    }

    /// 收尾：等进程退出（到 `deadline` 还没退就杀），再收完两条管道。
    ///
    /// PTC 用：协议驱动的循环先跑完，这里只负责把子进程埋了并取回
    /// stdout/stderr（bootstrap 的 traceback 走 stderr）。
    pub fn reap(
        &self,
        spawned: &mut Spawned,
        deadline: Instant,
        grace: Duration,
    ) -> (i32, Vec<u8>, Vec<u8>, bool) {
        let readers = Readers::start(
            spawned.out.take(),
            spawned.err.take(),
            4 * 1024 * 1024,
            4 * 1024 * 1024,
        );
        let code = match self.wait(&mut spawned.stream, spawned.pid, deadline) {
            Ok(code) => code,
            Err(_) => {
                kill(spawned.pid);
                -1
            }
        };
        let (out, err, truncated) = readers.drain(grace);
        (code, out, err, truncated)
    }

    /// 等待进程结束（`OP_WAIT` 是轮询语义）。
    ///
    /// `exec/shim.c` 的 state 只有 1 才表示退出，0 表示仍在运行；只问一次就把
    /// 状态当退出码会把长命令误判成瞬时成功。
    pub fn wait(&self, stream: &mut UnixStream, pid: u32, deadline: Instant) -> io::Result<i32> {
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

/// 杀掉一个 IEC 子进程。
///
/// `pid > 0` 是硬性护栏：POSIX 里 `kill(0, SIGKILL)` 会杀掉**当前进程组**
/// （宿主 App 自己也在里面）。
pub fn kill(pid: u32) {
    if let Ok(raw) = i32::try_from(pid)
        && raw > 0
    {
        // SAFETY: pid 来自 IEC 的 exec 应答，与宿主同一 PID 命名空间。
        unsafe {
            libc::kill(raw, libc::SIGKILL);
        }
    }
}

fn base_env() -> Vec<String> {
    // PATH 必须是 fake root **内** 的路径：IEC 会把它重写到 fake root 下
    // （UnderFakeRoot）。写成宿主绝对路径会被二次加前缀，反而找不到
    // launcher。参考实现的默认值同样是 /usr/bin:/bin。
    //
    // TLS 信任链：curl / git / python 三套 OpenSSL 客户端在设备上原本
    // **一个可用信任库都没有**——前两个把编译期默认路径定在了构建机
    // （`/home/a1519/iec-build/build/openssl/ssl/cert.pem`），python 的
    // `ssl.get_default_verify_paths()` 直接返回 `None None`；而 IEC 子进程的
    // `/etc` 又被映射进假根，`/etc/security/certificates` 落到的是一份不存在的
    // 目录。于是每次握手都在最后一步报 `(60) unable to get local issuer
    // certificate`，看起来像“证书不对”，实际是“没告诉它去哪找”。
    //
    // 这里把三条绑定链路一次接上：
    //   * SSL_CERT_DIR / GIT_SSL_CAPATH → 系统信任库。`/system` 不在假根映射
    //     范围内，子进程能直接读到那 125 张哈希命名的 PEM；零复制、跟随系统更新。
    //   * SSL_CERT_FILE / CURL_CA_BUNDLE / GIT_SSL_CAINFO → 随包 bundle。
    //     内嵌根证书由 IEC 服务启动时铺到假根内 `/usr/share/git-core/cacert.pem`，
    //     作为系统目录不可读时的兜底。
    //
    // 两套变量名都必须给：git 的 libcurl 带了编译期 CAINFO，**不认**
    // SSL_CERT_FILE / SSL_CERT_DIR / CURL_CA_BUNDLE，只认自己的 GIT_SSL_CAINFO /
    // GIT_SSL_CAPATH；python 只认 SSL_CERT_FILE / SSL_CERT_DIR。
    let system_certs = "/system/etc/security/certificates";
    let bundled = "/usr/share/git-core/cacert.pem";
    let mut env = vec![
        "PATH=/bin:/usr/bin".to_string(),
        "HOME=/".to_string(),
        format!("IEC_JOB=mink-{}", std::process::id()),
        format!("SSL_CERT_DIR={system_certs}"),
        format!("GIT_SSL_CAPATH={system_certs}"),
        format!("SSL_CERT_FILE={bundled}"),
        format!("CURL_CA_BUNDLE={bundled}"),
        format!("GIT_SSL_CAINFO={bundled}"),
    ];
    // 标准库与三方包的搜索路径。
    //
    // 以前这层由 `native/pycmd.c` 在子进程里补：它读 `MINK_NATIVE_PYTHON_STDLIB`
    // 再 `setenv("PYTHONPATH", …)`。宿主把 launcher 换成
    // `libpython.so:Py_BytesMain` 之后那个包装器不再参与，`import numpy` 就
    // 全部退回 `ModuleNotFoundError`——包本身一直在，只是没人把路径交给它。
    //
    // 注意本函数是**白名单**：子进程不继承宿主环境，`init()` 里
    // `set_var("MINK_NATIVE_PYTHON_STDLIB")` 不会自动传下去，必须在这里显式转发。
    if let Ok(pythonpath) = std::env::var("MINK_NATIVE_PYTHON_STDLIB")
        && !pythonpath.trim().is_empty()
    {
        env.push(format!("PYTHONPATH={pythonpath}"));
    }
    env
}

/// 两条输出管道的读线程。
///
/// 不能只在 EOF 时一次性回传——后台子进程（`cmd &`）会继承写端并长期持有，
/// 等 EOF 会把“命令已结束”变成“永远拿不到输出”。
struct Readers {
    rx: std::sync::mpsc::Receiver<(u8, Vec<u8>, bool, bool)>,
    handles: Vec<std::thread::JoinHandle<()>>,
    /// 实际起了几条读线程：PTC 只接管 stderr 时只有一条，不能按两条等。
    streams: usize,
}

impl Readers {
    fn start(
        out: Option<std::fs::File>,
        err: Option<std::fs::File>,
        cap_out: usize,
        cap_err: usize,
    ) -> Self {
        let (tx, rx) = std::sync::mpsc::channel::<(u8, Vec<u8>, bool, bool)>();
        let mut handles = Vec::new();
        let mut streams = 0;
        if let Some(out) = out {
            let tx = tx.clone();
            handles.push(std::thread::spawn(move || read_stream(out, cap_out, 0, tx)));
            streams += 1;
        }
        if let Some(err) = err {
            handles.push(std::thread::spawn(move || read_stream(err, cap_err, 1, tx)));
            streams += 1;
        }
        Self {
            rx,
            handles,
            streams,
        }
    }

    /// 进程退出后再给输出一个有界收尾窗口。
    fn drain(mut self, grace: Duration) -> (Vec<u8>, Vec<u8>, bool) {
        let deadline = Instant::now() + grace;
        let mut out = Vec::new();
        let mut err = Vec::new();
        let mut truncated = false;
        let mut done = [false; 2];
        let mut seen = 0usize;
        if self.streams == 0 {
            return (out, err, truncated);
        }
        while seen < self.streams {
            let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
                break;
            };
            match self.rx.recv_timeout(remaining) {
                Ok((stream, chunk, finished, clipped)) => {
                    let slot = if stream == 0 { &mut out } else { &mut err };
                    slot.extend_from_slice(&chunk);
                    truncated |= clipped;
                    if finished {
                        done[stream as usize] = true;
                        seen += 1;
                    }
                }
                Err(_) => break,
            }
        }
        self.handles.clear();
        (out, err, truncated)
    }
}

/// 流式读取一个管道：每读到一段就立刻发给宿主线程。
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
    if body.len() < EXEC_PID_REPLY {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "exec reply named no process".to_string(),
        ));
    }
    Ok(u32::from_be_bytes([body[0], body[1], body[2], body[3]]))
}

/// `OP_EXECUTE` 的请求体。
fn encode_execute(argv: &[String], cwd: &str, env: &[String], targets: &[u32]) -> Vec<u8> {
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
    push_cstr(&mut body, argv.first().map(String::as_str).unwrap_or("sh"));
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
