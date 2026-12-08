# RUNTIME-EXC_GUARD · CoreCLR 前向异常路径在 macOS ≥ 26 上的修复（技术附件）

- 日期：2026-12-05
- 目标仓库/分支：`dotnet/runtime`，tag `v11.0.0` = `deae2e32bf0e018e09d64597b7c59b62b73bb3ce`
- 对应运行时：`/Applications/Ryujinx.app/Contents/Resources/dotnet` 内置 `11.0.0`（`.version` = `297acf930f…`，`libcoreclr.dylib` sha256 `a639c9e7…`）
- 配套产物：`reports/runtime/coreclr-patch-B.diff`（推荐）、`reports/runtime/coreclr-patch-A.diff`（对照/快速止损）
- 状态：**只出补丁与文档**。未编译、未安装、未 push。所有结论标注了证据来源与置信度。

---

## 0. 一页结论

| 项 | 结论 |
|---|---|
| 故障机理 | macOS ≥ 26 拒绝普通进程对「异常已回复」的线程调用 `thread_set_state`，`EXC_GUARD / kGUARD_EXC_THREAD_SET_STATE`，进程被 SIGKILL；CoreCLR 的 forward 路径在 reply 之后调用 `MachExceptionInfo::RestoreState` → 必死 |
| t8 提的 B（“换端口 / reply 之前写状态”）| **字面两读都不成立**：换端口是 no-op（guard 的判据是**线程状态**，不是拿着哪个 right，见 §2.1 的 probe 对照）；“reply 之前”在现有架构中不可达（线程要等 reply 才恢复运行）。真正的判据是**线程是否仍处内核异常挂起态**（t7 实测），B 据此重写。 |
| 本文的 B（实际实现）| **让故障线程自己、在异常尚未回复时重启上下文**：forward 消息 + ack 握手 + 线程执行 `RestoreCompleteContext`（`UDF #0`）→ 异常线程在**线程仍被该异常挂起**时用 `CONTEXT_SetThreadContextOnPort` 写回上下文（thread+neon，**不含 debug state**）→ 内核恢复后重新触发同一故障 → 命中 `feList` → 无 saved handler → `KERN_FAILURE` → 内核默认动作。**可观测语义等价**，但新增了 3 个分支（§3.5），不是逐行等价 |
| A（对照）| forward 分支直接 `PROCAbort(对应信号)`。语义有损（不再把异常转交给上一层 mach handler），但改动最小、可立刻止血 |
| C（`EXCEPTION_STATE_IDENTITY`）| 架构上最正确（reply 自带新状态，内核替我们写回），但要重写端口注册、消息解析、hijack 与 forward 全链路，200–300 行且有协议风险；**本轮不选**，理由见 §6 |
| 验证成本 | 补丁是源码级、可 `git apply --check`；真正编译需完整 Xcode（本机缺，见 t8/t10）。装好后 **首次构建 1.8–3.2 h**，之后单文件增量 1–3 min |
| 判定工具 | t10 的 **5 行 C# repro**（P/Invoke `strlen(NULL)`）可秒级判定：原版 137/EXC_GUARD；A 或 B 都应变成 139/SIGSEGV + 正常 .ips（两者 .ips 的崩溃线程不同，可区分，见 §9） |

---

## 1. 证据基线（源码 + 二进制 + 现场）

### 1.1 源码锚点（v11.0.0）

| 位置 | 内容 |
|---|---|
| `src/coreclr/pal/src/exception/machexception.cpp:1314` | `void MachExceptionInfo::RestoreState(mach_port_t thread)` 定义，**唯一**一次 `thread_set_state` 三连 |
| 同上 `:1335 / :1338 / :1341` | `thread_set_state(thread, ARM_THREAD_STATE64 / ARM_NEON_STATE64 / ARM_DEBUG_STATE64, …)`，count `68 / 132 / 130` |
| `src/coreclr/pal/src/exception/machmessage.h:97` | `void RestoreState(mach_port_t thread);` 声明 |
| `machexception.cpp:1212` | `RestoreState` 的**唯一调用点**，位于 `IsForwardExceptionRequest()` 分支（分支起点 `:1200`） |
| `machexception.cpp:939` | `HijackFaultingThread` 把故障线程 PC 改到 `PAL_DispatchException`（这一步的 `thread_set_state` 发生在 **reply 之前**，因此合法） |
| `machexception.cpp:423-445` | `PAL_DispatchException`：dispatch 之后 `SendForwardException`（`:435`），随后 `while (TRUE) sched_yield();`（`:437-443`） |
| `machexception.cpp:1222` | hijack 之后立即 `ReplyToNotification(KERN_SUCCESS)` —— **reply 一发出，异常窗口即关闭** |
| `src/coreclr/pal/src/arch/arm64/context2.S:287` | `RestoreCompleteContext` 在 Apple arm64 上是 `UDF #0`（故意触发未定义指令），由异常线程在 `machexception.cpp:1181` 特判后 `CONTEXT_SetThreadContextOnPort` 完成真正的上下文写回 |

> flavor/count 已用本机 SDK 头 + clang `sizeof` 实测核对：`arm_thread_state64_t`=272/68、`arm_neon_state64_t`=528/132、`arm_debug_state64_t`=520/130；与 `libcoreclr.dylib` 在 `0x371fd0/0x371fe8/0x372000` 的立即数一致。

### 1.2 现场证据（前序任务）

| 证据 | 来源 |
|---|---|
| 四份 Ryujinx 崩溃 .ips 同签名：`EXC_GUARD / GUARD_TYPE_MACH_PORT / THREAD_SET_STATE`，栈 `thread_set_state ← RestoreState+64 ← SEHExceptionThread+520` | t1（`docs/diag/DIAG-exc-guard-2026-12-05.md`） |
| 隔离复现：`thread_set_state` 对**运行中**或**用户态 `thread_suspend`** 的线程 → 137 | t1 §3 |
| **关键限定**：对**被内核异常投递挂起**的线程，`thread_set_state` 返回 `KERN_SUCCESS`（`probe_excsuspend` 输出 `RESULT=(os/kern) successful (0) SURVIVED`）；真实 SEH 通知路径的 `thread_set_state` 实测 `kr=0`，进程存活 | t7（interposer 取证） |
| forward 是 coreclr **自我投递**（`FORWARD-SEND id=2 remote=2563` = coreclr 自己的异常口），`swap` 记录里 `prev[0]=0`，**进程内没有上一层 handler** | t7 |
| **5 行 C# 复现**：P/Invoke `strlen(NULL)` → 原版 runtime exit 137 + 内核 `EXC_GUARD … target=0x6` + 与 Ryujinx 逐帧一致的 .ips | t10（`reports/runtime/byte-patch-validation.md` §2） |
| 字节补丁 `ret` 实验：补丁后不再被 EXC_GUARD 杀，但故障线程永久停在 `PAL_DispatchException + 136 → cthread_yield`（963/963 采样） | t10 §5 |
| 结论：`RestoreState` 是承重的（把 PC 送回故障指令的唯一手段），不能简单删掉 | t8 §2.2 / t10 §5.3 |

---

## 2. 为什么“字面 B”不成立（必须先排除的两条路）

### 2.1 “换端口”是 no-op

- **先纠正本报告早前的一个错误前提**：Mach 的 port 名是**按 right 分配**的，同一 port 的不同 send right 在任务里可以有不同名字（t7 实测日志里分别是 176135 / 167427，而 `mach_thread_self()` 返回 259）。所以“port 名相同”不能作为论据，原 §2.1 的写法已废弃。
- 真正的判据是**线程当前所处的状态**，与拿着哪个 right 无关。t7 的对照实验（同进程、同一次 `thread_set_state` 调用）：
  - 对**运行中**的线程、或**用户态 `thread_suspend`** 过的线程 → `EXC_GUARD` → SIGKILL（`probe_suspend`，exit 137）；
  - 对**被内核异常投递挂起**的线程 → `KERN_SUCCESS`（`probe_excsuspend`，输出 `RESULT=(os/kern) successful (0) SURVIVED`）。
- 现场同一条规律：hijack 的 `thread_set_state` 发生在“内核异常挂起态”（reply 前）→ `kr=0`；`RestoreState` 发生在 reply 之后（线程已恢复运行、再被用户态 suspend）→ 被杀。

**判定**：换端口 / 换 right / 换 `mach_thread_self()` 的位置都不改变判据，该路线无论怎么实现都等价于原代码（0.9）。B 必须改变的是**写状态时线程所处的状态**，而不是端口。

### 2.2 “reply 之前写状态”在现有架构中不可达

- 线程在异常交付期间被内核挂起；**只有 `ReplyToNotification` 之后内核才让它继续跑**（`:1222` 的 reply 是为了让被 hijack 的线程执行 `PAL_DispatchException`）。
- 而“要写什么状态”只有在 `PAL_DispatchException` 决定“未处理、需要 re-raise”之后才知道 —— 它必须**先跑起来**才能发出 forward 消息。
- 因此“先拿到 forward 信息、再在 reply 之前写状态”在同一线程模型里是死循环依赖：不 reply 线程不跑，线程不跑就没有 forward。

**判定**：直接改 reply 顺序会让进程在第一次未处理异常时永久挂起（0.9）。

> 补充（t7 实测）：guard 的真实判据不是“reply 前后”，而是**线程是否仍处在这台内核的异常投递挂起状态**。被异常挂起的线程 `thread_set_state` 返回 `KERN_SUCCESS`（hijack 路径就是这么活的）；一旦 reply 过后线程恢复运行、再被用户态 `thread_suspend` 挂起，写状态就变成 EXC_GUARD。这决定了 B 的正确形状：**新开一次异常**，让线程重新落回“被内核异常挂起”的状态，再在那一格里写状态。

### 2.3 剩下的可行形态

既然 guard 的判据是“这次异常是否还在处理中”，那唯一能安全写状态的位置就是 **异常线程自己的通知分支、reply 之前**。于是 B 的正确形态是：

> 让故障线程**自己重新进入一次异常**（执行 `RestoreCompleteContext` 的 `UDF`），异常线程在**这一次**通知的 reply 之前把 CONTEXT 写回去。

这正是 CoreCLR 已有的 `RestoreCompleteContext` 机制（`:1181`），只是今天它只服务于 “continue execution”，我们从 forward 路径复用它。

---

## 3. B 变体（`coreclr-patch-B.diff`，7 个 hunk）

### 3.1 改动清单

| # | 文件:位置 | 改动 | 作用 |
|---|---|---|---|
| 1 | `machexception.cpp:121`（`ForwardedExceptionList` 之后） | 新增 `CorUnix::CPalThread::SetForwardExceptionAck()` / `WaitForForwardExceptionAck()` | 两个线程之间的握手（`__atomic`） |
| 2 | `machexception.cpp:434`（`PAL_DispatchException` 尾部） | 自旋改为“等 ack → `RestoreCompleteContext(pContext, pExRecord)`” | 故障线程自己重启上下文（UDF），不再让异常线程 `thread_set_state` |
| 3 | `machexception.cpp:1142`（`feList` 命中分支） | 先判断“本次通知的 PC 是否 == `RestoreCompleteContext`”，是则 `CONTEXT_SetThreadContextOnPort` + `KERN_SUCCESS` + 保留 feList 条目 | 在**线程仍处内核异常挂起态**时写回状态（t7 实测：这种线程 `thread_set_state` = `KERN_SUCCESS`） |
| 4 | `machexception.cpp:1207` | 删除 `pExceptionInfo->RestoreState(thread);` | 去掉 reply 之后的那次非法 `thread_set_state` |
| 5 | `machexception.cpp:1224` | `feList.Add(pfe)` 之后 `pfe->PalThread->SetForwardExceptionAck();` | 登记完成再放行重启 |
| 6 | `thread.hpp:235` | 新增 `int m_forwardExceptionAck = 0;`（`#if HAVE_MACH_EXCEPTIONS`） | 握手标志（NSDMI，不动 ctor 初始化列表，避免 `-Wreorder`） |
| 7 | `thread.hpp:624` | 声明两个握手方法 | — |

### 3.2 新的时序（与原时序对照）

```
原（macOS ≤ 15 有效 / ≥ 26 必死）
  内核通知 → SEH: hijack(thread_set_state, reply 前) → reply KERN_SUCCESS
        → 故障线程: dispatch → SendForwardException → 自旋
        → SEH: suspend → RestoreState(thread_set_state，reply 之后 ✗) → resume
        → 故障线程重新 fault → 命中 feList → 转发 / KERN_FAILURE

新（B）
  内核通知 → SEH: hijack(thread_set_state, reply 前) → reply KERN_SUCCESS
        → 故障线程: dispatch → SendForwardException → 等 ack
        → SEH: suspend → feList.Add → SetForwardExceptionAck → resume
        → 故障线程: 看到 ack → RestoreCompleteContext(UDF) ⇒ 再次陷入异常
        → SEH: 命中 feList，且 PC==RestoreCompleteContext
                 → CONTEXT_SetThreadContextOnPort(thread, 原 CONTEXT)   ← reply 之前 ✓
                 → reply KERN_SUCCESS（保留 feList 条目）
        → 故障线程按原上下文继续 → 同一指令重新 fault
        → SEH: 再次命中 feList（type 与原异常一致）→ 查 saved handler（实测进程内为 0 个）
                 → ReplyToNotification(KERN_FAILURE) → 内核默认动作（原始信号）
```

### 3.3 与今天实现的对照（**可观测语义等价**，不是逐行等价）

本补丁新增了 3 个行为分支（见 §3.5），代码路径已改变。这里只论证**外部可观测的终态**与今天一致。

| 观察点 | 原实现 | B 实现 | 是否等价 |
|---|---|---|---|
| 最终谁收到异常 | `feList` 里记录的 saved handler；**实测进程内一个都没有（t7：`prev[0]=0`）**，实际总是 `KERN_FAILURE` → 内核默认动作 | 同一个 `feList` 条目、同一处代码 | ✅ 同一段代码路径（“转发给上一层 handler”在进程内本就不存在，不要按它设计） |
| 故障线程被恢复的寄存器 | `RestoreState` 三连：thread(6,68) / neon(17,132) / debug(15,130) | `CONTEXT_SetThreadContextOnPort` 只写 **thread(6,68) + neon(17,132)**，**不写 debug(15,130)**（该函数体内 flavor 15 出现 0 次，t14 反汇编确认） | ⚠️ **部分等价**：通用寄存器与 SP/PC 按 CONTEXT 全量写回（含 x16/x17），debug state 不写回 |
| 何时写状态 | reply **之后**（macOS ≥ 26 拒绝） | reply **之前** | ✅ 正是要修的点 |
| 线程是否被 suspend | 是（`SuspendMachThread`） | 是（保留） | ✅ 不变 |
| 额外开销 | — | 每次 forward 多一次 UDF 异常往返（+1 次通知） | ⚠️ 仅未处理异常路径，可接受 |
| `feList` 生命周期 | 命中即删除 | UDF 那次**不删除**，真正 re-raise 那次才删除 | ✅ 需要，已实现（泄漏/活性分析见 §9.2） |

**关于 debug state（F1 的澄清）**：`CONTEXT_SetThreadContextOnPort` 不恢复硬件调试寄存器（BVR/BCR/WVR/WCR）。captain 裁决**不新增 flavor 15 写入**（避免扩大改动面），理由如下：

1. forward 路径上没有任何代码修改过 debug state —— 从原始故障到这次重启，线程只跑了 CoreCLR 的 dispatch 代码，硬件断点/观察点寄存器保持原值；
2. 终态是“重新 fault → `KERN_FAILURE` → 内核默认动作”，托管执行本身不依赖硬件调试寄存器（它们只在 lldb / 硬件断点场景被设置）；
3. 若将来需要完全对齐，可在 `CONTEXT_SetThreadContextOnPort` 之后补一次 `thread_set_state(thread, ARM_DEBUG_STATE64, …)`——此时线程仍处挂起态，合法；本次按裁决不做。

### 3.4 已知风险（诚实标注）

1. **重入一次异常**：`UDF` 会走完整的 mach 通知链路，若上一层 handler 在 UDF 上做了奇怪的事（极少见），行为会与原实现不同（0.15 概率踩到）。
2. **`feList` 命中分支多一次 `MachExceptionInfo` 构造**（3 次 `thread_get_state`）：只在“该线程确实有 forwarded 条目”时发生，属冷路径（可接受）。
3. **`MachExceptionInfo::RestoreState` 变成死代码**（保留未删，便于对照与回退）；上游若采纳，应一并删除。
4. 该补丁**未编译**（本机无 Xcode，见 §7），语法层已用 `clang-format` 解析 + 花括号配平 + `patch --dry-run` / `git apply --check` 校验。
5. **没有改动通知路径上那两处合法的 `thread_set_state`**（`HijackFaultingThread` 与 continue-execution 的 `CONTEXT_SetThreadContextOnPort`）——t7 实测它们在内核异常挂起态下返回 `kr=0`，是合法且必需的；本次只删掉 forward 分支（reply 之后）的那一次。

### 3.5 新增的分支清单

| # | 新分支 | 触发条件 | 失效模式 |
|---|---|---|---|
| N1 | **ack 握手**（`SetForwardExceptionAck` / `WaitForForwardExceptionAck`） | 每次 forward | 若异常线程永不 ack（例如它自己已崩）→ 故障线程自旋；与原实现“等被 hijack”同性质，未新增不可恢复点 |
| N2 | **UDF 重启往返**（`RestoreCompleteContext` → 一次新通知） | 每次 forward | 多一次异常往返；若 CONTEXT 的 PC 仍指向 UDF → 可能无限往返（见 §9.2） |
| N3 | **`feList` 命中分支里的 `RestoreCompleteContext` 特判** | 通知的 PC == `RestoreCompleteContext` | 若写回失败被 `CHECK_MACH` 吞掉 → 线程再次 UDF → 无限往返（卡住而非泄漏）。上游建议：失败即 `PROCAbort`，并加往返计数上限（本次未加，见 §11） |

---

## 4. A 变体（`coreclr-patch-A.diff`，3 个 hunk，对照/止损）

```
else if (sMessage.IsForwardExceptionRequest())
{
    MachExceptionInfo *pExceptionInfo = sMessage.GetExceptionInfo();
    PROCAbort(GetSignalForMachException(pExceptionInfo->ExceptionType));
}
```

- 新增 `GetSignalForMachException()`（`EXC_BAD_ACCESS→SIGSEGV`、`EXC_BAD_INSTRUCTION→SIGILL`、`EXC_ARITHMETIC→SIGFPE`、`EXC_BREAKPOINT/SOFTWARE→SIGTRAP`、其余 `SIGABRT`）。
- 语义**有损**：不再把异常转交给上一层 mach handler（自定义崩溃上报器会收不到原始异常），但进程以正确信号终止、能产出可读 .ips。
- 适用场景：**先止血**（补丁最小、几乎无行为分支），或作为 B 不被上游接受时的兜底。

---

## 5. 两个变体的取舍

| 维度 | B | A |
|---|---|---|
| 语义 | **可观测语义等价**（终态一致；新增 N1/N2/N3 分支，见 §3.5，非逐行等价） | 有损（不再 re-raise，直接终止） |
| 改动量 | 7 hunk / 2 文件 | 3 hunk / 1 文件 |
| 依赖内核行为 | 依赖「线程仍被该异常挂起时才允许 `thread_set_state`」这一实测事实（§2.1） | 不依赖 |
| 上游接受度（估） | 中高（0.55）：思路正确但动到了异常状态机 | 中（0.45）：容易被认为是“放弃处理” |
| 作为 PR 的首选 | ✅ | 作为 fallback / 单独 commit |

---

## 6. C 变体（`EXCEPTION_STATE_IDENTITY`）的改动范围与不选理由

### 6.1 需要动的地方

| 层 | 现状 | 改成 STATE_IDENTITY 后 |
|---|---|---|
| 端口注册 `machexception.cpp:270` | `thread_swap_exception_ports(..., EXCEPTION_DEFAULT \| MACH_EXCEPTION_CODES, ...)` | `EXCEPTION_STATE_IDENTITY \| MACH_EXCEPTION_CODES` |
| 通知消息 | `msgh_id = 2405`（`mach_exception_raise`） | `msgh_id = 2407`（`mach_exception_raise_state_identity`），消息体含 state |
| 消息解析 `machmessage.*` | 只处理 2405 语义 | 需要解析 state/flavor，并保证 size 精确（内核对此很挑剔） |
| hijack | `thread_set_state` 改 PC | 改为 **在 reply 里带 new_state**，由内核写回 |
| forward | 消息 + 重放 | 需要把“新状态”沿 forward 链传递并在最终 reply 中提交 |
| 其他 `thread_set_state` | `CONTEXT_SetThreadContextOnPort`（`MachSetThreadContext` / `msgh_id==1`）、`PAL_SetThreadContext` | **C 也不会修好它们**：这些路径仍会在 reply 之外写状态 |

### 6.2 不选的理由

1. **范围是 B 的 4–6 倍**（200–300 行），且要改的是全平台共用的异常协议（Windows/Linux 不受影响，但 macOS 语义被整体替换）；
2. **风险不可控**：STATE_IDENTITY 的 reply 语义、state 截断、与调试器（LLDB 也注册 STATE_IDENTITY）的交互都需要回归，而本机 `lldb` 不可用（t1 §7）；
3. **它并不能覆盖全部 `thread_set_state`**（`msgh_id==1` 的 set-thread 路径照样会撞 guard），只是把主路径修好；
4. 作为**第一版修复**，B 已经能消除观测到的崩溃且保持**可观测语义等价**（§3.3）；C 更适合作为后续“架构清理”的独立提案。

---

## 7. 构建命令（**未执行**，装好 Xcode 后直接用）

### 7.1 Pre-build checklist（离线逐符号核对，2026-12-05 已做，对应 t14 的 F4）

**第 0 步（装好 Xcode 后第一件事）**：`git apply --check` → `./build.sh clr+libs -c Release -arch arm64` 首建。
下表有四项属于**纸上核对**（成员名、头文件行号、`LPCONTEXT` 形参名、`ARM_DEBUG_STATE64_COUNT` 用法）：符号表只能证明“名字没写错”，不能证明“编得过”，真正裁决靠首建。

| 符号 / 成员 | 出处（v11.0.0 源码） | 核对结果 |
|---|---|---|
| `MachExceptionInfo::ThreadState` / `FloatState` / `DebugState` | `pal/src/exception/machmessage.h`（`HOST_ARM64` 分支的 struct 定义） | ✅ 成员名正确（⚠️ 纸上核对）。dylib 查不到是**正常**的：struct 成员不进符号表。**补强证据（t17）**：字段偏移 `+0x18 / +0x130 / +0x340` 与三态长度 `0x110 / 0x210 / 0x208` 完全吻合 → 成员顺序无误；名字仍以头文件为准 |
| `MachExceptionInfo(mach_port_t, MachMessage&)` 构造 | `machmessage.h`（同一 struct 内声明） | ✅ |
| `MachMessage::GetRemotePort()` | `machmessage.h:139` 声明，实现在 `.cpp` | ✅ 声明存在（⚠️ 行号属纸上核对，tag 漂移会变）；dylib 里 0 个导出符号是因为被内联（现有代码 `:1196`/`:1222` 已在用）。**若上游改名**，替代写法：在 `MachMessage` 内新增访问器返回 `m_pMessage->header.msgh_remote_port`（直接访问 header 需要类内权限） |
| `MachMessage::GetThread()` / `GetPalThread()` / `GetExceptionInfo()` | `machmessage.h:153` / `:146` / `:149` | ✅ |
| `arm_thread_state64_get_pc_fptr()` | Apple SDK 宏（`mach/arm/thread_status.h`） | ✅ 现有代码 `:1110`、`:1181` 已在用 |
| `CONTEXT_SetThreadContextOnPort()` | `pal/src/include/pal/context.h:1664` 声明、`pal/src/thread/context.cpp:1930` 定义 | ✅ 签名 `(mach_port_t, LPCONTEXT)`（⚠️ 形参名纸上核对）；**只写 flavor 17 + 6**（见 §3.3 的 F1 说明） |
| `ReplyToNotification()` | `machmessage.h:186` | ✅ |
| `CPalThread::GetSavedMachHandlers()` | `pal/src/include/pal/thread.hpp:623` | ✅ |
| `ARM_DEBUG_STATE64_COUNT` | Apple SDK | ✅ 现有 `:1341` 已用（⚠️ 用法纸上核对）；本次**不新增** flavor 15 写入 |
| 新增的 `m_forwardExceptionAck` / `SetForwardExceptionAck()` / `WaitForForwardExceptionAck()` | `thread.hpp`（本次新增） | ✅ 声明与定义成对，均在 `#if HAVE_MACH_EXCEPTIONS` 内；字段用 NSDMI 初始化，不动 ctor 初始化列表 |

> 结论：**没有未核到的符号**；四项标 ⚠️ 的属纸上核对，**首建是最终裁决**。另外编译期还需确认“新增成员没有被 `#if HAVE_MACH_EXCEPTIONS` 之外的编译单元引用”（当前只在 `machexception.cpp` 里用）。

### 7.2 构建命令

```bash
# 0) 前置：完整 Xcode（当前只有 CommandLineTools）、cmake>=3.26、ninja、python3、icu4c、pkg-config
xcode-select -p        # 必须是 /Applications/Xcode.app/Contents/Developer

# 1) 取同 tag 源码（必须 v11.0.0，与本机 runtime 对齐）
git clone --depth 1 --branch v11.0.0 https://github.com/dotnet/runtime.git ~/src/runtime-v11
cd ~/src/runtime-v11

# 2) 打补丁（先 B；A 用于对照）
git apply --check /Users/crymang/Works/temp/reports/runtime/coreclr-patch-B.diff
git apply         /Users/crymang/Works/temp/reports/runtime/coreclr-patch-B.diff

# 3) 构建（首次 1.8–3.2 h；只改一个 .cpp 的增量 1–3 min）
./build.sh clr+libs -c Release -arch arm64

# 4) 产物
#   artifacts/bin/coreclr/osx.arm64.Release/libcoreclr.dylib        <- 本次要换的
#   artifacts/bin/runtime/net11.0-osx-Release-arm64/               <- 若要整目录替换
```

> 版本对齐提醒：本地构建若产出 `11.0.0-dev` 之类后缀，`Ryujinx.runtimeconfig.json` 的 `"version": "11.0.0"` + `rollForward: latestPatch` 会拒绝加载（`0x8007000C`）。用 `-p:VersionSuffix=` / `-p:OfficialBuildId=…` 固定成 `11.0.0`，或临时改 runtimeconfig。

---

## 8. 替换与重签（复用现有脚本，**未执行**）

```bash
# 8.1 先验工具链（t3 的打包脚本自带自检，不写任何东西）
/Users/crymang/Works/temp/scripts/build-native-app.sh --check

# 8.2 方案 I（最小）：只换 dylib
cp artifacts/bin/coreclr/osx.arm64.Release/libcoreclr.dylib \
   /tmp/build/libcoreclr.dylib
#   -> 用 t10 的脚本完成“备份 + 替换 + 重签 + 校验”
#      目前 patch-coreclr.sh 只做字节补丁；替换产物请走 build-native-app.sh 的 runtime 注入，
#      或手工：cp 到 bundle 内 -> codesign --force --sign - 该 dylib -> 整包重签（见下）
codesign --force --sign - --timestamp=none "$APP/Contents/Resources/dotnet/shared/Microsoft.NETCore.App/11.0.0/libcoreclr.dylib"
codesign --force --deep --sign - --timestamp=none --entitlements /tmp/ent.plist "$APP"
codesign --verify --deep --strict "$APP"

# 8.3 方案 II（推荐）：整目录替换 shared framework（ABI 自洽）
#   build-native-app.sh 的 --dotnet-root 指向含 patched runtime 的目录，重新组装 + 签名

# 8.4 entitlements 必须显式带（否则丢 com.apple.security.hypervisor -> AppleHv Denied）
codesign -d --entitlements :- "$APP" > /tmp/ent.plist
```

---

## 9. 秒级判定（t10 的 5 行 repro）

```csharp
using System.Runtime.InteropServices;

static class Program
{
    [DllImport("libSystem.B.dylib", EntryPoint = "strlen", ExactSpelling = true)]
    private static extern nuint NativeStrLen(nint p);

    private static int Main()
    {
        Console.WriteLine($"pid={Environment.ProcessId}");
        Console.Out.Flush();
        NativeStrLen(0);          // fault inside native code -> forward path
        return 0;
    }
}
```

```bash
DOTNET_ROOT=<patched-runtime> DOTNET_MULTILEVEL_LOOKUP=0 <patched-runtime>/dotnet repro2.dll; echo $?
```

| 版本 | 期望 | 判据 |
|---|---|---|
| 原版（Microsoft 11.0.0） | **137**（SIGKILL） | 内核 `EXC_GUARD … THREAD_SET_STATE`；.ips 栈 `thread_set_state ← RestoreState ← SEHExceptionThread` |
| **B** | **139**（SIGSEGV） | 无 EXC_GUARD；.ips 的 **触发线程 = 故障线程本身**（栈里能看到 `_platform_strlen`），即异常被正确 re-raise 到默认 handler |
| **A** | **139**（SIGSEGV） | 无 EXC_GUARD；.ips 的触发线程是 **SEH 线程**（`PROCAbort` / `abort`），故障线程不崩 |
| 失败（补丁没生效或语义坏） | 仍 137 / 或挂死不退 | 进程 R 态自旋且无 .ips（就是 t10 里 `ret` 补丁的现象） |

> 这条判定 30 秒内出结果，不需要启动 Ryujinx。B 与 A 的 .ips 差异正好可以证明“异常是否真的被转发回原始故障点”。

### 9.1 t7 给的验收判据（复核用，必须全过）

| # | 判据 | 含义 |
|---|---|---|
| 1 | `docs/diag/dotnet-repro` 的 `segv` 仍然 **exit 134 + 打印 NullReferenceException** | 托管故障路径没被误伤，状态写回仍正确 |
| 2 | `trap` / `brk` / `guestjump` 三个模式**不变成挂死**（当前会打出 ~2.7 万次 `thread_set_state` 的循环） | 说明没有把“循环”变成“永久自旋” |
| 3 | 游戏内（`use_hypervisor=false`）：**23.1–23.5 s 必现**的 forward 点，改后应安然越过且无 EXC_GUARD | 真实场景的确定性时间点（两次独立运行复现） |
| 4 | 任何情况下**不得出现“永不返回”** | t8/t10 已证明：直接把 `thread_set_state` no-op 会让 `segv` 从「134 + NRE」变成挂死。**“卡住”的现场症状**：单核 CPU 打满 + 进程不退出 + `~/Library/Logs/DiagnosticReports` 里**没有**新 .ips（真崩溃一定会留 .ips）——用这三条区分 livelock 与崩溃 |

### 9.2 两条来自 t14 的验收注意（必须写进结论）

1. **`feList` 条目不会泄漏，但可能 livelock**：条目只在 forward 分支 `Add`，一个线程一次 forward ⟹ 在途 ≤ 1 条；UDF 那次保留、真正 re-fault 那次消费，全链条目数恒 ≤ 1/线程。真正的风险是**写回没生效**（`CONTEXT_SetThreadContextOnPort` 失败被 `CHECK_MACH` 吞掉，或 CONTEXT 的 PC 仍指向 UDF）→ 线程再执行 UDF → 再进特判 → 无限往返；此时是**卡住，不是泄漏**。上游建议：写回失败即 `PROCAbort`，并加一次往返计数上限（本次按 captain 裁决未加，见 §11）。另外，只有“saved handler 非空”的进程才会累积条目（每次 re-forward 新增、旧的没被消费）；本机 `prev[0]=0` 不触发，PR 描述里要写明这个前提。
2. **“没有 `IMS_ABORT_ON_RESTORE` 日志”不能单独当成功证据**：补丁删掉调用点后，interposer 永远不会命中。必须与“越过 23.1–23.5 s 的 forward 点”和“无 EXC_GUARD”一起看。

> t7 的 interposer 可直接复用判定：`IMS_TRACE_MSG=1 IMS_ABORT_ON_RESTORE=1` 命中 `RestoreState` 时会把 `x20` 解出的 exception type/code 打出来再退出 —— 用它确认“补丁后这条路径是否还被走到”。
>
> 另：`PAL_MachExceptionMode` 是**诊断开关**（t8/t10 已实测），不要在补丁或发布说明里把它当修复。

---

## 10. 回滚

| 场景 | 命令 |
|---|---|
| 只回滚字节补丁 | `scripts/lib/patch-coreclr.sh --revert --backup-dir <dir>` |
| 回滚整包 | `scripts/lib/patch-coreclr.sh --revert --full --backup-dir <dir>` |
| 回滚重建产物 | 用备份的 `libcoreclr.dylib.orig` 覆盖 + 重签（见 §8.2），或从官方 tar.gz 重新组装：`scripts/build-native-app.sh --install ...` |
| 源码层 | `git -C ~/src/runtime-v11 checkout -- src/coreclr/pal` |

回滚后校验：`codesign --verify --deep --strict`、`codesign -d --entitlements :- | grep hypervisor`、以及 repro 回到 137（原版行为）。

---

## 11. 上游策略（给 PR 用的要点）

1. **先 issue 后 PR**：目前 `dotnet/runtime` 没有相关 issue（`EXC_GUARD` 仅 2 条无关项），需要把“5 行复现 + 内核日志 + .ips + 补丁前后对照”作为证据贴出来。
2. **PR 只带 B**：口径严格按 §3.3 的「可观测语义等价」，并附 §3.5 的新增分支清单（N1 ack 握手 / N2 UDF 往返 / N3 feList 特判），不要升级成更强的等价声明；A 作为 commit 2 或 follow-up（“fail fast instead of hanging”）。
3. 描述里必须写清 **guard 的判据**（“异常仍在处理中才允许写状态”）和**为什么不能简单删掉 RestoreState**（会挂死，t10 §5 有采样证据）。
4. 不要提 Ryujinx：这是运行时的通用缺陷，复现与模拟器无关。
5. 需要维护者确认的事：`RestoreCompleteContext` 的 UDF 是否愿意被 forward 路径复用（也可以退一步：只接受 A）。
6. **建议的上游加固（本次未加，3 行）**：在重启特判里把 `CHECK_MACH` 换成失败即 `PROCAbort`，并给每线程加一个往返计数（例如上限 3），把 §9.2 的 livelock 变成可诊断的崩溃：
   ```cpp
   if (machret != KERN_SUCCESS) { PROCAbort(SIGSEGV); }
   ```

---

## 12. 未验证项

| 项 | 说明 |
|---|---|
| 编译 | 本机无完整 Xcode；补丁只做了 `git apply --check` + `clang-format` 解析 + 花括号配平 |
| 运行时行为 | B 的“UDF 重启”链路需真机跑 repro2 + Ryujinx 30 min 才能定论 |
| 上游口味 | B 与 C 的接受度都是估计值（0.55 / 0.7），未与维护者沟通 |
| `feList` 条目的清理 | UDF 那次保留条目，若后续 re-raise 因故未发生（例如故障地址被别线程映射了），条目会滞留到端口失效检查时才回收 —— 与原实现同性质的风险，未额外处理 |

## 13. 提交前检查清单

| 项 | 内容 | 状态 |
|---|---|---|
| 目标仓库/模板 | `dotnet/runtime`（Bug report 模板）；基线 tag `v11.0.0` `deae2e32` | 待确认 |
| 最新代码复查 | 搜 `EXC_GUARD` / `thread_set_state` / `RestoreState`，确认 v11.0.0 之后是否已有人报告或修复 | [[TBD: 提交时复查]] |
| 附件 | `probe_guard.c`（40 行）、kernel EXC_GUARD 日志、4 份 .ips 摘要、B/A diff、5 行 C# repro | 已有，需转 gist/附件 |
| 旧系统对照 | 在 macOS 26.x / 15.x 上跑一次 `probe_guard self`（确认 guard 是否 27 新增）；本机无旧系统 | [[TBD: 未做，需第二台机器]] |
| 措辞 | 统一用「可观测语义等价」（§3.3），不得写「语义不变/零变化」；A 作为 follow-up | 已完成 |

> 提交顺序：先 issue（5 行 repro + 证据）→ 维护者确认方向 → 再开 PR（只带 B，附 A 作为对照）。

