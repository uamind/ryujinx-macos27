# F4 退出发起者定位 · 进程内探针（W1）

- 任务：t5（attempt fb6583a4-7b6d-4590-915b-680189e62b39）· 负责人 app-lifecycle-engineer
- 日期：2026-12-05 22:23–23:2x（Asia/Shanghai）
- 对象：源码重建版 Ryujinx（build/t4/Ryujinx @ 6639e2d，net11.0，单文件自包含，adhoc，8 项 entitlements）
- 探针版产物：/tmp/w1/probe-app/Ryujinx.app（175 MiB，1.4.4-6639e2d，未安装到 /Applications）
- 计划书：[docs/plan/PLAN-unclosed-2026-12-05.md](../../docs/plan/PLAN-unclosed-2026-12-05.md) §3（W1）与 §3.4（A/B/C 分支）

## 0. TL;DR

1. 探针有效：C1 阳性对照命中（desktop.ShutdownRequested + window.Closing close_reason=ApplicationShutdown + ObjC 栈含 _handleAEQuit → applicationShouldTerminate:），C1b 用**字面 osascript** 复现同一命中。
2. **历史那种「exit 0 + 完整 teardown + 0 新 .ips」在 C2（901 s）/ C3（721 s，带游戏负载）/ C4（723 s）中均未复现**：三轮全部跑到 harness 上限仍存活，零 window.KeyDown、零 posix.signal、零 window.Closing、零新 .ips。另补一轮**无探针长时对照 N3（722 s，同一源码仅注释差异重建的包、开关未设）**，同样不退出 → 不是探针把退出压住了（§4.7）。
3. **分支 A（AppleEvent / 外部 quit）被证据排除**：本构建走 -[NSApplication terminate:] 必崩——SIGABRT(134) + 新 .ips；**无探针的安装版对照同样崩**（C0b），所以历史三次 exit 0 不可能是这条路。
4. **分支 C（外部 kill / 信号）被可复验判据排除**：N2 显式 kill -TERM → 日志 signal=SIGTERM number=15 cancel=false、退出码 **143**、无 teardown、无 .ips。历史是 0 + 完整 teardown。
5. 分支 B（AppKit 自动 terminate）同被矛盾证据排除：Info.plist 无 NSSupportsAutomaticTermination / NSSupportsSuddenTermination，且自动 terminate 与 AppleEvent 同走 -[NSApplication terminate:] → 必崩。
6. 结论：**未能定位到具体发起者（未复现）**；剩余可能空间被压缩到唯一一条形态——**托管层 Window.Close()（CloseReason=WindowClosing）→ ClassicDesktop lifetime 关窗 → Program.Main 返回 → exit 0**，且该形态必须由「进程内代码或投递到窗口的输入」触发。历史线索（WindowServer 曾把键盘事件投给 rt18 窗口）与本结论一致，但本轮窗口内无任何键鼠事件，无法取得正证。
7. 副产品（独立缺陷，见 §5）：**本构建的用户正常退出（Quit AppleEvent / Cmd+Q / 菜单 Quit）会以 SIGABRT 崩溃并产生 .ips**，因此「退出码 0」不能再被当作优雅退出的判据。

## 1. 判据与结案分支（对照计划书 §3.4）

| 计划分支 | 判定条件 | 本轮实测 | 结论 |
|---|---|---|---|
| A AppleEvent / 外部 quit | 探针命中 AppleEvent/terminate，且历史同形 | C1/C1b 命中，但该路径**必 SIGABRT 134 + .ips**；历史是 exit 0 + 0 .ips | **排除**（形态矛盾） |
| B AppKit 自动 terminate | AppKit 自行 terminate（app-nap / 显示器重配置） | 无 NSSupportsAutomaticTermination；且走 terminate 必崩 | **排除**（形态矛盾） |
| C 信号来自 launchd / 外部 kill | 日志出现 posix.signal，退出码 143 | N2 显式 kill -TERM 得 143 + signal=SIGTERM(15)；历史是 0 且完整 teardown | **排除** |
| 退路 | 两轮仍无线索 → 停止投入，harness 加 watchdog，文档标注「环境相关、不阻塞」 | C2 900 s、C3 721 s、C4 723 s 均未复现；无探针对照 N3 722 s 同样未复现（§4.7） | **采纳退路** + 形态收敛（TL;DR 第 6 条） |

## 2. 探针（src/Ryujinx/UI/Helpers/ExitProbe.cs，741 行）

### 2.1 采集内容（每行 = ISO8601 时间戳 + pid/tid/mtid/t + event + detail，逐行 Flush()）

| 事件 | 触发点 | 记录内容 |
|---|---|---|
| probe.init | Program.Main（StartWithClassicDesktopLifetime 之前，Program.cs:195 处） | pid / exe / argv / 日志路径 / runtime / OS / 隔离 home |
| posix.signal | PosixSignalRegistration（SIGTERM/SIGINT/SIGHUP/SIGQUIT） | 信号名 + **真实信号号** + cancel 判定 + 托管栈 |
| desktop.ShutdownRequested | IClassicDesktopStyleApplicationLifetime.ShutdownRequested | cancel + 托管栈 + **ObjC 栈** |
| window.Closing | MainWindow.Closing | **CloseReason** + IsProgrammatic + cancel + 托管栈 + ObjC 栈 |
| window.KeyDown / Activated / Deactivated | MainWindow | 键、修饰键、焦点切换 |
| desktop.Exit / avalonia.lifetime.returned | lifetime Exit 事件 / StartWithClassicDesktopLifetime 返回值 | 退出码 |
| appdomain.ProcessExit | 既有 AppDomain.ProcessExit 钩子（Program.cs:255） | uptime + ObjC 栈 |
| probe.watch.frontmost / heartbeat | 后台线程每 2 s（NSWorkspace 查询在 UI 线程执行） | 前台应用变化时间线 + RSS |

ObjC 栈来自 [NSThread callStackSymbols]（objc_msgSend 直调，无 swizzle），即计划 §3.2 S6 想要的首帧归属。

### 2.2 门控与开销（验收项 1）

- 唯一开关：RYUJINX_EXIT_PROBE（1/true/yes/on）；日志路径：RYUJINX_EXIT_PROBE_LOG 优先，否则 ~/Library/Logs/Ryujinx/exitprobe.log。
- 每个入口第一行都是 if (!_enabled) return;——准确说法（F-04）：**one static bool read per call site; the first call also runs trivial type init (three small allocations)**（Gate 对象 / Signals 列表 / Stopwatch，各 1 次分配）。未设变量时**不注册任何 handler、不起线程、不建文件**。
- 源码门控可直接检索：

```
$ rg -n 'RYUJINX_EXIT_PROBE' build/t4/Ryujinx/src/Ryujinx/UI/Helpers/ExitProbe.cs | rg 'const string'
        private const string EnableVariable = "RYUJINX_EXIT_PROBE";
        private const string LogPathVariable = "RYUJINX_EXIT_PROBE_LOG";
（行号随注释改动会漂移，这里只引用内容锚点；t14 修复后常量在 38–39 行）
```

- 负对照 **N1**（--no-probe-env，25 秒）：

```
round=N1-no-probe-env  pid=22417  duration_s=27  exit_code=137  probe_lines=0
$ fd -H -t f 'exitprobe.log' /tmp/w1              → （无输出）
$ ls /tmp/w1/home/Library/Logs/Ryujinx/           → 只有 Ryujinx_*.log（应用自身日志）
$ ls ~/Library/Logs/Ryujinx/exitprobe.log         → absent
```

- 默认路径 **D1**（只设 RYUJINX_EXIT_PROBE=1，不设 ..._LOG）：日志落在隔离 home 的 ~/Library/Logs/Ryujinx/exitprobe.log（/tmp/w1/home/...，1212 B）；真实 /Users/crymang/Library/Logs/Ryujinx/exitprobe.log **始终不存在**——本轮没有动用任务给的「允许写该文件」例外。
- 注（推断，已保全证据）：那份 1212 B 的默认路径日志在后续轮次后已不在隔离 home 里——同目录现在只剩最近 3 个 `Ryujinx_*.log`，与 Ryujinx 自身日志保留策略一致，推测被该策略一并清理；**原始副本保存在 /tmp/w1/runs/D1-default-log/exitprobe.log（1212 B / 6 行）**，可直接核对。

### 2.3 探针成本与一次自扰（已修，如实记录）

- 成本：1 个后台线程（每 2 s 向 UI 线程投一次前台应用采样）、4 个 POSIX 信号注册（不设 Cancel，默认处置不变）、每事件一次 Flush。
- 实测资源区间（从各轮 sampler.log 逐行解析 `ps=[cpu% rssKB stat]`，harness 采样间隔约 5.6 s；分位数为线性插值）：

| 轮 | 样本数 n | CPU% min / p50 / p90 / p99 / max | RSS(KB) min / p50 / p90 / max |
|---|---|---|---|
| C2（空闲库界面，探针开启） | 162 | 0.0 / 0.3 / 0.6 / 2.9 / 4.3 | 163,904 / 229,232 / 312,846 / 312,944 |
| C3（游戏 Mario Golf，探针开启） | 127 | 0.6 / 96.8 / 208.6 / 255.4 / **276.5** | 285,264 / 1,066,816 / 1,072,064 / 1,868,544 |
| C4（后台，探针开启） | 142 | 0.0 / 0.1 / 0.6 / 2.6 / 13.1 | 311,296 / 314,896 / 315,054 / 315,104 |
| N3（同构建、无探针，见 §4.7） | 142 | 0.0 / 0.1 / 0.8 / 2.0 / 41.3 | 306,608 / 308,496 / 308,608 / 308,640 |

（本表为 sampler 实测口径，取代一切概略描述；C2 前 60 s 是启动/库扫描期，RSS 与 CPU 的跨度主要来自这一段。）
- **自扰与修复**：第一版还 swizzle 了 -[NSApplication terminate:]（计划 §3.2 S6 加强版）。实测**有害**：该 IMP 在 Avalonia 的 applicationShouldTerminate: 已完成关停、Program.Main 已返回之后才被 AppKit 调用，第一句托管调用就命中 coreclr VSD_ResolveWorker → FailFastOnAssert → SIGABRT（C1 v1，22:36:49 的 .ips）。判定：**探针不得改动被观测路径**，已整体删除（源码留注释与实测依据）；归属改用 managed handler 内捕获的 ObjC 栈，效果等价且零扰动。

## 3. 构建与产物（验收项 2）

```
$ scripts/build-source-app.sh --out /tmp/w1/probe-app --no-smoke
  ok CFBundleVersion=1.4.4 / CFBundleLongVersionString=1.4.4-6639e2d / CFBundleShortVersionString=1.3 (unchanged)
  ok provenance: .../Contents/Resources/build-info.json (825 B)
  ok signed (adhoc, 8 entitlements)          （含 com.apple.security.hypervisor）
  ok codesign --verify --deep --strict: valid on disk
  ok bundle written: /tmp/w1/probe-app/Ryujinx.app (175 MiB)
done /tmp/w1/probe-app/Ryujinx.app   version 1.4.4-6639e2d  mode single-file  source build/t4/Ryujinx @ 6639e2d (dirty)

$ codesign --verify --deep --strict /tmp/w1/probe-app/Ryujinx.app ; echo $?
/tmp/w1/probe-app/Ryujinx.app: valid on disk
/tmp/w1/probe-app/Ryujinx.app: satisfies its Designated Requirement
0
```

/Applications 未被触碰（--out 路径不安装）：

```
before（22:27 基线）: mtime=1796480548  2026-12-05 22:22:28   Info.plist sha256 758abc67…e969ff
after （23:26 复核）: mtime=1796480548  2026-12-05 22:22:28   Info.plist sha256 758abc67…e969ff
```

> 说明：22:22:28 这个 mtime 是 **reviewer 的 t3「运行中安装」对照**留下的（见 §7）；我的基线在它之后采集，全程未变。

矩阵跑完后，又按验收原文（**不带** --no-smoke）重建过两次，其中第二次是最终产物：

```
$ scripts/build-source-app.sh --out /tmp/w1/probe-app        # BUILD_RC=0
  ok alive after 15s
  ok banner: 00:00:00.392 |N| Application PrintSystemInfo: Ryujinx Version: 1.4.4+6639e2d
  ok no new .ips reports (0 -> 0)
  ok bundle written: /tmp/w1/probe-app/Ryujinx.app (175 MiB)  → published copy verifies
```

- **中间产物 23:25**（t5 收尾那次重建，只改了 `RyujinxApp.axaml.cs` 的集成注释）
- **最终产物 23:44:20**（t14/F-04：`ExitProbe.cs` 类注释改为准确表述后重建；冒烟 15 s 存活、零新 .ips、BUILD_RC=0、codesign rc=0）

产物时间线：**矩阵所用 22:38:58 → 中间产物 23:25 → 最终产物 23:44:20**。三次构建之间源码只有注释差异（无语句、无签名变化），因此无行为差异；N3 无探针对照跑的就是 23:44:20 这一个包，C1–C4 跑的是 22:38:58 那一个。
## 4. 场景矩阵（验收项 3/4）

### 4.1 总表

| 轮 | 条件 | pid | 存活 | 退出码 | 新 .ips | 探针日志 | 结局 |
|---|---|---|---|---|---|---|---|
| N1 负对照 | 不设 RYUJINX_EXIT_PROBE，25 秒 | 22417 | 27 s | 137（harness SIGKILL） | 0 | 0 行 / 未建文件 | 预期 |
| D1 默认路径 | 设开关、不设 LOG 路径，25 秒 | 23054 | 71 s（启动慢） | 137（harness SIGKILL） | 0 | 6 行 @ 隔离 home | 预期 |
| **C1 阳性对照** | AppleEvent quit（NSRunningApplication terminate），窗口出现后 20 s（`--quit-after 20`） | 26506 | 51 s | **134 SIGABRT** | 0\* | 10 行 | **命中**（见 4.2） |
| **C1b** | 字面 osascript -e 'tell application "Ryujinx" to quit' | 45227 | 31 s | **134 SIGABRT** | 1 | 9 行 | **命中** |
| N2 分支 C 对照 | kill -TERM 探针进程 | 44857 | 26 s | **143** | 0 | 7 行 | 预期（signal=15） |
| **C2 锁屏+前台** | 锁屏（screen_locked=1）+ activate 尝试 + 不碰键鼠，900 s | 28559 | **901 s 仍存活** | 137（harness SIGKILL） | 0 | 41 行 | **未复现** |
| **C3 历史现场复刻** | 锁屏 + 游戏运行（Mario Golf SR XCI）+ activate 尝试 + 无输入，720 s | 45565 | **721 s 仍存活** | 137（harness SIGKILL） | 0 | 27 行 | **未复现** |
| **C4 后台** | 锁屏下 open -a Finder（前台仍 loginwindow）+ 无干扰，720 s | 50021 | **723 s 仍存活** | 137（harness SIGKILL） | 0 | 28 行 | **未复现** |
| C0 对照（安装版）· **作废** | 无探针 + 未 activate + quit → **quit pid=27508 ok=0（AppleEvent 未投递）** | 27508 | 51 s | 143（来自 **reviewer 22:41:19 的 SIGTERM**，不是 quit 引发） | 0 | — | **不作数**：quit 没投递、终止来自外部 kill；有效 AppleEvent 对照见 C0b |
| C0b 对照（安装版） | 无探针 + activate + quit（**ok=1**） | 28179 | 30 s | **134 SIGABRT** | 1 | — | **有效 AppleEvent 对照 / 独立缺陷实证**（§5） |
| **N3 无探针长时对照（F-03）** | 同一源码仅注释差异重建的包（23:44:20）、**开关未设**（RYUJINX_EXIT_PROBE 未设置，LOG 变量亦未投递）、同隔离 home + caffeinate + 锁屏 + activate，720 s | 61412 | **722 s 仍存活** | 137（harness SIGKILL） | 0 | 0 行（未建日志） | **未复现**（探针未抑制退出） |

\* C1 的 .ips 生成比收尾晚约 1 s，被当轮 find -newer 漏计；该轮实际产生 Ryujinx-2026-12-05-223955.ips（现位于 Retired/，见 §9）。C3 的 0 是双目录核对后的结果。

### 4.2 C1 阳性对照（命中，验收项 3）

命令：/tmp/w1/tools/run-round.sh --round C1-positive-control --duration 180 --activate --quit-after 20

```
2026-12-05T22:39:49.626+08:00 pid=26506 event=desktop.ShutdownRequested cancel=false
  managed_stack=at …ClassicDesktopStyleApplicationLifetime.DoShutdown(…) <- …OnShutdownRequested(…)
                <- at Avalonia.Native.AvaloniaNativeApplicationPlatform.TryShutdown()
                <- at Ryujinx.Ava.Program.Main(String[] args) …/Program.cs:line 199
  objc_stack=… | 7 libAvaloniaNative.dylib -[AvnAppDelegate applicationShouldTerminate:] + 28
                | 12 AppKit -[NSApplication _shouldTerminate] + 1080
                | 13 AppKit -[NSApplication(NSAppleEventHandling) _handleAEQuit] + 416
                | 15 Foundation -[NSAppleEventManager dispatchRawAppleEvent:…]
2026-12-05T22:39:49.670+08:00 pid=26506 event=window.Closing window="Ryujinx 1.4.4+6639e2d"
  close_reason=ApplicationShutdown is_programmatic=false cancel=false
2026-12-05T22:39:49.716+08:00 pid=26506 event=desktop.Exit exit_code=0 uptime_ms=45101
（随后 SIGABRT：exit 134，见 §5）
```

三条命中判据（quit / CloseReason / ShutdownRequested）全部出现，且 ObjC 栈把发起链一路指到 _handleAEQuit —— 探针可用。

### 4.3 N2 分支 C 对照（可复验判据）

命令：run-round2.sh --round N2-sigterm-control --duration 120 --activate --sigterm-after 20

```
$ kill -TERM 44857        # actions.log: kill -TERM 44857 at 2026-12-05T22:58:43+0800
2026-12-05T22:58:43.396+08:00 pid=44857 tid=15 mtid=24071 t=25724ms
  event=posix.signal signal=SIGTERM number=15 cancel=false decision=keep-default
  managed_stack=at System.Runtime.InteropServices.PosixSignalRegistration.<OnPosixSignal>g__HandleSignal|10_0(Object state)
                <- at System.Threading.Thread.StartCallback(Thread* pThread)
退出码 143，无 window.Closing / desktop.Exit / appdomain.ProcessExit，无新 .ips
```

→ 「外部信号」在本探针下的签名是 **143 + signal=SIGTERM(15) + 无 teardown**。历史三次是 **0 + 完整 teardown（停 guest 线程→停音频→关 ServiceNv→销毁 Vulkan）+ 0 .ips**，故分支 C 排除。

### 4.4 C2 锁屏 + 前台（900 s，未复现）

```
round=C2-locked-front  pid=28559  duration_s=901  exit_code=137  alive_at_deadline=yes  new_ips=0
sampler（n=162，间隔约 5.6 s）：CPU 0.0 / 0.3 / 0.6 / 2.9 / 4.3%（min/p50/p90/p99/max），RSS 163,904 / 229,232 / 312,846 / 312,944 KB；session 全程 [screen_locked=1 on_console=1 login_done=0 frontmost=com.apple.loginwindow(438)]
exitprobe.log 41 行：init / signals.registered / lifetime / window.attached / watch.frontmost×6 / heartbeat×26 / window.Activated×2 / window.Deactivated×2
```

- event=window.KeyDown → **0**；event=posix.signal → **0**；window.Closing → **0**；新 .ips → **0**。
- **中段有一次外部活动（如实记录，不掩盖）**：22:53:39 前台从 loginwindow 切到 com.tencent.xinWeChat(73580) → 22:53:43 Ryujinx 窗口被 Activated → 22:53:45 前台切到 org.ryujinx.Ryujinx(28559) → 22:53:49–50 Deactivated/Activated/Deactivated 抖动 → 22:53:53 前台切到 ai.deepseek.dsh.desktop.next(1275) → 22:53:57 回到 loginwindow。整段约 18 s，**没有任何 KeyDown 投递到 Ryujinx 窗口**，进程也没有退出。
- 结论：**锁屏 + 前台 + 无键鼠输入 15 分钟不自退**；即便中途被外部 activate/deactivate 一次，也不退出。历史 25 秒 / 53 秒 / 913 秒形态未出现。

### 4.5 C3 历史现场复刻（锁屏 + 游戏运行 + 无输入）

```
round=C3-locked-front-game  pid=45565  duration_s=721  exit_code=137（harness SIGKILL）  alive_at_deadline=yes  new_ips=0
启动参数：/Volumes/Ventoy/Games/Mario Golf Super Rush [0100C9C00E25C000] [v4.0.0] (1G+1U).xci
sampler（n=127）：CPU 0.6 / 96.8 / 208.6 / 255.4 / 276.5%（min/p50/p90/p99/max，游戏渲染 + 着色器编译），RSS 285,264 / 1,066,816 / 1,072,064 / 1,868,544 KB；session 全程 screen_locked=1 / frontmost=loginwindow(438)
exitprobe.log 27 行：init / signals.registered / lifetime / window.attached / watch.frontmost×1 / heartbeat×21
```

- event=window.KeyDown → **0**；event=posix.signal → **0**；window.Closing → **0**；新 .ips → **0**（23:00–23:11 无任何 Ryujinx-*.ips；22:5x 的报告已被系统滚入 Retired/，见 §9）。
- 游戏确实在跑（控制台）：[mvk-info] Created 3 swapchain images with size (1728, 999) …；{Nv} ServiceNv Wait: GPU processing thread is too slow, waiting on CPU…
- 结论：**历史现场（锁屏 + 游戏负载 + 无输入）12 分钟不自退**，与 C2 一致；历史 913 s 那次退出没有复现。

### 4.6 C4 后台（Finder 前台 + 无干扰）

```
round=C4-background-finder  pid=50021  duration_s=723  exit_code=137（harness SIGKILL）  alive_at_deadline=yes  new_ips=0
actions：ready → open -a Finder → session 仍 screen_locked=1 / frontmost=com.apple.loginwindow(438)
sampler（n=142）：CPU 0.0 / 0.1 / 0.6 / 2.6 / 13.1%（min/p50/p90/p99/max），RSS 311,296 / 314,896 / 315,054 / 315,104 KB；session 全程锁屏
exitprobe.log 28 行：init / signals.registered / lifetime / window.attached / watch.frontmost×1 / heartbeat×22
```

- event=window.KeyDown → **0**；event=posix.signal → **0**；window.Closing → **0**；新 .ips → **0**。
- 与 C2 的差别有限且要如实说明：会话锁屏时 **Finder 无法真正成为前台**（frontmost 仍是 loginwindow，唯一的 frontmost 变化是启动时的 <none> → loginwindow），所以本轮实际检验的是「后台/无人值守 + 12 分钟」，与 C2 的对照价值在于重复性（两次独立轮次都不退出）。
- 结论：**后台 + 无干扰 12 分钟不自退**。
### 4.7 N3 无探针长时对照（F-03：排除「探针本身抑制了退出」）

```
round=N3-no-probe-long  pid=61412  duration_s=722  exit_code=137（harness SIGKILL）  alive_at_deadline=yes  new_ips=0
env：**RYUJINX_EXIT_PROBE 未设**；`RYUJINX_EXIT_PROBE_LOG` 也没有投递给 app——summary 里的 `probe_log_env=1` 只是 harness 的标志位（表示「若开关打开则会设 LOG」），真正构造 app env 的代码块是 `if [ "$PROBE_ENV" = 1 ]; then … APP_ENV+=(RYUJINX_EXIT_PROBE_LOG="$PROBE_LOG") … fi`（/tmp/w1/tools/run-round2.sh，mtime 22:58:04，早于本轮 23:44:49）→ 两个变量都不在进程环境里，**「没有生成任何日志文件」正是门控生效的直接证据**。
包：同一源码，仅注释差异重建的包（矩阵 22:38:58 → 中间 23:25 → 最终 23:44:20），**本轮用的就是 23:44:20 这一个**；与 C1–C4 相比只差注释，无行为差异。
sampler（n=142）：CPU 0.0–41.3%（p50 0.1 / p90 0.8 / p99 2.0）、RSS 306,608–308,640 KB（p50 308,496）；session 全程 screen_locked=1 / frontmost=loginwindow(438)
探针日志：**未创建**（/tmp/w1/runs/N3-no-probe-long/ 下无 exitprobe.log；隔离 home 的默认路径同样没有）
```

- F-03 要求的四项判据：duration=**722 s**（≥12 min）；退出码 **137**（到点由 harness SIGKILL，不是自身退出）；新 .ips **0**（find 双目录差集）；KeyDown / Closing 计数 = **0**（无探针时没有这两个事件源，改以「控制台无退出相关日志 + 进程活到上限」判定）。
- 结论：**无探针条件下同样 12 分钟不自退**。同一二进制、仅 env 差异：有探针（C2 901 s）与无探针（N3 722 s）都不退出 → 可排除「探针本身抑制了退出」。机制侧的旁证：探针的 4 个信号 handler 从不设置 `ctx.Cancel`（N2 实测 `cancel=false` + 进程仍以 143 死亡）、watch 线程只读 NSWorkspace 前台应用、Info.plist 无 NSSupportsAutomaticTermination/SuddenTermination（§6）。
- 若上限内真的复现（exit 0 + 完整 teardown），本轮的 summary/console/sampler 同样会落下证据——判据不是「一定不退出」，而是「退出就会被记录」。

## 5. 独立缺陷：本构建「正常退出」会 SIGABRT（captain 要求单列）

### 5.1 触发与现象

| 触发方式 | 实测命令 | 结果 |
|---|---|---|
| Quit AppleEvent（等价 tell application … to quit、Dock「退出」、Cmd+Q、菜单 Quit） | osascript -e 'tell application "Ryujinx" to quit'（C1b）或 NSRunningApplication terminate（C1、C0b） | Avalonia 正常完成关停（desktop.Exit exit_code=0）后，进程 **SIGABRT / exit 134**，并写 1 个 .ips |
| 裸信号 | kill -TERM（N2） | exit 143，无崩溃报告 |
| 强行杀 | kill -9（harness 收尾） | exit 137，无崩溃报告 |

**无探针的安装版对照 C0b 同样 SIGABRT**（pid 28179，22:41:55 的 .ips），所以与本探针无关，是构建/依赖组合的既有缺陷。

### 5.2 .ips 关键帧（~/Library/Logs/DiagnosticReports/Retired/Ryujinx-2026-12-05-224155.ips，pid 28179，无探针）

```
exception: EXC_CRASH / SIGABRT      termination: Abort trap: 6      asi: abort() called
faultingThread 0  queue com.apple.main-thread
  libsystem_kernel.dylib  __pthread_kill
  libsystem_pthread.dylib pthread_kill
  libsystem_c.dylib       abort
  Ryujinx                 PROCAbort ← RaiseFailFastException ← FailFastOnAssert() ← __FreeBuildAssertFail
  Ryujinx                 EbrCollector::EnterCriticalRegion()
  Ryujinx                 HashMap::LookupValueByUniqueKey(unsigned long long)
  Ryujinx                 TypeIDMap::LookupType(unsigned int)
  Ryujinx                 VSD_ResolveWorker ← ResolveWorkerAsmStub
  ?                       （Avalonia native → managed 边界）
  libAvaloniaNative.dylib ComPtr<IAvnDispatcher>::~ComPtr()
  libsystem_c.dylib       __cxa_finalize_ranges ← exit
  AppKit                  -[NSApplication terminate:]
```

机制（推断，依据栈形）：-[NSApplication terminate:] 内部调用 exit() → C 运行时执行 libAvaloniaNative 的 C++ 静态析构 → ~ComPtr<IAvnDispatcher> 释放一个**托管实现的 dispatcher** → 首次虚分派需要解析 stub（VSD）→ 此时 coreclr 已进入关闭态，EbrCollector::EnterCriticalRegion 断言失败 → FailFast → abort。

### 5.3 对本项目的影响

1. **「退出码 0」不再是优雅退出的判据**：用户点 Quit 的瞬间 Avalonia 已经打完 desktop.Exit exit_code=0，随后进程 abort。以「exit code == 0 且无 .ips」判稳定的验收，必须把「正常退出」这条路径计入 .ips 统计，否则会把用户主动退出误判成崩溃（反过来也会掩盖真实崩溃）。
2. **历史 F4 的三次 exit 0 因此只能是「Main 返回式退出」**（托管层关窗 → lifetime 关闭 → Main 返回 0 → coreclr 正常退出），不可能是 AppKit terminate。
3. 稳定性验收口径建议改为：「运行期零 EXC_GUARD + 主动退出时允许 1 个已知 SIGABRT .ips（单列缺陷，不计入崩溃率）」。

## 6. 历史形态的排除逻辑（可复验）

| 候选发起者 | 若成立，历史应出现的形态 | 实测反证 | 结论 |
|---|---|---|---|
| AppleEvent / Dock Quit / Cmd+Q / 外部 osascript quit | SIGABRT 134 + .ips（本构建必崩） | 历史是 exit 0、0 .ips；C0b/C1b 复现崩溃 | 排除 |
| AppKit 自动 terminate | 同上（同走 terminate:），且需要 NSSupportsAutomaticTermination | Info.plist 无该键；且 terminate 必崩 | 排除 |
| 外部 kill（launchd / pkill / kill -TERM） | 143 + signal=15 + 无 teardown | N2 实测该签名；历史 0 + 完整 teardown | 排除 |
| 显示器休眠 / 屏保 | 历史 caffeinate 全程持有；本轮 caffeinate -d -u -w PID 全程 | C2 900 s 无退出 | 排除（复现失败） |
| shader cache（30 MB）导致 Gpu.LoadShaders | 历史为隔离 home 无缓存 | C2/C3 隔离 home 均无 games/cache | 排除 |
| 托管层 Window.Close()（含投递到窗口的键鼠） | exit 0 + 完整 teardown + 0 .ips | **与历史形态一致**；但 C2 无键鼠、无 Close 事件 | **唯一存活假设（无正证）** |

历史线索与此假设自洽：unified log 显示死亡前 WindowServer 把 Keyboard event 投给 rt18 窗口（[com.apple.BackBoard:EventDelivery] destinations for Keyboard event: (<keyboardFocus; rt18.39228; …>)），而 900 s 锁屏轮次里 event=window.KeyDown 计数为 0 —— 「有没有键鼠投递」是可观测差别，不是探针盲区：

```
$ log show --start '2026-12-05 12:40:45' --end '2026-12-05 12:41:25' --predicate 'eventMessage CONTAINS "rt18"' --info | head -12
… 12:40:45.270881 WindowServer: (BackBoardHIDEventFoundation) [com.apple.BackBoard:EventDelivery] destinations for Keyboard event: (<keyboardFocus; rt18.39228; token: viewbridge-key-window>)
… 12:41:08.962118 runningboardd: (RunningBoard) [com.apple.runningboard:process] [anon<rt18>(501):39228] termination reported by proc_exit
```

最后一行同样重要：历史退出是 **proc_exit**（进程自己调用 exit），不是信号致死——与「Main 返回 → exit(0)」一致，与「被 kill」不一致。
## 7. 外部干扰披露（数据完整性审计）

| 时刻 | 事件 | 对本轮的影响 | 处置 |
|---|---|---|---|
| 22:22:28 | reviewer（t3）做「运行中安装」对照，替换了 /Applications/Ryujinx.app | 我的 /Applications mtime 基线因此落在 22:27；此后未变 | 记录，不影响探针产物 |
| 22:41:19 | reviewer 清理用的 kill 命中 pid 27508 | 27508 是**我的 C0 对照**（/Applications 安装版、--no-probe-env）。该轮 actions.log 是 **quit pid=27508 ok=0**：`[NSRunningApplication terminate]` 返回 NO，**AppleEvent 根本没有投递**，因此 quit 本身不会产生任何信号；22:41:21 的 SIGTERM/143 来自 reviewer 的 kill。→ **C0 作废，不能当 AppleEvent 对照** | 矩阵轮次不受影响（22:35–22:50 全量 exitprobe.log 审计 **无 signal=15**，探针轮次无一被外部信号命中）；**有效的 AppleEvent 对照是 C0b**（同安装版、先 activate，quit **ok=1** → 134 SIGABRT + .ips 224155） |
| 22:36:49 | C1 v1（带 terminate swizzle）自扰 SIGABRT | 探针实现问题 | 删除 swizzle、重建、重跑 C1（v2 命中） |
| 全程 | harness 收尾只用 kill -9 $PID（精确 pid），**从不使用 pkill -f Ryujinx** | 不会误伤 reviewer 的 fixture（/tmp/review-w3/.../rt18） | 已在协调消息中确认 |
| 2026-12-06 00:01:39 | **我自己的一次临时 env 探测**（想用 `ps -E` 读无探针进程的环境变量，未包 caffeinate、未按矩阵条件、6 s 后被杀） | 该进程在 `Avalonia.Native.AvaloniaNativePlatform.Initialize` 处异常退出（SIGABRT），产生 `DiagnosticReports/Ryujinx-2026-12-06-000139.ips` | **不在矩阵内、不影响任何轮次**（矩阵轮次时间 22:33–23:56，均已单独核对 .ips）；`ps -E` 在 macOS 上不返回环境变量，该探测本身无效，结论仍以 run-round2.sh 源码为准 |

审计命令与结果（可复验）：

```
$ rg -N 'event=posix\.signal' /tmp/w1/runs/*/exitprobe.log
（22:35–22:50 窗口内无输出；仅有 N2 的 22:58:43 一条，属于我主动 kill -TERM）
$ rg -l 'pid=27508' /tmp/w1/runs/*/exitprobe.log   → 无（27508 从未运行探针）
```

## 8. 复现命令

```bash
# 1) 构建探针版（不安装）
scripts/build-source-app.sh --out /tmp/w1/probe-app --no-smoke
codesign --verify --deep --strict /tmp/w1/probe-app/Ryujinx.app

# 2) 隔离 home（不复制 games/cache/shader）
H=/tmp/w1/home/Library/Application\ Support/Ryujinx
mkdir -p "$H"
cp -a ~/Library/Application\ Support/Ryujinx/Config.json \
      ~/Library/Application\ Support/Ryujinx/profiles \
      ~/Library/Application\ Support/Ryujinx/system \
      ~/Library/Application\ Support/Ryujinx/sdcard \
      ~/Library/Application\ Support/Ryujinx/bis "$H/"

# 3) 阳性对照（AppleEvent quit）
/tmp/w1/tools/run-round.sh  --round C1-positive-control --duration 180 --activate --quit-after 20
# 4) 分支 C 对照（显式 SIGTERM）
/tmp/w1/tools/run-round2.sh --round N2-sigterm-control --duration 120 --activate --sigterm-after 20
# 5) 矩阵轮
/tmp/w1/tools/run-round.sh  --round C2-locked-front --duration 900 --activate
/tmp/w1/tools/run-round2.sh --round C3-locked-front-game --duration 720 --activate --game '<game>.xci'
/tmp/w1/tools/run-round2.sh --round C4-background --duration 720 --other-app Finder
```

判据速查：

```bash
rg -N 'event=(posix\.signal|desktop\.ShutdownRequested|window\.Closing|desktop\.Exit)' /tmp/w1/runs/C2-locked-front/exitprobe.log
ls -lt ~/Library/Logs/DiagnosticReports/Ryujinx-*.ips | head -5   # 崩溃报告差集
stat -c '%Y' /Applications/Ryujinx.app                           # 期望 1796480548（未变）
```

## 9. 证据索引

| 路径 | 内容 |
|---|---|
| /tmp/w1/probe-app/Ryujinx.app | 探针版 app（175 MiB，codesign verify 通过，build-info.json 825 B） |
| /tmp/w1/runs/<round>/{summary.txt,actions.log,sampler.log,exitprobe.log,console.log} | 每轮：存活/退出码、动作时间线、5 s 采样、探针日志、应用控制台 |
| /tmp/w1/tools/run-round.sh · run-round2.sh | 矩阵 harness（caffeinate -d -u -w PID、隔离 home、精确 pid kill） |
| /tmp/w1/tools/appctl.m | CGSession 锁屏状态 + NSRunningApplication activate/terminate 小工具 |
| ~/Library/Logs/DiagnosticReports/Retired/Ryujinx-2026-12-05-{223649,223955,224155,225922}.ips | 四次 SIGABRT（223649/223955 = C1 v1/v2，含早期 swizzle；224155 = C0b 无探针对照，缺陷实证；225922 = C1b osascript）。注：23:00 系统把该目录已有报告滚入 Retired/，故 23:00 之后的轮次需用 find 同时查两处 |
| build/t4/Ryujinx/src/Ryujinx/UI/Helpers/ExitProbe.cs | 探针本体（741 行，env 门控） |
| build/t4/Ryujinx/src/Ryujinx/Program.cs | 集成点：ExitProbe.Initialize（StartWithClassicDesktopLifetime 前）+ ProcessExit 钩子（:255 处） |
| build/t4/Ryujinx/src/Ryujinx/UI/RyujinxApp.axaml.cs | 集成点：AttachToLifetime / AttachToWindow（OnFrameworkInitializationCompleted） |

## 10. 限制与未达成

1. **C3 的「解锁」前提不可得**：会话自 09:54 起锁屏（CGSSessionCopyCurrentDictionary → screen_locked=1、frontmost=loginwindow），解锁需要用户密码；C3 用「锁屏 + 游戏运行 + 无输入」复刻历史现场，与 C2 的差别是「有无游戏负载」，报告中如实标注。
2. 历史退出未复现，F4 的「唯一发起者」判据未取得；本轮交付**排除证据 + 形态收敛**（§6），对应计划 §3.4 的退路分支。
3. 探针只覆盖托管层与 AppKit 收尾路径；若历史发起者是**另一个进程直接操作 WindowServer 窗口树**（非 AppleEvent、非信号），本探针无法直接归属，只能通过「无 Close 事件却有窗口消失」间接判定。
4. 每轮上限 12–15 min，长于 15 min 的慢效应（例如系统在 20 min 后回收资源）不在本轮覆盖范围；F-03 的无探针对照 N3 取 12 min（722 s），未跑到 15 min。
5. 本轮为 t14 修复轮（F-01..F-04）：C0 已作废（quit ok=0 未投递）、成本数字改为 sampler 实测区间、补 N3 无探针长时对照、ExitProbe 注释改为准确表述；未重跑 C2/C3/C4，未改 scripts/。
## 11. 验收项对照（可直接复跑）

| # | 验收项 | 命令 | 实测结果 |
|---|---|---|---|
| 1 | 默认路径不建 exitprobe.log，且源码有门控 | rg -n 'RYUJINX_EXIT_PROBE' build/t4/Ryujinx/src/Ryujinx/UI/Helpers/ExitProbe.cs；N1 轮 | 门控常量 EnableVariable/LogPathVariable 命中；N1 probe_lines=0，/tmp/w1 与隔离 home 内 find exitprobe.log 均无输出，真实 ~/Library/Logs/Ryujinx/exitprobe.log 不存在 |
| 2 | 探针版构建成功、codesign 通过、产物在 /tmp/w1、/Applications 未动 | scripts/build-source-app.sh --out /tmp/w1/probe-app --no-smoke；codesign --verify --deep --strict /tmp/w1/probe-app/Ryujinx.app；stat -c '%Y' /Applications/Ryujinx.app | 构建 exit 0，175 MiB；codesign exit 0（valid on disk / satisfies its Designated Requirement）；/Applications/Ryujinx.app mtime=1796480548 与基线一致，Info.plist sha256 758abc67…e969ff 未变 |
| 3 | C1 阳性对照命中 | /tmp/w1/runs/C1-positive-control/exitprobe.log | window.Closing close_reason=ApplicationShutdown、desktop.ShutdownRequested（ObjC 栈含 _handleAEQuit）、desktop.Exit exit_code=0；C1b 用字面 osascript 复现 |
| 4 | C2–C4 各一轮记录（+ F-03 无探针对照 N3） | /tmp/w1/runs/{C2-locked-front,C3-locked-front-game,C4-background-finder,N3-no-probe-long}/summary.txt | C2 901 s / C3 721 s / C4 723 s / N3 722 s，全部 alive_at_deadline=yes，退出码 137（harness SIGKILL），new_ips=0，探针日志 41/27/28/0 行 |
| 5 | 报告给出 A/B/C 结论或排他证据 | 本文件 §1、§6 | A 排除（terminate 必崩，C0b 无探针复现）、B 排除（无 NSSupportsAutomaticTermination 且同走 terminate）、C 排除（N2 143+signal=15）；退路分支 + 形态收敛到托管窗口关闭 |

验收命令串（本报告最后一节，可直接复制执行）：

```bash
rg -n 'RYUJINX_EXIT_PROBE' build/t4/Ryujinx/src/Ryujinx/UI/Helpers/ExitProbe.cs
scripts/build-source-app.sh --out /tmp/w1/probe-app --no-smoke
codesign --verify --deep --strict /tmp/w1/probe-app/Ryujinx.app; echo rc=$?
test -s reports/runtime/F4-exitprobe-2026-12-05.md; echo "report_nonempty_rc=$?"
rg -n 'C1|C2|C3|C4' reports/runtime/F4-exitprobe-2026-12-05.md | wc -l
```
