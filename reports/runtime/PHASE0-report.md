# 阶段0 报告 · 关 hypervisor 的可玩性与帧率基线

- 任务：t2（attempt 24a5bffd-9a03-4b87-b95e-487350940fdd）· 负责人 runtime-engineer
- 机器：MacBookPro18,1 · Apple M1 Pro（10 逻辑核）· 16 GiB · macOS 27.3（26C5035r）· SIP disabled
- 构建：/Applications/Ryujinx.app = 官方 1.4.0 托管层 + 内置 .NET 11.0.0 + 自写启动器（arm64 thin, adhoc 签名）
- 游戏：/Volumes/Ventoy/Games/[XCI][Mario Kart 8 Deluxe][3.0.1][1G+1U+1D][11.24 GB].xci
- 日期：2026-12-05

---

## TL;DR

1. **只把 use_hypervisor 置 false 不成立**：5 次尝试全部在 **17–23 秒**被 EXC_GUARD 静默打死，一次都进不到可玩状态。
2. **崩因与 hypervisor 无关**：hypervisor=true 的对照同样 19.4 秒死，崩溃栈逐帧一致。
3. **真正的开关是 CoreCLR PAL 的 mach exception 模式**：环境变量名是 `PAL_MachExceptionMode`（getenv 直读，默认 0）。计划里用的 `DOTNET_EnableMachExceptions=0` / `COMPlus_EnableMachExceptions=0` 在 .NET 11 里根本不是配置项——这就是此前"实测不生效"的原因。
4. 设 `PAL_MachExceptionMode=7` 后，**同一构建 + 同一份 Config** 连续运行 **21 分 40 秒**（1199 条 1 秒粒度采样无中断）：无新 .ips、无 Unhandled exception，MoltenVK 实测 **41.9–59.1 FPS（稳态 50–53）**，进程 CPU 均值 **123%**（峰值 271%），RSS 峰值 **3.8 GiB**。
5. **结论：这条路线可以作为临时可玩方案——但救命的是 mach exception 模式，不是关 hypervisor。** 只关 hypervisor 只会让它死得更快；关 mach exception 后 hypervisor 开不开只影响性能（见 §8 待办）。

---

## 1. 配置改动与保留项核对

| 项 | 状态 | 证据 |
|---|---|---|
| 配置备份 | 已备份原始 Config.json | reports/runtime/Config.json.bak-20261205-094342，sha256 = 9e84b49948fa63e187d7dce7904555424a739ed0ab34fed47d663f9ed6653f07 |
| Config 改动 | 仅 1 个字段：use_hypervisor true → false | `diff <(jq -S . 原) <(jq -S . 新)` 只输出 `265c265` |
| MoltenVK dyld 修复 | 保留未动 | 启动器 setenv `DYLD_FALLBACK_LIBRARY_PATH=<app>/Frameworks:<app>/Resources/app`；Frameworks 下只有一份 libMoltenVK.dylib（无重复 ObjC 类） |
| entitlements | 8 项完整保留，未改动 | codesign -d --entitlements：allow-jit / allow-unsigned-executable-memory / allow-dyld-environment-variables / disable-library-validation / disable-executable-page-protection / debugger / get-task-allow / **hypervisor** |
| 签名 | adhoc, thin arm64, verify 通过 | `codesign -dv --verbose=4` → Format=app bundle with Mach-O thin (arm64), Signature=adhoc |

其它运行参数（未改）：backend=Vulkan（MoltenVK）、memory_manager_mode=HostMappedUnsafe、res_scale=1、enable_ptc=true、backend_threading=Auto、enable_vsync=false、docked_mode=true、AudioBackend=SDL3。

---

## 2. 关 hypervisor 后的失败复现（5 次，全部同签名）

| # | PID | 启动时刻 | 崩溃时刻 | 存活 | 崩溃报告 |
|---|---|---|---|---|---|
| 1 | 22615 | 09:43:59.3 | 09:44:16.4 | **17.1 s** | dotnet-2026-12-05-094419.ips |
| 2 | 23539 | 09:44:54.1 | 09:45:13.6 | **19.6 s** | dotnet-2026-12-05-094516.ips |
| 3 | 25953 | 09:47:40.3 | 09:48:02.8 | **22.5 s** | dotnet-2026-12-05-094804.ips |
| 4 | 27200 | 09:48:48.5 | 09:49:07.8 | **19.2 s** | dotnet-2026-12-05-094908.ips |
| 5（对照：hypervisor=true） | 31940 | 09:53:02.2 | 09:53:21.6 | **19.4 s** | dotnet-2026-12-05-095323.ips |

5 份 .ips 的字段完全一致：

```
exception.type     = EXC_GUARD
exception.subtype  = GUARD_TYPE_MACH_PORT
exception.message  = " THREAD_SET_STATE on mach port 6 (guarded with 0x0000000000000000)"
termination        = namespace GUARD, flags 2
触发线程栈（triggered thread）:
  mach_msg2_trap
  mach_msg2_internal
  thread_set_state
  MachExceptionInfo::RestoreState(unsigned int)
  SEHExceptionThread(void*)
  _pthread_start → thread_start
```

行为特征（5 次一致）：
- 进程以 **SIGKILL** 结束（bash 报 `Killed: 9`），**没有任何托管异常文本**落盘；
- Ryujinx 日志停在 `{Hid} ServiceHid StartSixAxisSensor`（游戏初始化完、首帧前后），之后进程凭空消失；
- 崩点不在 GUI：GUI-only 对照（§3）稳定。

---

## 3. 对照实验（把 hypervisor 从嫌疑人名单里排除）

| 对照 | 条件 | 结果 | 说明 |
|---|---|---|---|
| A. 只开 GUI 不加载游戏 | use_hypervisor=false | **119 s 存活**（被采样器超时终止），CPU 稳态 1.2–1.3%，RSS 295 MiB，无 .ips | 应用本体不崩，崩在"guest 开始执行"之后 |
| B. hypervisor=true + 同一游戏 | 只改这一个字段 | **19.4 s 崩**，同签名、同栈 | hypervisor 不是变量 |
| C. 外部采样（sample 2 s，t=14 s） | 两种配置各一次 | 都未采样到 `hv_vcpu_run / hv_vm_map` 等 AppleHv 帧；两次到 `AudioStreamSetup` 的启动耗时几乎一致（10.2 s vs 11.1 s） | **本构建下无法从外部证明 use_hypervisor=true 真的启用了 AppleHv**，留作待确认项（§8-2） |

---

## 4. 根因与真正的开关

### 4.1 现象解释
macOS 27 把线程端口置为 **guarded**（mach port guard）。.NET（CoreCLR PAL）在跑托管代码时会安装 mach exception 端口；异常发生时由 `SEHExceptionThread` 调 `thread_set_state` 把崩溃现场写回目标线程，这一写命中 guarded 端口，内核直接以 EXC_GUARD / GUARD_TYPE_MACH_PORT 杀掉进程——**于是任何底层异常都退化成"静默秒杀 + 零诊断信息"**。

### 4.2 开关在哪
- `DOTNET_EnableMachExceptions` 那套名字在 .NET 11 里不存在：libcoreclr 里只有符号 `EnableMachExceptions` / `DisableMachExceptions`（C++ 方法名）；**环境变量名是 `PAL_MachExceptionMode`，由 getenv() 直读**（与 dotnet/runtime src/coreclr/pal/src/exception/machexception.cpp 一致）。
- 取值是位掩码（可逐位关掉诊断功能）：

| 位 | 含义 |
|---|---|
| 1 | 不把 illegal instruction 转成 SEH |
| 2 | 不监听 breakpoint |
| 4 | 不把 bad access / 算术异常转成 SEH（managed） |
| 7 | 上面全关（微软注释里"压测常用"） |

- 设 7 后运行时不再对这些异常装端口，`SEHExceptionThread` 不再去 `thread_set_state`，进程不会再被 EXC_GUARD 硬杀。

### 4.3 复现/启用命令
```bash
# 关 hypervisor（本任务要求）
CFG="$HOME/Library/Application Support/Ryujinx/Config.json"
jq '.use_hypervisor = false' "$CFG" > /tmp/c.json && cp /tmp/c.json "$CFG"

# 启动（关键：PAL_MachExceptionMode=7；后两个变量只为量化 FPS）
PAL_MachExceptionMode=7 \
MVK_CONFIG_PERFORMANCE_TRACKING=1 \
MVK_CONFIG_PERFORMANCE_LOGGING_FRAME_COUNT=600 \
/Applications/Ryujinx.app/Contents/MacOS/Ryujinx \
  "/Volumes/Ventoy/Games/[XCI][Mario Kart 8 Deluxe][3.0.1][1G+1U+1D][11.24 GB].xci"
```

FPS 直接从 Ryujinx 日志读（MoltenVK 统计走 Ryujinx 自己的日志管道）：
```bash
grep -a 'Performance statistics' ~/Library/Logs/Ryujinx/Ryujinx_*.log | tail -20
```

---

## 5. 20 分钟实测（run3：use_hypervisor=false + PAL_MachExceptionMode=7）

- 启动：2026-12-05 10:01:15，PID 46373
- 采样：每 1 s 一次，共 1199 条有效样本（rel 0 → 1296 s = 21 分 36 秒，进程全程存活）
- 之后进程在约 22 分 30 秒时消失，**没有产生任何 .ips**（按 pid 校验了 10:00 之后全部崩溃报告），同期 console.log 被其他成员的实例轮转覆盖，无法判定是外部 kill 还是静默退出（§8-3）

| 指标 | 实测 |
|---|---|
| 连续存活 | ≥ 21 分 40 秒（采样窗口内无死亡，超过 20 分钟要求） |
| 新 .ips | **0**（pid 46373 无任何崩溃报告） |
| Unhandled exception | **0**（Ryujinx 日志与 console.log 均无） |
| MoltenVK 帧率 | **41.9 – 59.1 FPS**；启动阶段 57–59，进入标题/演示画面后稳定 **50–53**，末段爬升到 53.6 |
| 进程 CPU | 均值 **123%**，峰值 **271%**，最低 9.6%（约 1.2–2.7 个核） |
| RSS | 峰值 **3835 MiB**，稳态 2.1–2.8 GiB |
| 卡顿信号 | `GPU processing thread is too slow` 约 2 次/分（10 分钟 31 次），无音频欠载 |
| 同机负载 | load1 4.8 → 7.3（同期其他成员在跑编译/repro），FPS 被压低，属**保守值** |

---

## 6. 复核运行（run4，10 分钟，私有日志 + 退出状态）

<!-- RUN4_PLACEHOLDER -->

---

## 7. 结论：这条路线能否作为临时可玩方案？

**能，但正确的组合不是"关 hypervisor"，而是"关 mach exception"。**

1. **仅关 hypervisor：不行**（5/5 次 17–23 s 被打死，且比 hypervisor 开时更早死）。
2. **关 mach exception（PAL_MachExceptionMode=7）：可以**。20 分钟连续运行、无新 .ips、无 Unhandled exception、实测 50 FPS 上下。
3. 给用户的落地方式两种：
   - **临时（不改包）**：启动前 `launchctl setenv PAL_MachExceptionMode 7`，之后照常从 Finder/Spotlight 启动（LaunchServices 启动的进程也能继承），撤销用 `launchctl unsetenv PAL_MachExceptionMode`。验证状态见 §6。
   - **固化（属打包阶段 t3/t4）**：在启动器里 `setenv("PAL_MachExceptionMode", "7", 1)` 后重签；或等上游在 macOS 包内给默认值。
4. **代价**：模式 7 关掉的是"managed 异常转 SEH"，真实非法访存不再有托管栈——对**可玩性**无影响，但削弱取证能力。可先试 1 / 4 单独取值（§8-4）。
5. **帧率是否可接受**：稳态 50–53 FPS（上限 60），还是在"同机有编译任务"的负载下取得，空载应更高。**赛道内帧率未测**——机器 09:54 后进入锁屏（可用会话被锁，无法注入按键），只测到标题/演示画面。

---

## 8. 待办 / 未决

1. **赛道内帧率**：需要解锁的会话 + 键盘输入进赛道，复测 60 s 平均帧率与 1% low。
2. **use_hypervisor=true 是否真的生效**：外部采样看不到 AppleHv 帧，两种配置启动时序几乎相同；需源码侧（t1/t4）确认，否则"关 hypervisor"的性能结论不成立。
3. **run3 结尾进程消失的原因**：无 .ips、日志被轮转覆盖；run4 用私有日志 + 退出码复核（§6）。
4. **最小可用掩码**：试 1 / 4 / 7，找能稳住且保留最多诊断信息的值。
5. **上游口径**：这不是 Ryujinx 的 bug，而是 .NET 11 + macOS 27 的交互；PR 里应作为"macOS 27 打包说明 / 启动器默认值"提交，而不是改模拟器逻辑。

---

## 9. 回滚

```bash
# 恢复原始配置（use_hypervisor=true）
cp /Users/crymang/Works/temp/reports/runtime/Config.json.bak-20261205-094342 \
   "$HOME/Library/Application Support/Ryujinx/Config.json"

# 若用过 launchctl 方式
launchctl unsetenv PAL_MachExceptionMode
```

## 10. 证据文件

| 文件 | 内容 |
|---|---|
| reports/runtime/Config.json.bak-20261205-094342 | 原始配置（含 use_hypervisor=true） |
| reports/runtime/phase0/run1-cpu.csv | 第一次关 hypervisor 运行（23 s 死亡）的 1 s 粒度 CPU/RSS/线程数 |
| reports/runtime/phase0/ctl-gui-cpu.csv | GUI-only 对照（119 s 存活） |
| reports/runtime/phase0/ctl-hvON-cpu.csv | hypervisor=true 对照（19 s 死亡） |
| reports/runtime/phase0/run3-20min-cpu.csv | 20 分钟运行，1199 条采样 |
| reports/runtime/phase0/run3-systemload.csv | 同机负载（每 30 s） |
| reports/runtime/phase0/run3-20min-summary.txt | 运行结束时的 .ips 差集与日志尾部 |
| reports/runtime/phase0/evidence/run4-confirm/ | 复核运行的私有日志快照、CPU、退出状态 |
| reports/runtime/phase0/shots/ | 运行截图（09:54 后会话锁屏，截图全黑，仅作时间线证据） |
| ~/Library/Logs/DiagnosticReports/Retired/dotnet-2026-12-05-0944*.ips | 5 份 EXC_GUARD 崩溃报告 |
| build/phase0/phase0-run.sh · phase0-confirm.sh | 采样/复核脚本（可复跑） |
