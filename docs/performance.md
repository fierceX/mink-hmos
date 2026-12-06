# 性能评估

> 更新日期：2026-12-06

测量对象：`com.fiercex.mink` release 构建（release ArkTS + release Rust，debug 证书）。
设备：VOL-AL00 / HarmonyOS 7.0.0.115(SP10C00E100R5P6) / API 26。

数字都是 `hdc` 实测，不是估算。口径写在每一节前面——**这组数只在给定口径下成立**，
换构建方式或换测量起止点就不可比。

## 结论

- **进程创建到 `onFirstContentfulPaint` 回调 964 ms**（p50，n=10，最大 982 ms）。
- **这个回调不等于用户看到画面的时刻**。实测回调比页面真正绘制晚约 320 ms（推导值，
  见 1.3），所以真正绘制在进程创建后约 **650 ms**。对外报「1 秒内启动」时要说明
  用的是哪个口径——两个数字差三分之一秒。
- **安装/升级后第一次启动约 1.1 s**，会超过 1 秒（IEC launcher 缓存失效）。
- **release 相对 debug 没有可测的启动收益**：两轮数据在可比节点上最多差 5 ms，
  在噪声内。瓶颈不在 ArkTS 层。
- **压前端字节对启动无效**：启动图 1.28 MB → 1.06 MB（−17.6%），FCP 变化
  只有 ±9 ms，在噪声内。前端 JS 的传输 + 求值合计只有 ~52 ms。
- 空闲前台：**0.52% 单核**、RSS 194 MB、82 线程、不持 wakelock。系统自带的逐应用
  耗电分 672，同期桌面 3950、微信 3286。

## 一、冷启动

### 1.1 口径

| 项 | 取值 |
|---|---|
| 起点 | 进程创建（hilog 中该 pid 的首行，appspawn 阶段） |
| 终点 | `onFirstContentfulPaint` 回调（**不等于用户看到画面的时刻**，见 1.3） |
| 触发 | `aa force-stop` → `aa start -b com.fiercex.mink -a EntryAbility` |
| 构建 | `devecocli run --build-mode release` |
| 设备状态 | 解锁、亮屏，load average 12.6–14.7 |
| IEC 运行时 | 已预热（`iec:done warm=true`） |
| 样本 | n=10，p50 / p90 / min–max |

**这不是设备冷启动**：`libmink_mobile.so`（19.9 MB）与 `libtypst.so`（32 MB）的页缓存、
ArkWeb 的磁盘缓存都是热的。清页缓存需要 root，本机做不到——设备重启后的首次启动会
明显更慢，本文没有那个数。

### 1.2 结果

| 区间 | p50 | p90 | min–max |
|---|---:|---:|---:|
| 进程创建 → ability:onCreate ※ | 83 | — | — |
| onCreate → windowStageCreate | 112 | 126 | 110–127 |
| → aboutToAppear | 174 | 186 | 169–187 |
| → server:ready | 202 | 215 | 193–218 |
| → web:pageBegin | 418 | 439 | 402–439 |
| → web:pageEnd | 482 | 497 | 464–499 |
| → 首次内容绘制（回调） | **881** | **897** | 864–898 |
| **进程创建 → 首次内容绘制（回调）** | **964** | **980** | 947–982 |

（`onCreate` 之后各行是「onCreate → 该节点」的累计值，不是相邻两行之差。）

同日重复一轮 n=10：`aboutToAppear` 177、`server:ready` 206、`pageBegin` 424、
`pageEnd` 481、FCP 回调 892、进程创建 → FCP 978。逐轮波动约 ±10 ms。

※ 该行不是独立测出的分布，而是「进程创建 → 首帧 964」减「onCreate → 首帧 881」
得到的派生值。`scripts/coldstart.py` 现在会单独输出这一行。

### 1.3 分段拆解

按 p50 拆成相邻区间：

| 区间 | 耗时 | 占比 | 在做什么 |
|---|---:|---:|---|
| 进程创建 → onCreate | 83 ms | 9% | appspawn、沙箱挂载、加载 `.so` |
| onCreate → windowStageCreate | 112 ms | 12% | 含 `WebviewController.initializeWebEngine()` 预热 ArkWeb 内核 |
| → aboutToAppear | 62 ms | 6% | `loadContent` → 页面实例创建 |
| → server:ready | 28 ms | 3% | `mink.init()` + `startServer()`（IEC 已预热） |
| → web:pageBegin | 216 ms | 22% | 建 `Web` 组件、挂 controller、发起导航 |
| → web:pageEnd | 64 ms | 7% | 从 loopback 拉 `index.html` + JS/CSS（dist 5.2 MB / 101 个 asset） |
| → 首次内容绘制（回调） | 399 ms | 41% | **不是前端的工作量**，见下 |

⚠️ **把 399 ms 当成「前端自启动」是错的。** 这个区间是 `pageEnd → FCP 回调`，其中绝大
部分是从「页面已渲染」到「回调送达」的延迟。用 `runJavaScript` 把页面自己的
`performance` 时间线读回来（口径见 3.5）后，真实分布是：

| 节点（web 时间 = 相对 `navigationStart`） | p50 |
|---|---:|
| 7 个静态资源（`index` / `react-vendor` / `native` / `shiki-core` / 2×CSS …）请求发出 | 163 |
| 全部到齐 | 182 |
| 入口模块求值完成 | 215 |
| React 首次提交 | 245 |
| 首个 `/api/sessions` 返回 | 260 |
| **首屏内容真正绘制** | **308** |
| `domContentLoaded` / `load` | 226 / 227 |

两处交叉验证说明 **`navigationStart` 比宿主 `onPageBegin` 早约 162 ms**：

- 宿主 `pageEnd − pageBegin` = 57 ms，而 web `loadEventEnd` = 219 ms → 差 162；
- web 首个资源 `startTime` = 163，正好等于这个偏移；
- web `module` 求值完成 215 + 162 = 477，与宿主 `pageEnd` 481 吻合。

校正后的相邻区间：

| 区间 | 耗时 | 在做什么 |
|---|---:|---|
| 进程创建 → `onCreate` | 83 ms | appspawn、沙箱挂载、加载 `.so` |
| `onCreate` → `windowStageCreate` | 112 ms | 含 `initializeWebEngine()` 预热 ArkWeb 内核 |
| → `aboutToAppear` | 62 ms | `loadContent` → 页面实例创建 |
| → `server:ready` | 28 ms | `mink.init()` + `startServer()` |
| → `navigationStart` | ~56 ms | 建 `Web` 组件、设 `src` |
| → `onPageBegin` | **~162 ms** | **ArkWeb 渲染进程启动** |
| → 页面绘制（`navigationStart` + 308） | **~146 ms** | 传 19 + JS 求值 33 + React 挂载 30 + 数据 15 + 渲染 48 |
| → `onFirstContentfulPaint` 回调 | **~320 ms** | **回调延迟，不是工作量** |

**结论**：前端真正能动的只有那 ~146 ms（约 15%），且其中仅 52 ms 是字节相关的；
最大的两块是渲染进程启动（~162 ms）和回调延迟（~320 ms），都不在 `apps/web` 里。

### 1.4 安装后首次启动

重装会让 IEC 的 launcher 指纹失效，`IecRuntime.ensure()` 要重写 200+ 个 launcher，
`boot:start → iec:done` 从 ~4 ms 涨到 ~125 ms。实测那一次：

```
ability:onCreate  17:55:32.657
web:firstContentfulPaint  17:55:33.674   → 1017 ms
```

加上进程创建到 onCreate 的 83 ms，**约 1.1 s，超过 1 秒**。所以对外说"1 秒内启动"
必须带上"非安装后首次"这个限定。

### 1.5 debug 与 release 对比

两次测量用的基准点不同（debug 那轮打在 `onCreate` 结束处，release 那轮打在
`onCreate` 入口），所以只比两轮里含义一致的那些节点：

| 节点 | debug | release | 差 |
|---|---:|---:|---:|
| 进程创建 → aboutToAppear | 260 | 257 | −3 |
| → server:ready | 29 | 28 | −1 |
| → web:pageBegin | 243 | 244 | +1 |
| → web:pageEnd | 306 | 308 | +2 |
| → 首次内容绘制 | 706 | 707 | +1 |
| **进程创建 → 首次内容绘制** | **969** | **964** | **−5** |

**没有提升**，差 5 ms，在噪声内（两轮不在同一时间点，设备负载也在变）。

原因：

| 阶段 | 谁在跑 | release 是否有用 |
|---|---|---|
| 进程创建 → aboutToAppear | 原生 appspawn + ArkWeb 引擎 | 否 |
| aboutToAppear → server:ready（28 ms） | ArkTS 调 napi 进 Rust | 仅这 28 ms，且 Rust 两边都是 release |
| server:ready → pageBegin | ArkWeb 建组件 + 导航 | 否 |
| pageBegin → pageEnd | loopback 传资产 | 否 |
| **pageEnd → 首帧回调（399 ms）** | **ArkWeb 的回调时机 + 页面绘制** | **否** |

`make deploy` 里 Rust 侧本来就是 `cargo build --release`，而应用自己的 ArkTS 只有
几百行胶水、在启动路径上占 28 ms；那 399 ms 里绝大部分是 ArkWeb 的回调延迟，
前端真正的工作量只有约 146 ms（见 1.3）。
**所以"用 release 编译来提速启动"对这个应用不成立。**

## 二、运行时功耗

### 2.1 空闲基线（前台、UI 静止、无会话运行）

| 指标 | 值 | 来源 |
|---|---|---|
| 应用 CPU | 0.52% 单核（16 jiffies / 31 s） | `/proc/<pid>/stat` |
| 内存 | RSS 194 MB，82 线程 | `/proc/<pid>/status` |
| wakelock | 无 | `PowerManagerService -a '-r'` |
| 整机电流 | −183 ~ −424 mA，平均 −352 mA | `BatteryService -a '-i'` |
| 整机电压 | 3.52 V | 同上 |
| 推算整机功耗 | 约 770–1100 mW | 电流 × 电压 |
| 电池温度 | 33.0 °C，稳定 | `ThermalService -a '-t'` |

**不持 runninglock** 这点值得强调：`KEEP_BACKGROUND_RUNNING` 只在 `has_running_sessions()`
为真时才申请，空闲时不会阻止熄屏。

### 2.2 系统耗电分

`resource_schedule_service` 的 `ABNORMAL_EFFICIENCY_MGR` 会周期性给每个应用打一个
耗电分（同一时刻抓的）：

| 应用 | power |
|---|---:|
| com.ohos.sceneboard（桌面） | 3950 |
| com.tencent.wechat | 3286 |
| com.sankuai.hmeituan | 1834 |
| **com.fiercex.mink** | **672** |
| com.huawei.hmsapp.appgallery | 619 |

这是系统自己算的、跨应用可比的排序，不需要拆 A/B 就能下判断：空闲状态下本应用
和 AppGallery 同档，远低于微信与桌面。局限是只能抓 hilog，没有可查询的 SA dump。

### 2.3 局限

- 整机电流包含屏幕、射频和其它进程，**不能直接归因给应用**。要归因得做 A/B
  （应用不存在 vs 应用前台空闲 vs 跑一轮对话），本文没做。
- 无 root：`/sys/class/power_supply` 不可读，没有 per-UID 电量统计
  （`batterystats` 在这台设备上不存在），所以拿不到单应用 mWh。
- 深睡功耗测不了：熄屏后 `hdc` 大概率断连，只能测存活。

## 三、怎么复现

### 3.1 打点

**必须用 `console.error`。** release 构建会把 ArkTS 的 info 级日志整个吞掉——
`console.info` 和 `hilog.info` 在 release 包里一条都不出现，只剩原生层 chromium 的
日志。这点踩过：第一轮用 `console.info`，10 次全部采不到数据。

`app/entry/src/main/ets/pages/Index.ets`：

| 位置 | 标记 |
|---|---|
| `aboutToAppear()` 首行 | `[mink-boot] aboutToAppear` |
| `boot()` 首行 | `[mink-boot] boot:start` |
| `IecRuntime.ensure()` 之后 | `` [mink-boot] iec:done warm=${warmRuntimes} `` |
| `mink.startServer()` 之后 | `` [mink-boot] server:ready port=${port} `` |
| `this.url = …` 之后 | `[mink-boot] url:set` |
| `Web` 的 `onControllerAttached` | `[mink-boot] web:controllerAttached` |
| `Web` 的 `onPageBegin` | `[mink-boot] web:pageBegin` |
| `Web` 的 `onPageEnd` | `[mink-boot] web:pageEnd` |
| `Web` 的 `onFirstContentfulPaint` | `[mink-boot] web:firstContentfulPaint` |

`app/entry/src/main/ets/entryability/EntryAbility.ets`：

| 位置 | 标记 |
|---|---|
| `onCreate()` 首行 | `[mink-boot] ability:onCreate` |
| `onWindowStageCreate()` 首行 | `[mink-boot] ability:windowStageCreate` |

打点是临时的，测完要撤掉（`git checkout -- <file>`）。保留会污染 release 日志。

### 3.2 构建

```bash
cd app && devecocli run --device <ip:port> --build-mode release
```

**注意**：`make deploy` 走的是 `devecocli build`，默认 **debug** ArkTS 模式，只有
Rust 侧是 release。要测 release 必须显式加 `--build-mode release`。

混淆在 `app/entry/build-profile.json5` 里是关的（`obfuscation.ruleOptions.enable: false`）。
实测 `console.error` 在 release 下会保留，`console.info` 不会——所以打点前缀用哪种日志
级别不是风格问题，而是能不能采到数据的问题。

### 3.3 采集

```bash
python3 scripts/coldstart.py 10 <ip:port>
```

脚本做的是：`aa force-stop` → `aa start` → 等 8 s → 从 hilog 里按 pid 和时间窗
取打点 → 输出 p50/p90/min/max。

两个坑已经处理在脚本里：

- **pid 复用**：hilog 是环形缓冲，同一个 pid 号会出现在几分钟前的旧进程里，
  所以只取「`aa start` 之前 300 ms 之后」的行。早先按「该 pid 的最早一行」取
  spawn，得到 11.4 s 的假数据。
- **锁屏**：设备锁屏时 `aa start` 返回 `10106102`，脚本会直接报错退出。这个没法
  自动绕过（密码锁不会自动解除）。

### 3.4 功耗采样

```bash
hdc shell "hidumper -s BatteryService -a '-i'"          # 电流/电压/容量/温度
hdc shell "hidumper -s PowerManagerService -a '-r'"     # 谁在持 wakelock
hdc shell "hidumper -s ThermalService -a '-t'"          # 热区
hdc shell "hidumper -s PowerManagerService -a '-s'"     # 亮/熄屏状态
hdc shell "hilog -x | grep ABNORMAL_EFFICIENCY_MGR"     # 逐应用耗电分
hdc shell "cat /proc/<pid>/stat"                        # utime/stime（jiffies）
```

设备上没有 `awk`（busybox 子集），解析放主机侧。`hidumper --cpuusage` 自己占
0.29%，不适合高频采。

### 3.5 读回页面自己的时间线

宿主打点只能看到 `pageBegin` / `pageEnd` / FCP 回调，看不到页面内部。要拆前端那段，
在 `apps/web` 临时加一个模块，把 `performance` 的 paint / navigation / resource 条目
序列化出来，由宿主在 FCP 回调后 1.2 s 用 `runJavaScript` 读回：

```ts
window.__minkBoot = () => JSON.stringify({ fp, fcp, dcl, load, res })
```

```ts
this.controller.runJavaScript('window.__minkBoot ? window.__minkBoot() : "{}"')
  .then((value: string) => { console.error(`[mink-boot] web ${value}`); });
```

两个坑：

- `runJavaScript` 会把返回的 JS 字符串**再编码一次**，解析前要 `JSON.parse` 两次。
- `performance.now()` 的原点是 `navigationStart`，**比宿主 `onPageBegin` 早约 162 ms**
  （见 1.3）。直接把 web 的毫秒数当成「pageBegin 之后的毫秒」会得出错结论——
  本文上一版就是把 399 ms 误判成前端工作量的。

测完同样要撤掉。

## 四、可优化项

按实测占比排序，并附已排除的路线：

| 项 | 大小 | 结论 |
|---|---:|---|
| ArkWeb 渲染进程启动（`server:ready → onPageBegin`） | ~162 ms | **未验证**。问 ArkWeb 有没有 warm renderer / 预创建进程的开关 |
| `onFirstContentfulPaint` 回调延迟 | ~320 ms | **不是工作量**，是引擎回调时机；遮罩盖在这上面，改不动 |
| `onCreate → aboutToAppear` | 177 ms | ArkTS，`initializeWebEngine()` + `loadContent` |
| 页面内前端工作 | ~146 ms | 其中 JS 传输 + 求值仅 52 ms |
| `server:ready → navigationStart` | ~56 ms | 可试 `prepareForPageLoad` / 预连接 |

**已经验证无效的三条（不要再走）**：

1. **压前端字节**。启动图 1.28 MB → 1.06 MB（−17.6%，把 shiki 核心与三个语法 chunk
   改成动态加载），`modulepreload` 7 → 4，FCP 变化 ±9 ms，在噪声内。前端 JS 的
   传输 + 求值合计只有 52 ms，天花板就在那儿。
2. **让页面先画底色再撤遮罩**。`index.html` 加一个全屏真实元素（不透明、同色、
   `pointer-events: none`）**不会**让 `first-paint` 提前——实测仍与
   `first-contentful-paint` 同值（308 / 296 / 316 三轮回）。ArkWeb 在内容绘制前不上屏。
3. **提前撤遮罩**。把 `revealed = true` 放到 `onPageEnd` 会露出空白 WebView 表面
   （用户实测到白闪）。遮罩必须等到 `onFirstContentfulPaint`。

**当前遮罩逻辑是对的，不要动**：它是 `Stack` 的最后一个子组件（层级正确，之前写成
第一个所以从未生效过），只在 `onFirstContentfulPaint` 揭开，5 s 兜底。

## 五、没测的

- 设备冷启动（重启后首次，需清页缓存/root）
- 首帧之后到真正可交互（React 挂载完成、会话列表就绪、SSE 连上）
- 对话流式过程中的 CPU 与功耗
- `Python` / `RunCode` / `Bash` 执行时的峰值
- A/B 归因（应用存在 vs 不存在），所以没有"应用净耗电"这个数
- **用户真正看到画面的时刻**。本机没有 `screenrecorder` 命令，`snapshot_display`
  单张约 275 ms（比要分辨的区间还粗），系统录屏应用无法用 `aa start` 拉起。
  所以「回调比绘制晚 ~320 ms」是**由两处交叉验证推出的偏移算出来的**，不是直接观测。
- **ArkWeb 在 `onFirstContentfulPaint` 之前到底有没有画面**。如果其实有，那遮罩还盖
  着 ~320 ms 白等；如果确实没有，现在就是最优。这一条决定下面两个数哪个是真：
  回调口径 964 ms，绘制口径 ~650 ms。
