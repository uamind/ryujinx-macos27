# DIAG — Ryujinx / .NET 11 在 macOS 27.3 上 EXC_GUARD 的根因取证

- 取证日期：2026-12-05（本机 macOS 27.3 / 26C5035r / M1 Pro / SIP disabled）
- 取证对象：`/Applications/Ryujinx.app`（官方 1.4.0 托管层 + 内置 .NET 11.0.0 + 自研 launcher）
- 关联任务：t1 — 取证 EXC_GUARD 根因并给出判定
- 产物目录：`docs/diag/`（探针源码、证据抽取、本报告）

---

## 0. 结论（先给判定）

**EXC_GUARD 与 Apple Hypervisor、与 GPU/MoltenVK 都不是因果关系。**

真正的原因是一条 .NET 运行时（coreclr PAL）自身的代码路径 + 一个 macOS 27.3 的内核行为变化：

1. macOS 27.3 内核**把 `thread_set_state()` 变成了一次 guard 违规**：任何普通进程对任意 thread port 调 `thread_set_state`，内核不等返回就投递
   `EXC_GUARD / GUARD_TYPE_MACH_PORT / THREAD_SET_STATE` 并 **SIGKILL 进程**。
   这不取决于目标线程是否被 suspend、不取决于签名/entitlement（已做对照实验）。
2. coreclr 的 SEH 线程 `SEHExceptionThread` 在**「转发异常（forward exception）」**分支里调用
   `MachExceptionInfo::RestoreState(threadPort)`，后者连做三次 `thread_set_state`（flavor 6 / 17 / 15）。
3. 于是：只要走到「转发」这条路，进程就在第 3 步被内核硬杀。**托管层没有任何机会创建异常对象、打印类型或消息**——这就是「静默崩溃」的全部原因。

| 判定项 | 结论 | 置信度 |
|---|---|---|
| EXC_GUARD 的直接触发点 | coreclr `MachExceptionInfo::RestoreState` 的 `thread_set_state`，被 macOS 27.3 内核 guard 打死 | **0.95**（三重印证：现场栈 + 隔离复现 + 内核日志） |
| 与 `hv_vm_map` Denied 的关系 | **无关**。hv 失败是一条普通托管异常，会正常抛 `System.Exception: Unexpected result "Denied"`，不走 Mach 异常端口 | **0.90** |
| 与 GPU / MoltenVK 的关系 | **不是直接原因**。GPU 侧失败表现为「render 线程未处理托管异常 → abort（EXC_CRASH）」，是**另一个**崩溃家族（20:58/21:00/21:02 三次） | **0.85** |
| 触发「转发路径」的那个底层异常是什么 | **未定**。需要一次可用的调试/插桩运行（本机 lldb 不可用，见 §7） | **0.30** |

> 一句话给路线选择用：**换签名、加 entitlement、关 hypervisor 都绕不过它；只有改 coreclr（路线 B）或让进程永不进入 forward 分支，才能真正解决。**

---

## 1. 崩溃签名（现场，逐字段）

取自 4 份真实崩溃报告（`~/Library/Logs/DiagnosticReports/Retired/dotnet-2026-12-04-{212254,212554,212710,213431}.ips`），四次**完全同签名**：

~~~json
{
  "procPath": "/Applications/Ryujinx.app/Contents/Resources/dotnet/dotnet",
  "exception": {
    "type": "EXC_GUARD",
    "subtype": "GUARD_TYPE_MACH_PORT",
    "message": " THREAD_SET_STATE on mach port 6 (guarded with 0x0000000000000000)",
    "violations": ["THREAD_SET_STATE"],
    "codes": "0x0000000009c00006, 0x0000000000000000",
    "guardId": 0
  },
  "termination": { "namespace": "GUARD", "flags": 2, "code": 2305843030688530438 },
  "faultingThread": 1
}
~~~

崩溃线程（thread 1，未命名，非主线程）栈：

~~~
mach_msg2_trap
mach_msg2_internal
thread_set_state
MachExceptionInfo::RestoreState(unsigned int)
SEHExceptionThread(void*)
_pthread_start
thread_start
~~~

### 1.1 重要纠正：`mach port 6` 里的 **6 不是端口号**

报告里 `port: 6` / 内核日志 `target=0x6` 是**线程状态 flavor（`ARM_THREAD_STATE64 = 6`）**，不是 mach port 名。证据：

- 探针进程里实际端口是 259 / 7939，内核仍报 `target=0x6`；
- 改用 `ARM_DEBUG_STATE64`（flavor 15）时，内核报 `target=0xf`：

~~~
[kernel] ERROR: [probe_guard:34172] EXC_GUARD AST: type=0x1 flavor=0x5 target=0x6 code=0x2000000500000006
[kernel] ERROR: [probe_guard:34219] EXC_GUARD AST: type=0x1 flavor=0x5 target=0xf code=0x200000050000000f
~~~

其中 `flavor=0x5` = `kGUARD_EXC_THREAD_SET_STATE`（见 `mach/port.h:456`），`0x20000005` 是同义的 guard 编码。

**影响**：后续排查不要再去找「port 6 是谁的 port」，那条线是死路。日志里 `target=0x6` 只说明「死在第 1 次 thread_set_state（ARM_THREAD_STATE64）」。

---

## 2. 代码路径（对 `libcoreclr.dylib` 的静态取证）

对象：`/Applications/Ryujinx.app/Contents/Resources/dotnet/shared/Microsoft.NETCore.App/11.0.0/libcoreclr.dylib`（符号未剥离，可直接 objdump）。
完整反汇编摘录见 `docs/diag/evidence/coreclr-static-analysis.txt`。

### 2.1 `MachExceptionInfo::RestoreState(unsigned int threadPort)`

~~~
371fc8  add  x2, x0, #0x18      ; state buffer
371fcc  mov  x0, x1            ; x0 = threadPort  <- 参数就是消息里带回来的 thread port
371fd0  mov  w1, #0x6          ; ARM_THREAD_STATE64
371fd4  mov  w3, #0x44         ; count 68
371fd8  bl   thread_set_state  ; <- 进程在这里被内核 EXC_GUARD 打死
371fe0  mov  w1, #0x11         ; flavor 17 (ARM_EXCEPTION_STATE64)
371ff0  bl   thread_set_state
372000  mov  w1, #0xf          ; flavor 15 (ARM_DEBUG_STATE64)
372008  bl   thread_set_state
~~~

三次调用的失败分支（`.cold.1/2/3`）只是 `UTIL_SetLastErrorFromMach` + `SetLastError`——**代码设计上预期它会「返回错误」并且可以忽略**。但内核根本不给返回值：第一次调用就直接 SIGKILL。这就是「观测不到异常」的机械原因。

### 2.2 `RestoreState` 在 `SEHExceptionThread` 里只有**一个**调用点，且在 forward 分支

~~~
$ objdump --disassemble-symbols=__Z18SEHExceptionThreadPv libcoreclr.dylib | grep 0x371f9c
371968:  bl  0x371f9c <MachExceptionInfo::RestoreState(unsigned int)>
~~~

而 0x371968 位于**唯一**由 `IsForwardExceptionRequest()` 守护的分支内（0x371918 → 0x3724e0）。消息分类判据：

| 判定函数 | 判据 | 含义 |
|---|---|---|
| `IsSetThreadRequest` | `msgh_id == 1` | coreclr 内部：请求设置某线程上下文 |
| `IsForwardExceptionRequest` | `msgh_id == 2` | **coreclr 内部：转发异常请求** |
| `IsExceptionNotification` | `2405 <= msgh_id <= 2407` | 内核异常通知（`mach_exception_raise*`） |

**关键推论**：现场死掉的那条消息 **不是内核异常通知**（2405–2407），而是 **coreclr 自己产生的 `msgh_id == 2` 的 forward 请求**。
`MachMessage::SendForwardException(dstPort, MachExceptionInfo*, CPalThread*)` 明确把 `msgh_id=2`、把 `MachExceptionInfo`（1360 字节）拷到消息体 +0x28，并把 `dstPort` 写进 `msgh_remote_port` 后发出。

所以现场故事是：**内核异常通知 → coreclr 决定「转发」→ 发 msgh_id=2 到某个 port → 该消息回到 coreclr 自己的异常接收口 → SEH 线程按 forward 处理 → RestoreState → thread_set_state → 内核 EXC_GUARD → SIGKILL。**

### 2.3 为什么「正常的 SIGSEGV」不会死

内核异常通知（2405）走的是另一条分支，只做 `MachExceptionInfo` 解析 + 映射成 SEH 记录，**不调用 `thread_set_state`**。所以常见原生故障仍然能被翻译成托管异常（实测见 §4）。

### 2.4 过程里没有任何代码调用 `mach_port_guard`

~~~
$ nm -u libcoreclr.dylib | grep -i mach_port_guard              -> 无
$ 遍历 /Applications/Ryujinx.app 下全部 dylib 查 mach_port_guard -> 无
（唯一使用异常端口 API 的是 libcoreclr / libclrjit / libmscordaccore：
  _thread_set_exception_ports / _thread_swap_exception_ports）
~~~

→ **guard 不是进程自己装的，是内核施加的**。这一条把「.NET 自己 guard 了自己的 port」的猜测排除掉。

---

## 3. 隔离复现（不碰 hypervisor、不碰 Vulkan）

源码：`docs/diag/probe_guard.c`、`probe_suspend.c`、`probe_mach.c`（每个 40–90 行，仅 mach API）。

| 实验 | 代码动作 | 结果 |
|---|---|---|
| A `probe_guard self` | `thread_get_state(mach_thread_self())` → `thread_set_state`（同一个 port） | **SIGKILL (exit 137)** |
| B `probe_guard pthread` | 对 pthread 子线程的 port 做同样两步 | **SIGKILL (exit 137)** |
| C `probe_guard flavor15` | 只设 `ARM_DEBUG_STATE64` | **SIGKILL (exit 137)** |
| D `probe_suspend suspended` | 先 `thread_suspend` 再 `thread_set_state` | **SIGKILL (exit 137)**（与是否 suspend 无关） |
| E `pg_gta` / `pg_hv` / `pg_dbg` | 分别带 `com.apple.security.get-task-allow` / `com.apple.security.hypervisor` / `com.apple.security.cs.debugger` 重签 | 仍 **137**（`cs.debugger` 那次退化成 SIGBUS 138，属 adhoc + 受限 entitlement 的 AMFI 噪声，不构成放行） |

每次都留下同样的内核记录：

~~~
kernel: ERROR: [probe_guard:34172] EXC_GUARD AST: type=0x1 flavor=0x5 target=0x6 code=0x2000000500000006 subcode=0x0
kernel: ERROR: [probe_guard:34172] FATAL exception: type=0xc reason=0x17 code=0x2000000500000006 subcode=0x0
kernel: [probe_guard: killed] exiting with signal 9, force exiting the process
~~~

**这一段的意义**：一个完全不懂 hypervisor、不加载 MoltenVK、只有 40 行的 C 程序，能 100% 复现与 Ryujinx 完全一致的崩溃签名。所以 EXC_GUARD 的因，不可能在 hv/GPU 上。

### 3.1 附带：`thread_get_state` 仍然合法

同一实验里 `thread_get_state` 全部成功。被禁的只有 `THREAD_SET_STATE`。所以这不是「线程 port 全禁」，而是**单点硬化**。

---

## 4. .NET 侧对照实验（`docs/diag/dotnet-repro`）

最小 `net11.0` 控制台程序，三种模式：

| 模式 | 代码 | 结果 | 说明 |
|---|---|---|---|
| `throw` | `throw new InvalidOperationException(...)` | 打印 `Unhandled exception. System.InvalidOperationException: managed-baseline-OK` + `Abort trap: 6`（EXC_CRASH） | 托管异常链完全正常，文本可得 |
| `nullref` | 托管空引用 | `Unhandled exception. System.NullReferenceException: ...` + abort | 同上 |
| `segv` | `unsafe { *(int*)0 = 0x41; }`（**真实** EXC_BAD_ACCESS） | 打印 `Unhandled exception. System.NullReferenceException ... at Program.Boom` + abort | coreclr 把内核异常通知翻成托管异常，**没有**走 `thread_set_state`，所以存活 |

结论：**.NET 11 在这台机器上并非「托管异常不可用」，而是「只有 forward/set-thread 这条需要 `thread_set_state` 的路径必死」。**

由此也解释了 2026-12-04 为什么会出现**两个崩溃家族**：

| 家族 | 时间 | 签名 | 含义 |
|---|---|---|---|
| 甲：托管异常未处理 | 20:58:54 / 21:00:07 / 21:02:16 | `EXC_CRASH`，`abort <- PROCAbort <- DispatchManagedException <- IL_Throw`，崩在 **GUI.RenderThread** | 托管 `throw` 逃逸 → 运行时 abort。**有**异常文本（打印到 launcher 重定向的 `~/Library/Logs/Ryujinx/console.log`） |
| 甲'：启动期 | 18:22:39/57/59 / 18:25:27 / 21:28:12 | `EXC_CRASH`，`RunMain <- DispatchManagedException(PAL_SEHException&)`，或 `IL_Throw` on ThreadPool | 启动期原生故障被翻成 SEH，未处理 → abort |
| 乙：EXC_GUARD | 21:22:54 / 21:25:54 / 21:27:10 / 21:34:31 | 见 §1 | forward 路径 → `thread_set_state` → SIGKILL。**不可能**有托管异常 |

逐份摘要见 `docs/diag/evidence/ips-summary-2026-12-04.txt`。

---

## 5. 托管异常类型与消息：可得性判定

- **EXC_GUARD 家族（乙）**：**结构上不可能得到**。SIGKILL 发生在 `SEHExceptionThread` 里，早于 `DispatchManagedException`；不产生 `Exception` 对象、不写 stderr、不触发 `DOTNET_DbgEnableMiniDump`（该钩子挂在「未处理托管异常/可捕获信号」上，EXC_GUARD 硬杀不经过它）。4 份 .ips 里也只有 `abort() called` 级别的 `asi`（属于甲家族）。
- **SIGABRT 家族（甲）**：**可得，但现在抓不到是因为日志被轮转**。launcher 把 stderr 重定向到 `~/Library/Logs/Ryujinx/console.log`，`Unhandled exception. <Type>: <Message>` 会写进去。2026-12-04 那份已被 12-05 的运行覆盖。
  → 下一次甲家族崩溃时**立刻**备份 `console.log`，或设 `DOTNET_DbgEnableMiniDump=1 DOTNET_DbgMiniDumpType=4 DOTNET_DbgMiniDumpName=/tmp/ryu.dmp` 拿 dump。

---

## 6. 复现命令（可直接复制）

~~~bash
# 0) 隔离复现：普通进程对 thread port 做 thread_set_state
cd docs/diag
clang -O0 -g -Wall -o probe_guard probe_guard.c
./probe_guard self        ; echo "exit=$?"      # 预期 137 (SIGKILL)
./probe_guard pthread     ; echo "exit=$?"      # 预期 137
./probe_guard flavor15    ; echo "exit=$?"      # 预期 137

# 1) 看内核侧证据（与 .ips 的 port 字段对应）
log show --last 5m --style compact \
  --predicate 'process == "kernel" AND eventMessage CONTAINS "EXC_GUARD"' | tail -10

# 2) .NET 侧对照
cd docs/diag/dotnet-repro && dotnet build -c Release -v q
./bin/Release/net11.0/repro throw    ; echo "exit=$?"   # 134 + 打印异常文本
./bin/Release/net11.0/repro segv     ; echo "exit=$?"   # 134 + 打印 NullReferenceException

# 3) 真实 app（会产生乙家族 .ips）
open -a /Applications/Ryujinx.app     # 进游戏后数分钟内
ls -lat ~/Library/Logs/DiagnosticReports/*.ips | head -3
~~~

---

## 7. 阻塞项：本机 lldb 不可用（影响原计划的阶段 1）

~~~
$ lldb -b -o run -o quit -- /bin/echo hi     -> Illegal instruction: 4 (lldb 自身 SIGILL)
$ xcode-select -p                            -> /Library/Developer/CommandLineTools
~~~

即 `target create` 之后立刻 trap：本机只装了 CommandLineTools，**没有 Xcode / debugserver**。
所以计划文档里「`DOTNET_DbgEnableMiniDump` + lldb 提取托管栈」这条路在当前环境**走不通**，需要：

- 装完整 Xcode（拿 debugserver），或
- 改用 `sample` / `spindump` / 自写 interposer（`DYLD_INSERT_LIBRARIES` 拦 `thread_set_state`、`mach_msg`）来做取证。

---

## 8. 对现有路线的影响

| 路线 | 是否解决 EXC_GUARD | 说明 |
|---|---|---|
| A. `use_hypervisor=false` | **不一定** | 只消除 hv 相关的故障源。若触发 forward 的是别的原生故障，照样死。当前 Config 已是 `use_hypervisor: false`（2026-12-05 09:44 改动），可用它做 A/B，但不能当作根治 |
| B. .NET 11 源码重建 | **可以根治** | 三条具体改法：① `MachExceptionInfo::RestoreState` 在 macOS >= 26/27 上直接返回（跳过 `thread_set_state`，只做 `SetLastError`）；② 让 forward 链不再自指（`EnableMachExceptions` 幂等；`SendForwardException` 检测 dstPort == 自己的异常口时改为本地处理）；③ 换 `EXCEPTION_STATE_IDENTITY` behavior，让内核在 reply 里带回新状态，根本不需 `thread_set_state` |
| C. 打补丁 + PR | **可以作为上游补丁** | 上面 ①②③ 都可上游（③ 最"正确"）。另外「未处理异常落盘」只对甲家族有效，对乙家族无效——PR 描述里要写清这个区别，别把两件事混成一个 fix |
| D. Rosetta x86_64 | 规避 | 走另一套线程状态语义，属对照基线 |

**不要做**的尝试（已实测无效）：

- 换 `get-task-allow` / `com.apple.security.cs.debugger` / `com.apple.security.hypervisor` 签名；
- 先 `thread_suspend` 再设状态；
- 靠 `DOTNET_EnableMachExceptions=0` / `COMPlus_EnableMachExceptions=0`：launcher 已注入两者，21:34 那次仍然崩在 `SEHExceptionThread`，说明该 knob 在本构建上并未关闭 mach 异常接管（`SEHInitializeMachExceptions` 只在 mode 的 bit 0x40 置位时才真正安装，但环境变量没能把它清掉）。

---

## 9. 尚未确定的部分（诚实标注）

1. **谁把 msgh_id=2 的消息投回 coreclr 自己的异常口**：最可能是 `thread_swap_exception_ports` 在「同一线程重复 EnableMachExceptions」时把 coreclr 自己的 port 当成 previous handler 存起来，于是 forward 变成自投。**未证实**，需要一次插桩运行。
2. **触发 forward 的那个内核异常类型**：4 份 .ips 里其余 80 个线程全部处于正常栈位置（HLE.OsThread / GPU.MainThread / GUI.RenderThread / AudioProcessor…），没有明显的「崩在 JIT 区」的线程；无法从快照反推。
3. **该 guard 是不是 macOS 27 新引入**：本机无法回归验证（没有 26.x/15.x 环境）。反证：如果历史上 `thread_set_state` 一直是被硬杀的，.NET 的 SEH 早就在任何 macOS 上都跑不起来 → 只能是新行为（或新行为 + 特定条件）。建议在另一台旧系统机器上跑一次 `./probe_guard self` 作为对照，成本 1 分钟。

---

## 10. 下一步实验建议（按性价比）

1. **旧系统对照**（1 分钟）：在 macOS 26.x / 15.x 上跑 `probe_guard self`，确认 guard 是新增硬化。
2. **抓到 forward 的发起者**（半天）：写 `DYLD_INSERT_LIBRARIES` interposer，hook `thread_set_state` / `mach_msg` / `thread_swap_exception_ports`，把「谁把 port 换成自己的」和「进入了哪个 exception type」打到文件。这是拿到 §9.1/§9.2 的唯一低成本途径。
3. **路线 B 的最小验证**（1 天）：clone Ryubing 源码，先只改 `RestoreState` 让它直接 return，重建 osx-arm64，跑 30 分钟看是否还出现乙家族。这是对本文判定的**最强验证**（改完不崩，判定自动升到 0.99）。
4. **甲家族单独处理**（另一条任务线）：render 线程未处理托管异常 → 备份 `console.log` 拿异常类型；与 EXC_GUARD 无关。

---

## 11. 证据文件清单

| 文件 | 内容 |
|---|---|
| `docs/diag/probe_guard.c` / `probe_guard` | `thread_set_state` guard 的隔离复现（self / pthread / flavor15） |
| `docs/diag/probe_suspend.c` / `probe_suspend` | suspend-then-set 对照实验 |
| `docs/diag/probe_mach.c` / `probe_mach` | 异常端口消息解析（self / calib / excmsg / taskmsg） |
| `docs/diag/dotnet-repro/` | .NET 11 最小对照程序（throw / nullref / segv） |
| `docs/diag/evidence/ips-summary-2026-12-04.txt` | 13 份 .ips 的签名与崩溃线程摘要 |
| `docs/diag/evidence/ips-exc-guard-214431.json` | 21:34:31 那份的完整关键字段 |
| `docs/diag/evidence/coreclr-static-analysis.txt` | `RestoreState` 反汇编、唯一调用点、消息分类、导入表 |
| `docs/diag/evidence/kernel-guard-log-2026-12-05.txt` | 内核 `EXC_GUARD AST` / `FATAL exception` 日志 |
| `docs/diag/ent*.plist`, `pg_gta`/`pg_hv`/`pg_dbg` | entitlement 对照实验的输入与产物 |
