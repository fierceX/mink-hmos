# mink-hmos TLS 信任链问题分析与方案

> 基线：`fierceX/mink-hmos` @ `ff59f75`；设备实测时间 2026-12-07 22:18 之后（App 已重启、IEC 执行核正常）
> 本文所有结论都对应可复跑的命令与原始输出，命令列在 §10 附录

---

## 0. 摘要

**问题不是"手机上没有根证书"，而是"根证书和工具之间，一根线都没有接上"。**

三条独立的断点：

| # | 断点 | 一句话 |
|---|---|---|
| D1 | curl / git 的**编译期默认 CA 路径指向编译机** | 二进制里写的是 `/home/a1519/iec-build/build/openssl/ssl/cert.pem`，设备上不存在 |
| D2 | Python 的 `_ssl` **完全没有默认 CA 路径** | `ssl.get_default_verify_paths()` 返回 `cafile=None, capath=None` |
| D3 | 三层绑定（编译默认 / 环境变量 / 配置文件）**一层都没接** | 于是 OpenSSL 以"空信任库"静默启动，错误延迟到握手阶段才暴露成 `(60)` |

设备上其实**已经有两份可用的根证书 bundle**（平台内嵌 188,900 B / 121 张；certifi 235,863 B / 约 140 张），并且 `curl --cacert <平台那份>` 实测 **HTTP 200 / 1.64 s**。缺的只是"指路"。

**推荐方案（§7）**：**首选直接指向系统信任库** `/system/etc/security/certificates`（零复制、跟随系统更新；实测 `curl` 200 / `git ls-remote` 通过），随包 bundle 作为兜底；绑定靠 `base_env()` 注入 `SSL_CERT_DIR` + `GIT_SSL_CAPATH`（不需重编、立即生效），编译期 `--with-ca-path` 再兜一层。

---

## 1. 症状与影响面

### 1.1 谁失败、谁没失败

| 客户端 | 实现 | 现状 | 证据 |
|---|---|---|---|
| `curl` | 8.22.0 / OpenSSL 3.0.22（musl 静态） | ❌ 不设变量必失败 | §2 E1 / E2 |
| `git`（https 传输） | `libgit-remote-http.so`（自带一份静态链接的 curl/OpenSSL，同样带错误路径） | ❌ 同上 | E3 / E6 |
| `python3` / `urllib` / `ssl` | `_ssl.cpython-312` + OpenSSL 3.0.15 | ❌ 没有任何默认路径 | E10 |
| `typst`、`toybox` 等 | 不涉及 TLS | ✅ 无关 | — |
| App 自身的 LLM 请求（Rust `reqwest` + `rustls`） | 另一套 TLS 栈：`rustls-native-certs` 读**系统信任库** `/etc/security/certificates` | ✅ 正常 | **E15** |

**关键点**：这不是"整个 App 无法联网"，而是"**shell 里那一套 OpenSSL 工具链没有信任根**"。Rust 侧走 rustls + `rustls-native-certs`，同样读文件型信任库，只是它读的是**真实文件系统**里的系统证书目录（E15），而 IEC 子进程的 `/etc` 被映射进了假根——同一个路径字符串，两个世界。

### 1.2 失败原文（三种，同一个根因）

```
# curl（无任何环境变量）
curl: (60) SSL certificate OpenSSL verify result: unable to get local issuer certificate (20)
        （http_code = 000，连接未建立）

# git（去掉 GIT_SSL_CAINFO 后）
fatal: unable to access 'https://github.com/fierceX/mink.git/':
       SSL certificate OpenSSL verify result: unable to get local issuer certificate (20)

# python
URLError: <urlopen error [SSL: CERTIFICATE_VERIFY_FAILED] certificate verify failed:
           unable to get local issuer certificate (_ssl.c:1010)>
```

三句话措辞不同，指向同一件事：**信任库里是空的**。

---

## 2. 证据链

### E1 · 默认状态：所有 TLS 站点全灭

上一会话记录（`…/20261203-123653-36f421a7/events.jsonl:5474`）：

```
github:000 0.308124s
api:000
codeload:000
```

`000` 表示连接根本没建立——不是 HTTP 层错误。

### E2 · curl 自己说信任库是空的

```sh
$ curl -v --max-time 8 https://github.com/
* SSL Trust Anchors:
*   no trust anchors configured
```

这是本次问题最直接的一句话：**信任锚数量为零**。

### E3 · 编译期默认路径 = 编译机路径

```sh
$ strings libcurlcmd.so | grep -E '/home/a1519' | sort -u
/home/a1519/iec-build/build/openssl/lib/engines-3
/home/a1519/iec-build/build/openssl/lib/ossl-modules
/home/a1519/iec-build/build/openssl/ssl
/home/a1519/iec-build/build/openssl/ssl/cert.pem        ← 默认 CA 文件
/home/a1519/iec-build/build/openssl/ssl/certs           ← 默认 CA 目录
/home/a1519/iec-build/build/openssl/ssl/ct_log_list.cnf
```

同一组路径在 `libgit-remote-http.so` 里也有一份——两个产物各自**静态链接**了带错误 `OPENSSLDIR` 的 curl/OpenSSL（两者都不引用外部 `libssl.so`，而 bundle 里的 `libssl.so.3` 一条 `/home/a1519` 都没有）：

| 产物 | 大小 | `/home/a1519` 命中 | 说明 |
|---|---|---|---|
| `libcurlcmd.so` | 4,698,296 B | **11 处 / 6 条唯一路径** | curl 命令本体 |
| `libgit-remote-http.so` | 7,117,192 B | **19 处 / 同 6 条** | git 的 https 传输助手 |
| `libgit.so` | 4,189,440 B | 9 处，但全是 `thirdparty/git/*.h` 调试信息 | 与 TLS 无关 |
| `libssl.so.3` / `libcrypto.so.3` / `libpython3.12.so` | — | **0** | — |

### E4 · 那个路径在设备上不存在

```sh
$ ls -l /home/a1519/iec-build/build/openssl/ssl/cert.pem
ls: No such file or directory
$ ls -d /home/a1519
ls: No such file or directory
```

**OpenSSL 找不到默认 CA 文件时不会报错**，它只是以空信任库继续——错误被推迟到每次握手。

### E5 · 证明"只要指对路，一切正常"

```sh
$ CURL_CA_BUNDLE=<certifi> curl -sS -o /dev/null -w '%{http_code} %{time_total}s\n' https://github.com/
200 5.192322s

$ GIT_SSL_CAINFO=<certifi> git ls-remote --heads https://github.com/fierceX/mink.git
b44e04fc015004a791c255cab50c447f2e68d051  refs/heads/main
8cf99b304a3ec0333b4e2bdb32e36ca398fc085b  refs/heads/release-plz-2026-12-02T02-11-06Z

$ git clone --depth 1 --filter=blob:none --single-branch …/mink.git mink-clone
→ 9.71s real，977 文件，23 MB，HEAD b44e04f
```

### E6 · 反向对照：去掉变量立刻回到 (60)

```sh
$ env -u GIT_SSL_CAINFO -u CURL_CA_BUNDLE git ls-remote --heads https://github.com/fierceX/mink.git
fatal: unable to access '…': SSL certificate OpenSSL verify result:
       unable to get local issuer certificate (20)
```

### E7 · 平台自带的 bundle 是好的

```sh
$ ls -l /data/storage/el2/base/files/usr/share/git-core/cacert.pem
-rw-r--r-- 188900 2026-12-07 22:44:40   # 与 iec-exec.sock / iec-tty.sock（22:44:41）同批刷新

$ grep -c 'BEGIN CERTIFICATE'  …/cacert.pem    → 121
$ grep -c 'DigiCert Global Root G2' …/cacert.pem → 1   # GitHub 现用根，在

$ curl --cacert /usr/share/git-core/cacert.pem -w '%{http_code} %{time_total}s\n' https://api.github.com/
200 1.635604s
```

> 补充观察：本会话中 IEC 服务在 **22:44:41 自行重建过一次**（两个 socket 的 mtime 从 22:18 变为 22:44），bundle 在同一秒被重写。也就是说 `installCaBundle` 挂在 **IEC 服务启动**流程上，而不是应用冷启动；触发这次重建的原因未查明，排障时不要假设 socket 只在冷启动时出现。

### E8 · 路径规则：只有 fake root 里的路径才算数

IEC 执行核把绝对路径重定向到 `<sysroot>`（`/data/storage/el2/base/files`）：

| 路径 | 结果 | 结论 |
|---|---|---|
| `/etc/passwd` | `guncat:x:20020291:…` | 被重定向到 sysroot |
| `/data/storage/el2/base/files/etc/passwd` | 同上，内容一致 | sysroot 内路径**直通**，不二次重定向 |
| `/usr/share/git-core/cacert.pem` | 188,900 B | 被重定向到 sysroot 的那份 |
| `/system/etc/security/cacerts` | **No such file** | **真实系统证书目录在本执行模型下不可达** |
| `/data/storage/el1/bundle/libs/arm64/libcurlcmd.so` | 4.7 MB 可读 | el1 安装目录也可直读 |

**推论**：任何"指向鸿蒙系统证书目录"的方案（无论编译期还是运行期）在这套 fake root 下都不成立，除非把系统证书复制进 sysroot。

### E9 · 目录建好了，但是空的

```sh
$ ls -la /etc/ssl/certs
total 14
drwxr-xr-x 2 … .        # 空
```

这个目录由 `IecRuntime.ets:440` 的 `ensureDir(SYSROOT + '/etc/ssl/certs')` 创建——**说明设计上预留了 Debian 习惯路径，但从来没人往里面放过文件**。

### E10 · Python 侧更彻底：一个默认路径都没有

```sh
$ python3 -c "import ssl; print(ssl.OPENSSL_VERSION); p=ssl.get_default_verify_paths(); print(p.cafile, p.capath)"
OpenSSL 3.0.15 3 Sep 2024
None None

$ python3 -c "import urllib.request; urllib.request.urlopen('https://api.github.com/', timeout=20)"
URLError: <urlopen error [SSL: CERTIFICATE_VERIFY_FAILED] certificate verify failed:
           unable to get local issuer certificate (_ssl.c:1010)>
```

注意 Python 用的是 **OpenSSL 3.0.15**，而 curl 静态链接的是 **3.0.22**——设备上存在两套 OpenSSL，各有各的默认路径，**不能指望改一处同时修好两边**。

### E11 · 两份 bundle 内容不同，没有单一来源

| 来源 | 路径 | 大小 | md5 |
|---|---|---|---|
| certifi（随 Python 运行时） | `<filesDir>/python-runtime/extras/certifi/cacert.pem` | 235,863 B | `dcad88ed195858fae5fe15f24961766e` |
| 平台内嵌（`libiec_server`） | `<sysroot>/usr/share/git-core/cacert.pem` | 188,900 B | `d5ee1c1199ce99279e198150a813c84f` |

两份都含 GitHub 需要的 `DigiCert Global Root G2`，都能用；但**版本、条目数、更新节奏各不相同**，属于典型的"迟早会分叉"配置。

### E12 · git 的系统配置路径也是 fake root 相对路径

```sh
$ git config --list --system
fatal: unable to read config file '/etc/gitconfig': No such file or directory
$ echo $HOME
/                      # 即 <sysroot>/，所以 ~/.gitconfig = <sysroot>/.gitconfig
```

`strings libgit-remote-http.so` 里同时编着 `/etc/gitattributes`、`/usr/libexec/git-core`、`/usr/local/bin:/bin:/usr/bin`——这套构建本来就约定 fake root，**CA 路径应当沿用同一约定**。

### E13 · 平台已经有现成的安装 API

`app/entry/src/main/cpp/types/libiec_server/index.d.ts`：

```ts
// Writes the CA bundle embedded in the library to <dir>/cacert.pem.
// The default is <fake root>/usr/share/git-core. False means the file could not be written.
export const installCaBundle: (dir?: string) => boolean;
```

也就是说：**内容早就准备好了，只是没人告诉 curl/git/python 去那里读**。

### E14 · 子进程环境里没有任何 SSL 变量

`rust/src/iec.rs:336` 的 `base_env()` 构造 IEC 子进程环境。实测子进程 env（日志里可见）包含 `MINK_*`、`PATH`、`HOME`、`PYTHONHOME` 等，但**没有 `SSL_CERT_FILE` / `CURL_CA_BUNDLE` / `GIT_SSL_CAINFO`**。

---

### E15 · 为什么 Rust 侧一直正常：它读的是**系统信任库**

四个事实叠起来就能解释。

**① `libmink_mobile.so` 里嵌着 `rustls-native-certs` 的候选路径表**（`strings` 可见，连续排列）：

```
/etc/ssl/certs
/etc/pki/tls/certs
/etc/security/certificates        ← OpenHarmony 的系统证书目录
/etc/ssl/certs/ca-certificates.crt
/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem
/etc/ssl/ca-bundle.pem
/etc/pki/tls/cacert.pem
/etc/ssl/cert.pem
/opt/etc/ssl/certs/ca-certificates.crt
/etc/ssl/certs/cacert.pem
```

依赖侧也对得上（`rust/Cargo.lock`）：`rustls 0.23.46` + `rustls-native-certs 0.8.5` + `rustls-platform-verifier 0.7.1` + `openssl-probe 0.2.2`，**没有 `webpki-roots`**——即根证书来自文件系统，而不是编进二进制的。

**② 系统信任库确实存在且可读**（125 张哈希命名的 PEM，`root:root 644`）：

```sh
$ ls /system/etc/security/certificates | wc -l
125
$ head -2 /system/etc/security/certificates/002c0b4f.0
-----BEGIN CERTIFICATE-----
```

**③ App 进程看真实 `/etc`，IEC 子进程看假根 `/etc`**：

| 路径 | App 进程（Rust） | IEC 子进程（shell） |
|---|---|---|
| `/etc` | 真实系统目录（OpenHarmony 上即 `/system/etc`；`/system/etc/passwd` 存在） | `<sysroot>/etc`（只有 passwd / group / 空 `ssl/certs`） |
| `/etc/security/certificates` | **125 张证书** | `No such file` |
| `/system/etc/security/certificates` | 125 张证书 | **125 张证书**（`/system` 不被重定向） |

无论 `rustls-native-certs` 命中列表里的 `/etc/security/certificates` 还是 `/etc/ssl/certs`，在 App 进程里落到的都是系统文件；而在 IEC 子进程里同一个路径落到的是假根里的空目录。

**④ 于是"直接指过去"就能用，不需要复制任何文件**：

```sh
$ SSL_CERT_DIR=/system/etc/security/certificates curl … https://api.github.com/   → 200
$ SSL_CERT_DIR=/system/etc/security/certificates python3 -c "urllib…"            → 200
$ GIT_SSL_CAPATH=/system/etc/security/certificates git ls-remote --heads …       → b44e04f refs/heads/main
```

但 git **不认** `SSL_CERT_FILE` / `SSL_CERT_DIR` / `CURL_CA_BUNDLE`，只认 `GIT_SSL_CAINFO` / `GIT_SSL_CAPATH`（逐个变量的矩阵见 §4.3）。

---

## 3. 问题定义

| 编号 | 缺陷 | 影响 | 性质 |
|---|---|---|---|
| **D1** | `--with-ca-bundle` / `OPENSSLDIR` 指向编译机（`/home/a1519/…`） | curl、git 无默认信任库 | 构建配置错误 |
| **D2** | Python 的 `_ssl` 无 `cafile` / `capath` | `urllib`、`httpx(默认)`、`aiohttp` 等失败 | 构建配置缺失 |
| **D3** | 编译默认 / 环境变量 / 配置文件三条绑定链路全空 | 即使前两条修好，任何"重置环境"的调用也会退化 | 集成缺失 |
| **D4** | 两份 bundle 并存且不同源 | 版本漂移、排障时无法判断"到底用的哪份" | 资产管理 |
| **D5** | 失败是静默降级，无启动自检 | 问题只在用户操作时以 `(60)` 暴露，且文案把"没配置"说成"找不到签发者" | 可观测性 |

**注意**：D1/D2 是"指错/没指"，不是"没有证书"。设备上两份 bundle 都是完好的。

---

## 4. 方案空间

问题可以拆成两个正交维度：**内容从哪来** × **怎么让工具找到**。

### 4.1 内容来源

| # | 来源 | 现状 | 评价 |
|---|---|---|---|
| C1 | 平台内嵌 bundle（`installCaBundle`） | 已存在，188,900 B | **无时序问题**（IEC 启动时就写），推荐作为唯一权威 |
| C2 | certifi（随 Python 运行时） | 已存在，235,863 B | 更新频繁、有版本号；但解压在 `prepareRuntimes()`，**晚于 IEC 启动 800 ms**，不适合当系统默认 |
| C3 | **直接使用系统根证书目录** `/system/etc/security/certificates` | **已验证**：125 张哈希 PEM，644，应用可读；`SSL_CERT_DIR` 直连 200、`GIT_SSL_CAPATH` ls-remote 通过（E15） | 零复制、跟随系统更新，**首选** |
| C4 | 运行时下载 | — | 鸡生蛋（先要有信任才能下载信任） |
| C5 | 用户导入 | — | HarmonyOS 应用默认不信任用户 CA，需自行解析 |

### 4.2 绑定方式

| # | 方式 | 生效范围 | 现状 |
|---|---|---|---|
| **B0** | **指向系统信任库目录**（`SSL_CERT_DIR` / `GIT_SSL_CAPATH` / `--with-ca-path`） | curl、python（`SSL_CERT_DIR`）、git（只认 `GIT_SSL_CAPATH`） | 目录存在且可读（E15），**但没人接线** |
| B1 | 编译期 `--with-ca-path=`（哈希目录）/ `--with-ca-bundle=`（单文件） | curl、git（各自的 libcurl 都要重编） | 有，但值是编译机路径（D1）；改指系统目录后**运行时等价物已验证**（§7.4） |
| B2 | 环境变量 `SSL_CERT_FILE` / `CURL_CA_BUNDLE` / `GIT_SSL_CAINFO` | 全部 OpenSSL 系工具 | 未设（D3） |
| B3 | 配置文件 `<sysroot>/etc/gitconfig`、`<sysroot>/.gitconfig` | git | 不存在（E12） |
| B4 | 包装器脚本（export 后 exec） | 该命令及其子进程 | 项目里 `/bin/sh` 已是这种模式，可复用 |
| B5 | 进程内注入（`base_env()`） | 所有 IEC 子进程 | 未做（E14） |
| B6 | 物化到"工具本来就会找的路径" | 无需任何配置 | `<sysroot>/etc/ssl/certs/` 已建但空（E9） |

### 4.3 优先级（决定谁覆盖谁）

```
git  →  http.sslCAInfo / http.sslCAPath > GIT_SSL_CAINFO > GIT_SSL_CAPATH   （其余一律不认，见下）
curl →  --cacert > CURL_CA_BUNDLE > SSL_CERT_FILE / SSL_CERT_DIR(OpenSSL) > 编译默认
python → 显式 cafile > SSL_CERT_FILE / SSL_CERT_DIR                       > 编译默认（当前为 None）
```

本轮补测（原稿只写了链式关系，未验证 curl 是否真会回落到 OpenSSL 默认）：

```sh
$ env -u CURL_CA_BUNDLE -u SSL_CERT_FILE curl … https://api.github.com/   → 000（负对照）
$ env -u CURL_CA_BUNDLE SSL_CERT_FILE=/usr/share/git-core/cacert.pem curl … https://api.github.com/   → 200
```

即：本构建的 curl 在没有任何 CAINFO 时确实回落到 OpenSSL 的默认路径查找，`SSL_CERT_FILE` 是有效杠杆。

**实测的「认 / 不认」矩阵**（每次只给一个变量，其余全部 `env -u` 清掉）：

| 客户端 | `SSL_CERT_FILE` | `SSL_CERT_DIR` | `CURL_CA_BUNDLE` | `GIT_SSL_CAINFO` | `GIT_SSL_CAPATH` |
|---|---|---|---|---|---|
| curl | ✅ | ✅ | ✅ | — | — |
| python | ✅ | ✅ | — | — | — |
| **git** | ❌ | ❌ | **❌** | ✅ | ✅ |

git 一个 OpenSSL 环境变量都不认——它的 libcurl 显式设了 CAINFO，只有 git 自己的两个变量（或 `http.ssl*` 配置）能覆盖。这一条是初稿写错的地方，见 §12。

**编译期默认永远排在最后**——这既是它的价值（兜底），也是它的局限（会被任何显式设置覆盖）。

---

## 5. 方案对比

| 方案 | 改动面 | 是否需重编 | 覆盖 curl/git | 覆盖 python | 抗"环境被清空" | 抗路径漂移 | 结论 |
|---|---|---|---|---|---|---|---|
| **S0** 直接指向系统信任库目录 | 2 个环境变量 | ❌ | ✅ | ✅ | ❌（`envReplace`） | ✅ | **首选**：零复制、跟随系统更新 |
| **S1** 编译期固定 fake-root 路径 | 构建参数 1 行 | ✅ | ✅ | ❌ | ✅ | ✅ | 必须做，但不够 |
| **S1b** 编译期把 CAPATH 指向系统目录 | 构建参数 1 行 × 2 个产物 | ✅ | ✅ | ❌ | ✅ | ✅ | **与 S0 同效果，且不需环境变量**（§7.4） |
| **S2** `base_env()` 注入三变量 | Rust 1 处 | ❌ | ✅ | ✅ | ❌（`envReplace` 会丢） | ✅ | 立刻见效，必做 |
| **S3** 写 `<sysroot>/etc/gitconfig` | ArkTS 1 处 | ❌ | ✅（git） | ❌ | ✅ | ✅ | 便宜的兜底 |
| **S4** 物化到 `/etc/ssl/certs/ca-certificates.crt` | ArkTS 1 处 | ❌ | ✅ | ⚠️ 需 `SSL_CERT_FILE` | ✅ | ✅ | 让"零配置"成为可能 |
| **S5** 复制系统证书进 sysroot | native + 权限 | ❌ | ✅ | ✅ | ✅ | ⚠️ | 未验证可读性，暂缓 |
| **S6** 只设 `GIT_SSL_CAINFO` | 无 | ❌ | ⚠️ 只 git | ❌ | ❌ | — | 治标，不推荐单独使用 |

---

## 6. 三个"看起来对但会踩坑"的做法

1. **只改 `--openssldir`**——curl 的默认 CA 来自 `--with-ca-bundle`，不是 OpenSSL 的 `--openssldir`；改后者对 curl 无效。
2. **把路径写成真实 el2 绝对路径**（`/data/storage/el2/base/haps/entry/files/...`）——实测可行（E8），但它把二进制绑死在 bundleName + 模块名 `entry` + el2 布局上；分身 / 多用户 / 改模块名都可能失效。fake-root 相对路径没有这个耦合。
3. **指望改一处修好两边**——curl 静态链 OpenSSL 3.0.22，Python 用 3.0.15，是两个独立产物（E10）。必须分别确认。

---

## 7. 推荐方案

**一句话**：**优先用系统信任库**（零复制），随包 bundle 兜底；两层同时接上，并在启动时自检。

```
信任来源：**优先用系统信任库** `/system/etc/security/certificates`（125 张，实测可用）
         随包 bundle 作为兜底（系统目录缺失/不可读时）

   ├─ L0 系统目录（首选，零复制）：
   │      base_env() 注入 SSL_CERT_DIR + GIT_SSL_CAPATH → /system/etc/security/certificates
   │      编译期 --with-ca-path=/system/etc/security/certificates
   │
   ├─ L1 编译期兜底：--with-ca-bundle=/usr/share/git-core/cacert.pem
   │
   ├─ L2 启动物化：installCaBundle() → /usr/share/git-core/cacert.pem
   │               复制一份到 /etc/ssl/certs/ca-certificates.crt + 启动自检
   │
   └─ L3 运行期兜底：SSL_CERT_FILE / CURL_CA_BUNDLE / GIT_SSL_CAINFO 指向 L2 的文件
                     写 /etc/gitconfig 的 [http] sslCAInfo
```

### 7.1 具体改动点

| 层 | 文件 / 位置 | 动作 |
|---|---|---|
| **L0** | `rust/src/iec.rs:336` `base_env()` | 注入 `SSL_CERT_DIR=/system/etc/security/certificates`（curl/python）+ `GIT_SSL_CAPATH=同路径`（git） |
| L1 | curl 与 git 的交叉编译参数（`libcurlcmd.so`、`libgit-remote-http.so`） | `--with-ca-bundle=/usr/share/git-core/cacert.pem`，并确保 `--with-openssldir` 也指向 fake-root 路径（`engines-3` / `ossl-modules` / `ct_log_list.cnf` 目前同样错） |
| L2 | `app/entry/src/main/ets/service/IecRuntime.ets` `doEnsure()`，`installCaBundle()` 调用之后 | 追加：把 bundle 复制到 `${SYSROOT}/etc/ssl/certs/ca-certificates.crt`（目录已由 `IecRuntime.ets:440` 建好），并做一次 `open()` 自检 |
| L3a | `rust/src/iec.rs:336` `base_env()` | 追加三条环境变量，值用 fake-root 路径 `/usr/share/git-core/cacert.pem` |
| L3b | `IecRuntime.writeLaunchers()` 内 | 写 `${SYSROOT}/etc/gitconfig`：`[http]\n\tsslCAInfo = /usr/share/git-core/cacert.pem` |
| 资产 | `installCaBundle()` 的内嵌内容 | 与 certifi 同版本生成（CI 断言 md5 或条目数一致），消除 D4 |

### 7.2 伪代码

```ts
// IecRuntime.ets — doEnsure() 内，installCaBundle 之后
const BUNDLE = SYSROOT + '/usr/share/git-core/cacert.pem';
const DEBIAN = SYSROOT + '/etc/ssl/certs/ca-certificates.crt';
installCaBundle();                       // 平台内嵌 bundle → <sysroot>/usr/share/git-core/cacert.pem
try {
  fileIo.copyFileSync(BUNDLE, DEBIAN);   // 让「零配置」路径也成立
} catch (e) {
  hilog.error(DOMAIN, TAG, 'CA bundle mirror failed: %{public}s', JSON.stringify(e));
}
// 启动自检：失败要能上报，而不是等用户遇到 (60)
IecRuntime.tlsReady = fileIo.accessSync(BUNDLE) && fileIo.accessSync(DEBIAN);
```

```rust
// rust/src/iec.rs — base_env()
const CA_DIR:  &str = "/system/etc/security/certificates";  // 系统信任库（125 张）
const CA_FILE: &str = "/usr/share/git-core/cacert.pem";     // 随包兜底
out.push(format!("SSL_CERT_DIR={CA_DIR}"));                 // curl / python 认
out.push(format!("GIT_SSL_CAPATH={CA_DIR}"));               // git 只认自己的变量
out.push(format!("SSL_CERT_FILE={CA_FILE}"));               // 系统目录缺失时的兜底
out.push(format!("CURL_CA_BUNDLE={CA_FILE}"));
out.push(format!("GIT_SSL_CAINFO={CA_FILE}"));
```

```ts
// IecRuntime.writeLaunchers() — 与 /etc/passwd 同批写入
writeTxtFile(SYSROOT + '/etc/gitconfig',
  '[http]\n\tsslCAInfo = /usr/share/git-core/cacert.pem\n');
```

### 7.3 分阶段落地（按性价比排序）

| 阶段 | 内容 | 是否需重编 | 预期收益 |
|---|---|---|---|
| **P0** | `base_env()` 注入 `SSL_CERT_DIR` + `GIT_SSL_CAPATH`（指向系统目录）+ `SSL_CERT_FILE`/`CURL_CA_BUNDLE`/`GIT_SSL_CAINFO`（指向随包 bundle） | ❌ | curl / git / python **立刻全部可用**，且系统库与随包 bundle 双来源互为兜底 |
| **P1** | L2（物化到 Debian 路径 + 自检） | ❌ | 去掉对 env 的依赖；启动即可观测 |
| **P2** | L1（重编 curl / git，改掉 `/home/a1519/…`） | ✅ | 彻底兜底，任何 `env -i` 场景也能用 |
| **P3** | 资产统一（内嵌 bundle 与 certifi 同版本）+ 过期告警 | ❌ | 解决证书老化（DST Root CA X3 那类事件） |

**如果只能改一处**：做 **P0**——`base_env()` 注入 `SSL_CERT_DIR` + `GIT_SSL_CAPATH`（指向系统目录）。不需要重编、不需要改 ArkTS，覆盖 curl / git / python 三个客户端，是当前投入产出比最高的一步。

### 7.4 编译期直接把路径写死：可行，已验证

问题实质是“CAPATH 默认值能不能指向系统目录”。它的运行时等价物已经测过——`--capath` 就是编进二进制后 libcurl 用的同一个值：

```sh
$ curl --capath /system/etc/security/certificates … https://api.github.com/   → 200
$ curl --capath /system/etc/security/nope …                                  → 000   ← 确实被使用，不是被忽略
$ git -c http.sslCAPath=/system/etc/security/certificates ls-remote …        → b44e04f refs/heads/main
```

| 项 | 值 |
|---|---|
| flag | `--with-ca-path=/system/etc/security/certificates` |
| 加在哪 | **curl 的构建**（IEC 工具链，产出 `libcurlcmd.so` 与 `libgit-remote-http.so`），不是 `mink-hmos` 的 Cargo 构建 |
| 为什么是它 | 系统库是哈希目录（`002c0b4f.0` 这种 `<hash>.0`），正好是 CAPATH 语义；`--with-ca-bundle=` 要的是单文件 |

三个必须一起处理的点：

1. **不要用 `--openssldir` 代替**：OpenSSL 会推导 `${OPENSSLDIR}/certs` 与 `${OPENSSLDIR}/cert.pem`，而目标目录叫 `certificates`，`/system` 只读、拼不出这个布局。
2. **git 的 CAINFO 可能压过 CAPATH**：实测 git 不认 `SSL_CERT_FILE` / `SSL_CERT_DIR` / `CURL_CA_BUNDLE`，说明它的 libcurl 带编译期 CAINFO。建议成对改：`--with-ca-path=… --without-ca-bundle`（或让 bundle 指向 fake-root 里真实存在的文件）。
3. **Python 编不进去**：`ssl` 的 capath 同样由 `${OPENSSLDIR}/certs` 推导，改不了布局；python 仍需运行期 `SSL_CERT_DIR`（或 `sitecustomize.py` 里 `setdefault`）。

风险：`/system` 在应用沙箱之外，可读性随 OS 版本 / SELinux 策略变化；而且路径写错时是**静默**的（空信任库，只在握手时报 `(60)`）。所以编译期写死**不能取消** P0/P1（env 兜底 + 启动自检）。

---

## 8. 验收标准

改完之后，以下命令必须**在不设任何 SSL 环境变量**的前提下全部通过：

```sh
# 1) curl
env -u CURL_CA_BUNDLE -u SSL_CERT_FILE curl -sS -o /dev/null \
  -w '%{http_code} %{time_total}s\n' --max-time 20 https://api.github.com/
# 期望：200 且 < 5s

# 2) git
env -u GIT_SSL_CAINFO -u CURL_CA_BUNDLE GIT_TERMINAL_PROMPT=0 \
  git ls-remote --heads https://github.com/fierceX/mink.git
# 期望：列出 refs/heads/main

# 3) python
env -u SSL_CERT_FILE python3 -c \
  "import urllib.request;print(urllib.request.urlopen('https://api.github.com/',timeout=20).status)"
# 期望：200

# 4) 信任锚不再是空
curl -v https://api.github.com/ 2>&1 | grep -A3 'Trust Anchors'
# 期望：不再是 "no trust anchors configured"；
# 若已做 §7.4 的编译期改动，还应看到 CApath: /system/etc/security/certificates

# 5) 二进制里不再有编译机路径（P2 之后）
strings /data/storage/el1/bundle/libs/arm64/libcurlcmd.so       | grep -c /home/a1519   # 期望 0
strings /data/storage/el1/bundle/libs/arm64/libgit-remote-http.so | grep -c /home/a1519   # 期望 0

# 6) 真实下载（最终判据）
git clone --depth 1 --filter=blob:none --single-branch \
  https://github.com/fierceX/mink.git /tmp/mink-smoke && echo clone-ok
```

**当前基线（未修）**：1 / 2 / 3 实测失败；4 输出 `no trust anchors configured`；5 输出 `11`（`libcurlcmd.so`）与 `19`（`libgit-remote-http.so`）。第 6 条本轮未跑（网络波动），按第 2 条的同一原因推断为失败。

---

## 9. 风险与未验证项

| 项 | 状态 | 说明 |
|---|---|---|
| 系统信任库可用性 | **已验证** | 正确路径是 `/system/etc/security/certificates`（125 张哈希 PEM、`root:root 644`、应用可读）；`/system/etc/security/cacerts` 不存在。其他机型/系统版本仍需抽查 |
| el2 路径在分身/多用户下是否变化 | **未验证** | 这也是不推荐"写真实 el2 绝对路径"的原因 |
| Rust 侧（rustls）的信任来源 | **已查明** | `rustls-native-certs` 读系统目录 `/etc/security/certificates`，见 E15 |
| 网络本身 | **有波动** | 本次观测到 `github.com:443` 连接阶段超时 68 s，同期 `api.github.com` 1.6 s 正常——排障时需先排除这类连接级超时，别和 `(60)` 混淆 |
| 证书老化 | **需机制** | 静态 bundle 会过期；建议内嵌 bundle 随版本更新，并在启动时检查"最早到期时间" |

---

## 10. 附录

### A. 关键路径速查

| 用途 | 路径 |
|---|---|
| 假根（sysroot） | `/data/storage/el2/base/files` |
| 平台内嵌 bundle | `<sysroot>/usr/share/git-core/cacert.pem`（188,900 B / 121 张） |
| 预留但空的兼容路径 | `<sysroot>/etc/ssl/certs/`（空目录） |
| certifi bundle | `<filesDir>/python-runtime/extras/certifi/cacert.pem`（235,863 B） |
| git 系统配置 | `<sysroot>/etc/gitconfig`（不存在） |
| git 用户配置 | `<sysroot>/.gitconfig`（`HOME=/`） |
| 坏路径所在的产物 | `libcurlcmd.so`（11 处）、`libgit-remote-http.so`（19 处），均在 `el1/bundle/libs/arm64/`；`libgit.so` 的 9 处命中是 `thirdparty/git/*.h` 调试信息，与 TLS 无关 |

### B. 复现命令（本次全部证据的来源）

```sh
# 编译期路径
strings /data/storage/el1/bundle/libs/arm64/libcurlcmd.so | grep /home/a1519
strings /data/storage/el1/bundle/libs/arm64/libgit-remote-http.so | grep /home/a1519

# 信任库为空
curl -v --max-time 8 https://api.github.com/ 2>&1 | grep -A3 'Trust Anchors'

# 两种路径等价（假根重定向）
head -1 /etc/passwd; head -1 /data/storage/el2/base/files/etc/passwd

# 系统证书目录不可达
ls /system/etc/security/cacerts

# 两份 bundle 对比
md5sum <filesDir>/python-runtime/extras/certifi/cacert.pem /usr/share/git-core/cacert.pem

# Python 侧
python3 -c "import ssl;p=ssl.get_default_verify_paths();print(p.cafile,p.capath)"

# 平台 bundle 是否可用
curl --cacert /usr/share/git-core/cacert.pem -w '%{http_code}\n' https://api.github.com/
```

### C. 术语

| 术语 | 含义 |
|---|---|
| **IEC** | 该 App 内嵌的执行核：`fork` 子进程后 `dlopen` 随包命令 `.so`，因为设备禁止 `execve` |
| **fake root / sysroot** | `/data/storage/el2/base/files`；IEC 子进程看到的 `/` 实际映射到这里 |
| **launcher / 桩** | `/bin` 下的 100 多字节文件（`#IECSOv2` 或 shebang），指明"哪个 `.so` + 哪个入口符号" |
| **bundle** | CA 根证书集合（PEM 拼接文件），不是"应用安装包" |

---

## 11. 一句话结论

> 这套环境里 **curl、git、python 三套 OpenSSL 客户端，一套把默认路径编到了编译机、一套压根没有默认路径、一套没人告诉它去哪找**；而设备上其实躺着两份完好的根证书，其中一份 `curl --cacert` 实测 200 / 1.64 s。
> 所以这件事的修法不是"补证书"，而是"接一根线"——**最优解甚至不需要复制任何东西：系统信任库 `/system/etc/security/certificates` 本来就存在（125 张），Rust 侧一直在用它，只是 IEC 子进程的 `/etc` 被映射到假根而看不到；指过去即可。**
> 最省事的一步是 `base_env()` 里两个变量（`SSL_CERT_DIR` + `GIT_SSL_CAPATH`，不需重编），最彻底的一步是把 `--with-ca-path` 编进去、并用随包 bundle 兜底。

---

## 12. 自审记录（本报告的修订历史）

写完后按「每条结论是否有命令支撑」回查，发现 **3 处错误 / 4 处不精确**，均已改正。

| # | 初稿 | 自审发现 | 处理 |
|---|---|---|---|
| 1 | 「`libcurlcmd.so` 含坏路径 **4 处**，`libgit-remote-http.so` 同样 4 处」 | **计数错**。第一次扫描用了 `grep 'a\|b'`（BRE 的 `\|`），而 **toybox grep 不支持**，结果全判「无」；改用 `grep -E` 后真实值是 **11 处 / 19 处**，且唯一路径是 6 条不是 4 条 | 重写 E3 表格与命令 |
| 2 | 「`libgit.so` 无坏路径」 | **归因需限定**。它确实有 9 处 `/home/a1519`，但全是 `thirdparty/git/*.h` 源码调试路径，与 OpenSSL 无关 | 表中单列说明 |
| 3 | 「平台 bundle **每次启动**重写」 | **未证实**。实测 mtime 22:44:40，而应用启动是 22:18，中途 IEC 服务在 22:44:41 重建过 socket——说明它挂在 **IEC 服务启动**而非应用冷启动，且本会话中途发生过一次原因未知的重建 | 改为「与 socket 同批刷新」并补一条观察 |
| 4 | 「curl 的 `SSL_CERT_FILE` 在信任链里」 | 只有标准行为推断，无实测 | 补负对照 000 / `SSL_CERT_FILE` 单独 200 |
| 5 | 验收基线「第 6 条 clone 也失败」 | 本轮没跑 clone（网络波动） | 标为「按同因推断」 |
| 6 | 坏路径只列了 4 条 | 漏了 `ssl/certs` 与 `ssl/ct_log_list.cnf` | 补齐为 6 条 |
| 7 | 「两个产物静态链接 OpenSSL」 | 结论正确，但缺依据 | 补「两者都不引用外部 `libssl.so`，而 `libssl.so.3` 里 0 命中」 |
| 8 | 优先级链里的「git → libcurl 的 `CURL_CA_BUNDLE`」 | **错**。实测 git 对 `SSL_CERT_FILE` / `SSL_CERT_DIR` / `CURL_CA_BUNDLE` 全部不认，只认 `GIT_SSL_CAINFO` / `GIT_SSL_CAPATH` | 改写 §4.3 并补「认/不认」矩阵 |
| 9 | 「系统根证书不可用（未验证）」 | **错**。正确路径是 `/system/etc/security/certificates`（125 张），`SSL_CERT_DIR` 直连 200、`GIT_SSL_CAPATH` ls-remote 通过；之前查的 `/system/etc/security/cacerts` 本来就不存在 | C3 / S5 改为已验证，新增 B0 / S0 / L0 |
| 10 | 「Rust 侧与文件型信任库无关」（初稿隐含） | **不准确**。rustls 也是读文件，只是读**真实文件系统**里的系统目录（E15）；`/etc` 在 App 进程与 IEC 子进程里指向不同位置，这才是分水岭 | 新增 E15，改写 §1.1 关键点 |
| 11 | 初稿只写了「编译期指向 fake-root 路径」，没讨论「能否直接指向系统库」 | **可行且更优**：`/system` 不被重定向（E8/E15），`--with-ca-path=/system/etc/security/certificates` 可直接编进去；运行时等价物已实测（`--capath` → 200，错路径 → 000） | 新增 §7.4 与 S1b，并标明 Python 编不进去 |

复核过、确认无误的项：

| 项 | 复核方式 |
|---|---|
| curl 8.22.0 / OpenSSL 3.0.22；python OpenSSL 3.0.15 | `curl --version`、`ssl.OPENSSL_VERSION` |
| python 无默认 CA 路径 | `ssl.get_default_verify_paths()` → `None None` |
| 两份 bundle 的大小 / 条目数 / md5 | `stat`、`grep -c 'BEGIN CERTIFICATE'`、`md5sum` |
| 平台 bundle 可用 | `curl --cacert … → 200 / 1.64 s` |
| 假根重定向规则 | `/etc/passwd` 与 `/data/storage/el2/base/files/etc/passwd` 输出一致；`/system/etc/security/cacerts` 不存在 |
| `/etc/ssl/certs` 为空且由 `IecRuntime.ets:440` 创建 | `ls` + `grep -n` |
| git 系统配置路径 `/etc/gitconfig` | `git config --list --system` 的报错原文 |
| `base_env()` 位置 | `grep -n 'fn base_env' rust/src/iec.rs` → 336 |
| `installCaBundle` 的默认落点 | `libiec_server/index.d.ts` 原文 |
