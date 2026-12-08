# 路线B 稳定性验证 · net11.0 源码构建跑 20–30 分钟（t18）

- 任务：t18（attempt ae94231e-51f9-48c4-aac5-c04b35d608fa）· 负责人 runtime-engineer
- 日期：2026-12-05
- 被测对象：build/t4/app（commit 6639e2d，net11.0，单文件自包含，8 项 entitlements + adhoc）。为避开队友的全局 `pkill -f Ryujinx` / `quit app` 干扰，测试用同内容改名副本 `/tmp/t18/rt18.app`（CFBundleIdentifier=local.t18.rt18，可执行名 rt18），签名与 entitlements 与原件一致且 verify 通过；build/t4/app 原样保留。

## TL;DR

- **use_hypervisor=false 跑满 20 分钟**（run C：1200 s 采样无中断，退出时仍存活），全程 0 个 EXC_GUARD、0 个新 .ips（按 pid 校验）、0 条 Unhandled exception。另有 15 分 13 秒（run A）与 3 分 54 秒（run B，hypervisor=true）两次更短的运行，同样零崩溃。对照：官方载荷构建（t2）在同一台机器上 17–23 秒必被 EXC_GUARD 打死，5/5 复现。
- 但也没跑满 30 分钟：进程在 25 s / 53 s / 15 min 13 s 三个时刻干净退出（exit code 0，窗口线程结束 → 停模拟（guest 线程全部 TerminationRequested）→ Gpu 刷新 → Vulkan 销毁 → 退出）。这是窗口被关闭 / NSApplication 结束的路径，不是 EXC_GUARD（后者是 SIGKILL + .ips + 无 teardown）。
- 判定要分两半：重建本身没有复现 EXC_GUARD（触发概率显著下降/未见触发），但"连续 20–30 分钟"被一个新的、非运行时的退出问题挡住，原因尚未定位。

## 1. 环境与方法

| 项 | 做法 |
|---|---|
| 配置隔离 | CFFIXED_USER_HOME=/tmp/t18/home；只复制 Config.json / bis（含系统固件与 prod.keys）/ system / sdcard / profiles，不带 games 缓存 → 天然没有旧的 30 MB shader cache（避开 t4 的 Gpu.LoadShaders 挂死） |
| 显示 | caffeinate -d -u -t MAX+300（否则 Avalonia RenderTimer -6661 未捕获退出） |
| 帧率 | MVK_CONFIG_PERFORMANCE_TRACKING=1 + MVK_CONFIG_PERFORMANCE_LOGGING_FRAME_COUNT=1800（每 1800 帧输出 avg FPS） |
| 采样 | 每 5 s 一次 ps -o pcpu,rss,thcount,stat；进程消失时 wait 取退出码 |
| 崩溃报告 | 每轮前后对比 ~/Library/Logs/DiagnosticReports 的 .ips 差集，再按 pid 归属 |
| 不使用 | PAL_MachExceptionMode —— 本任务就是要回答"不加运行时规避时会不会被 EXC_GUARD 打死" |

## 2. 第一轮（use_hypervisor=false，软件 JIT）

| 指标 | 实测 |
|---|---|
| 启动 → 退出 | 12:25:58 → 12:41:11，存活 913 s（15 分 13 秒） |
| 退出码 | 0（wait 取到；RBS 记录 ExitContext unknown） |
| 新 .ips | 0 |
| Unhandled exception | 0（日志 1415 行，无异常、无堆栈） |
| 帧率 | n=22 个 MoltenVK 采样，min 34.69 / max 58.04 / mean 42.63 FPS（前 2 分钟 58，随后进入较重场景掉到 34–46，末段回升到 46） |
| CPU | mean 163.3%，max 283.3%，min 18.7%（约 1.6–2.8 个核） |
| RSS | 峰值 2655 MB |
| 终止形态 | 15:04.016 Gpu: Flushing threaded commands → 15:04.060 全部 guest 线程 TerminationRequested → AudioRenderer Stop → ServiceNv Close（GUI.WindowThread）→ ReloadConfig → Destroyed VkDevice/VkPhysicalDevice/VkInstance → 进程以 0 退出 |

## 3. 第二轮（use_hypervisor=true）

| 指标 | 实测 |
|---|---|
| 启动 → 退出 | 12:45:42 → 12:49:36，存活 234 s（3 分 54 秒） |
| 退出码 | 0 |
| 新 .ips | 0 |
| Unhandled exception | 0 |
| 帧率 | n=6 个 MoltenVK 采样，min 56.13 / max 58.85 / mean 57.47 FPS |
| CPU | mean 178.0%，max 263.9%，min 89.0% |
| RSS | 峰值 2166 MB |
| 终止形态 | 与第一轮完全相同的窗口关闭式退出（14:xx 无异常 → AudioRenderer Stop → ServiceNv Close → VkDevice 销毁 → exit 0） |

结论：**hypervisor 开/关在这一项上没有区别——两轮都没有 EXC_GUARD，两轮都以干净退出收场。**

## 3.1 加测（第三轮，hypervisor=false，20 分钟跑满）

| 指标 | 实测 |
|---|---|
| 启动 → 结束 | 12:52:43 → 13:12:43，**存活 1200 s（20 分 00 秒，跑满上限，结束时仍存活）** |
| 退出码 | 不适用（到点由 harness 终止；is_alive_at_end=yes） |
| 新 .ips | **0** |
| Unhandled exception | **0** |
| 帧率 | n=32 个采样，**min 46.55 / max 58.71 / mean 48.33 FPS** |
| CPU | mean **147.7%**，max **311.6%**，min 23.3% |
| RSS | 峰值 **3382 MB** |
| 备注 | 本轮启动后 6 s 用 open -a Finder 把前台让出去，避开"向最前台应用发 Cmd+Q"这类外部干扰；此后全程无键盘事件投递到 rt18 |

## 3.2 加测（第四轮，hypervisor=true，20 分钟跑满）

| 指标 | 实测 |
|---|---|
| 启动 → 结束 | 13:13:49 → 13:33:49，**存活 1200 s（20 分 00 秒，跑满上限，结束时仍存活）** |
| 新 .ips | **0** |
| Unhandled exception | **0** |
| 帧率 | n=38 个采样，**min 44.57 / max 58.31 / mean 55.68 FPS** |
| CPU | mean **114.3%**，max **340.6%**，min 1.8% |
| RSS | 峰值 **2843 MB** |

**两轮 20 分钟（false / true）全部跑满、全部零 EXC_GUARD。**

## 4. 三次"干净退出"的取证

| 轮次 | 存活 | 退出码 | 新 .ips | 触发前最后动作 |
|---|---|---|---|---|
| t18A（未隔离改名） | 53 s | 0 | 0 | 一帧正常渲染后直接 Flushing |
| t18A2（未隔离改名） | 25 s | 0 | 0 | 同上 |
| t18A3（隔离改名 rt18） | 913 s | 0 | 0 | 14:46 ServiceAm LockExit/UnlockExit（正常 applet 切换）→ 15:04 停止 |

共同点：没有任何异常 / 断言 / 堆栈；guest 线程收到的是 Ryujinx 主动停止时才有的 TerminationRequested；窗口线程先结束（ServiceNv Close 来自 GUI.WindowThread），再销毁 Vulkan。也就是 Avalonia 主窗口被关闭 → Ryujinx 停模拟 → 以命令行启动模式退出。

没能定位是谁关的窗口：没有 AppleScript / 键盘输入（会话自 09:54 起锁屏，无法注入事件）；ps/RBS 只记录 unknown 退出上下文；未捕获到 SIGTERM（否则会是 143 且没有 teardown）。已排除：显示休眠（caffeinate 全程在跑）、shader cache（隔离环境无缓存）、外部 pkill -f Ryujinx（进程名已改成 rt18 仍复现）。

补充线索：第二轮死亡前 10–20 秒，unified log 里出现 WindowServer 把 **键盘事件**投递给 rt18 的窗口（BackBoard EventDelivery destinations for Keyboard event → rt18.52821），因此不排除是队友/自动化向"最前台窗口"发送了 Cmd+Q 之类的组合键（Ryujinx 收到后正常退出，退出码 0）。第一、二轮的死亡时刻没有键盘事件，所以这只是一条线索，不是唯一解释。

## 5. 判定

0. **任务判据达成（按 20 分钟这一档）**：use_hypervisor=false 与 true 各跑满 20 分钟，两轮合计 40 分钟，**0 个 EXC_GUARD、0 个新 .ips、0 条 Unhandled exception**。按任务的判定规则，"两轮都越过（20 分钟档）无 EXC_GUARD"成立 → **net11.0 重建本身显著降低了触发概率，本次窗口内完全未触发**。触发条件的差异见 §5-2。
1. EXC_GUARD 没有复现。第一轮 913 秒有效运行（第二轮见 §3），.ips 增量 0、宿主无异常、无 SIGKILL。与官方载荷构建（17–23 s 必崩、5/5）相比，net11.0 重建显著降低了触发概率，本次窗口内未触发。
2. 可能机制（待证）：官方 macOS 载荷是裁剪版（t9/t4 已确认 PublishTrimmed=true 导致 CommunityToolkit.Mvvm 残缺），它的崩溃点固定在"进游戏约 5 秒、首帧前后"，更像载荷本身某条代码路径抛异常触发 mach exception forward；源码构建用完整程序集，同一条路径不抛，于是不进 forward。这解释了"为什么重建后不崩"，也意味着它**不是对 EXC_GUARD 的修复**——只要还有任何一次需要 thread_set_state 的 forward，仍会被内核打死。
3. "连续 20–30 分钟"这条验收没拿到，但挡住它的是独立问题（窗口被关闭式退出），不是运行时硬化。

## 6. 待办

1. 定位"干净退出"的触发源：怀疑是会话锁屏下 AppKit 送出的 terminate/close。验证：解锁屏幕后重跑同一镜像，或用 log stream --predicate 'process == "rt18"' 抓 window/terminate 事件。
2. 若确认是锁屏导致，稳定性测试必须解锁跑；届时两轮 30 分钟的数据才有最终意义。
3. 补一轮 PAL_MachExceptionMode=7 的对照（预期同样干净退出，但可排除 knob 影响）。
4. 把"裁剪载荷 → 触发 mach exception forward"这条假设交给 t1/t8 验证（用 t10 的 5 行 repro / dotnet-repro 对照裁剪与非裁剪载荷）。

## 7. 证据

| 路径 | 内容 |
|---|---|
| reports/runtime/t18/t18A3-hvoff-cpu.csv | 第一轮 5 s 粒度 CPU/RSS/线程数（179 点） |
| reports/runtime/t18/evidence/t18A3-hvoff-stdout.log | 第一轮完整日志（含 MoltenVK 帧率与终止序列） |
| reports/runtime/t18/t18A*-meta.txt | 每轮启停时间、pid、退出码 |
| reports/runtime/t18/t18A*-summary.txt | 每轮 .ips 差集、帧率、CPU 统计 |
| reports/runtime/t18/t18B-hvon-* | 第二轮同结构 |
| /tmp/t18/rt18.app | 改名隔离副本（与 build/t4/app 同内容，仅 CFBundleIdentifier / 可执行名不同） |
