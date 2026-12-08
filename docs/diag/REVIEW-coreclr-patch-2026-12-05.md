# REVIEW — coreclr A/B 补丁的机制层交叉复核

- 日期：2026-12-05
- 复核对象：`reports/runtime/coreclr-patch-B.diff`（7 hunk / 2 文件）、`reports/runtime/coreclr-patch-A.diff`（3 hunk）、`docs/pr/RUNTIME-EXC_GUARD-2026-12-05.md`
- 复核方式：**不编译**（本机无完整 Xcode），全部结论来自 ① t7 的真机实测（probe_excsuspend / interposer 现场日志）② 对 v11.0.0 `libcoreclr.dylib` 的反汇编核对 ③ diff 文本走查
- 复核人：diagnostician（t7 原取证者，非补丁作者）

## 判定

**needs_revision**（不是 reject）

机制主干是对的：前提用对了、三连覆盖没有漏网、A 没有被当修复。但存在 2 处事实性错误 + 1 处语义主张不成立 + 2 处编译期风险，其中 F1/F3 若原样进入上游 PR，会被维护者直接打回。

| # | 结论 | 严重度 |
|---|---|---|
| F1 | §3.3「完整 CONTEXT 保真」**事实错误**：CONTEXT_SetThreadContextOnPort 不写 flavor 15 | **medium** |
| F2 | §2.1「换端口是 no-op」的论证**事实错误**（port 名不共享），结论仍成立 | low |
| F3 | 「语义零变化」**不成立**：B 新增了握手 + UDF 重入 + feList 特判三个行为分支 | **medium** |
| F4 | 补丁引用的 `GetRemotePort` 在 v11.0.0 里查不到符号；`ThreadState` 成员名未核对 | **medium** |
| F5 | feList 滞留：是 **livelock 风险**而非泄漏（回答 reviewer 的提问） | low |

---

## 1. 前提核验：PASS

补丁把「只有仍被内核异常投递挂起的线程才允许 thread_set_state」用在 UDF 重入后的那一次通知上，**用对了**。

证据链（t7，本机实测）：

~~~
$ ./probe_excsuspend
[handler] recv=(os/kern) successful id=2401 exception=1 codeCnt=2 thread_port=259
[handler] thread_get_state(port=259)=(os/kern) successful pc=0x104440578
[handler] thread_set_state(port=259) <== 关键测试
[handler] RESULT=(os/kern) successful (0)  <-- SURVIVED
~~~

对照 t1 的三个反例（self / pthread 子线程 / 用户 suspend 的子线程）全部 137。

补丁在 feList 命中分支里写状态时，线程正处于「UDF 这次异常」的投递挂起态 —— 与 probe_excsuspend 的场景**同构**（都是收到内核通知、reply 之前）。✅

补丁没有动通知路径上原本两处合法的 thread_set_state（hijack 与 continue-execution），这点也对：t7 实测它们返回 kr=0，删掉反而是错的。

### 1.1 但「完整保真」这句话是错的 —— F1

文档 §3.3 写「CONTEXT_SetThreadContextOnPort（完整 CONTEXT）✅ 完整保真」，并用它替代原 `RestoreState` 的三连。**实测不成立**：

~~~
$ objdump --disassemble-symbols=_CONTEXT_SetThreadContextOnPort libcoreclr.dylib
  370e00: mov w1, #0x11   ; flavor 17 = ARM_NEON_STATE64
  370e04: mov w3, #0x84   ; count 132
  370e08: bl  thread_set_state
  370ea0: mov w1, #0x6    ; flavor 6 = ARM_THREAD_STATE64
  370ea4: mov w3, #0x44   ; count 68
  370ea8: bl  thread_set_state
  （函数内 flavor 15 出现次数：0）
~~~

而原 `MachExceptionInfo::RestoreState` 是**三连**：6(68) / 17(132) / 15(130)。
⇒ 换成 CONTEXT_SetThreadContextOnPort 后，**ARM_DEBUG_STATE64（130）不再被恢复**。

影响评估：debug state 保存的是断点/观察点寄存器，正常游戏路径不会用到；coreclr 自己的 hijack 路径本来也只写 6/17。所以**实际风险低**，但：

- 文档不能写「完整保真」，必须改成「与 hijack 路径一致：只恢复 thread+neon，不恢复 debug state」；
- 若要严格等价，需在写回后补一次 `thread_set_state(thread, ARM_DEBUG_STATE64, ...)` —— 此时线程仍在挂起态，合法。

---

## 2. 三连覆盖面：PASS

补丁不是逐 flavor 跳过，而是把 forward 分支里那一次 `pExceptionInfo->RestoreState(thread)` **整句删掉**。这比逐条跳更彻底。

我另外用二进制独立确认了「删掉即无残留」：

~~~
$ objdump -d libcoreclr | grep -c "0x371f9c"      # RestoreState 的调用点
1
（唯一调用点 0x371968，位于 SEHExceptionThread 的 forward 分支内）
~~~

⇒ v11.0.0 里 `RestoreState` 只有这一个调用者，删掉 forward 分支那次之后，三连不会再从任何地方被触发（函数本身留作死代码，符合 §3.4.3 的说明）。✅

flavor 命名：文档 §3.1/§3.3 用的是 6/17/15，17 标注为 ARM_NEON_STATE64，与 SDK `mach/arm/thread_status.h` 一致（17 = ARM_NEON_STATE64，count 132）。✅ 没有沿用我 t1 报告里的错写。

---

## 3. 语义：**不是零变化** —— F3

任务判据写的是「B 必须语义零变化（换端口或在 reply 前写状态），不得引入新的行为分支」。**这条按字面没有满足，也不该假装满足**：

B 实际引入了三个新东西：

1. 一个新的跨线程握手（`m_forwardExceptionAck` + `WaitForForwardExceptionAck` 自旋）；
2. 一次**额外的异常往返**（UDF #0 让故障线程重新陷入内核）；
3. 一个 feList 命中分支里的**新特判**（PC == RestoreCompleteContext）。

这不是「换端口」也不是「reply 前写状态」，而是**开一次新异常来换取合法写状态窗口**的协议改动。

### 3.1 但它的「可观测语义」基本等价

| 观察点 | 原实现 | B | 判断 |
|---|---|---|---|
| 最终去向 | feList 无 saved handler → KERN_FAILURE → 内核默认动作 | 同一条 feList 逻辑、同一个终态 | ✅ |
| forward 是否自我投递 | remote == 自己 SWAP 的异常口，prev[0]=0 | 未改动该逻辑，文档也明写「不要按转发给上一层设计」 | ✅ |
| forward 分支的 thread_set_state | reply 之后，非法 | 删除 | ✅ 修的就是这个 |

所以建议：**把判据从「语义零变化」改成「可观测语义等价 + 明确列出的新增行为分支」**，并把 §3.2 的时序图作为正式说明。这个判据变更需要 captain 确认，不是 reviewer 自己能改的。

---

## 4. forward 自我投递假设：PASS（但 §2.1 的理由错了 —— F2）

文档 §2.1 写「通知消息里的 thread port 与 `mach_thread_self()` 是同一 task 命名空间里的同一个 port 名」——**这句话是错的**。Mach 的 IPC 命名空间里**每个 right 各自有名字**，同一个 port 的两个 send right 可以是不同名字。t7 日志里 SEH 线程处理的 thread port 是 176135 / 167427，而 `mach_thread_self()` 是 259，明显不是同一个名字。

正确理由应该是：guard 的判据是**线程状态**（是否仍被这台内核的异常投递挂起），不是 right 也不是 port 对象本身；换 right 解析到同一个 port，线程状态没变，所以 no-op。

结论（换端口无用）**仍然成立**，而且 t7 有更直接的证据（probe_excsuspend 成功 vs probe_suspend 失败，同样是写状态，差别只有线程状态）。建议按这个重写，否则上游维护者一句「port 名不是共享的」就能把这一节推翻。

---

## 5. A 变体：PASS（没有被当修复）

- 文档标题就写「对照/止损」，§11 明确 A 是 commit 2 或 follow-up（"fail fast instead of hanging"）。
- A 的代码只做 `PROCAbort(GetSignalForMachException(...))`，并把 forward 分支的 feList 记账整段删掉——因为进程要退出，记账无意义，合理。
- §9.1 末尾还专门提醒 `PAL_MachExceptionMode` 只是诊断开关、不要当修复。

⇒ **不构成 reject 条件**。

一处提请确认：A 的 abort 在 SEH 线程上执行，崩溃报告的触发线程会是 SEH 线程；这与 B 的「触发线程是故障线程」不同——文档 §9 已用这一点做区分判据，写得很清楚。✅

---

## 6. 编译期风险（无法在本机验证）—— F4

本机无 Xcode，只能做符号层核对。用 v11.0.0 的 `libcoreclr.dylib` 查：

| 补丁引用 | 二进制里 | 结论 |
|---|---|---|
| `MachExceptionInfo(thread, sMessage)` | ✅ `MachExceptionInfo(unsigned int, MachMessage&)` @0x372064 | 签名对得上 |
| `ReplyToNotification(sMessage, KERN_SUCCESS)` | ✅ `MachMessage::ReplyToNotification(MachMessage&, int)` | 对得上 |
| `CONTEXT_SetThreadContextOnPort` | ✅ @0x370da4 | 对得上 |
| `RestoreCompleteContext` | ✅ @0x371200（单条 `udf #0`，4 字节） | 与补丁假设一致 |
| `sMessage.GetRemotePort()` | ❌ **0 个符号** | 可能是 header 内联；**必须对源码核对** |
| `restartInfo.ThreadState` / `.__x[0]` | 成员名不在符号表 | 必须核对 machexception.h 的真实字段名 |

顺带确认补丁的核心假设成立：`RestoreCompleteContext` 在 arm64 上就是一条裸 `udf #0`，无 prologue，所以陷入时 x0 仍是第一个实参（CONTEXT*），PC 就是 0x371200 —— 补丁用 `arm_thread_state64_get_pc_fptr(...) == (void*)RestoreCompleteContext` 匹配、用 `__x[0]` 取 CONTEXT 指针，**逻辑自洽**。✅

---

## 7. 回答 reviewer 的三个问题

**Q1：feList 条目在 UDF 那次不删，会不会无限增长？**

不会增长，但**可能 livelock**。理由：

- 条目只在 forward 分支 Add，一个线程一次 forward ⟹ 最多 1 条在途；
- UDF 那次命中后保留条目、写回 CONTEXT、reply KERN_SUCCESS，线程按原 PC 继续 → 同一指令再次 fault（EXC_BAD_ACCESS）→ 命中同一条目且类型一致 → 无 saved handler → KERN_FAILURE → 内核默认动作，此时才删除。整条链上条目数始终 ≤1/线程。
- 真正的风险是**写状态没生效**（例如 CONTEXT_SetThreadContextOnPort 失败但被 CHECK_MACH 吞掉，或 CONTEXT 的 PC 仍指向 UDF）→ 线程再执行 UDF → 再次进特判 → 再写 → 无限往返。这时条目数**不涨**，进程是卡住而不是泄漏。建议加一个计数器/上限，或至少在 CHECK_MACH 失败时走 PROCAbort。
- 只有在「saved handler 非空」的进程里才会累积（每次 re-forward 新增一条、旧的没被消费）。本机实测 prev[0]=0，所以当前不触发；§12 已把这条列为未验证项，可以接受，但建议在上游 PR 描述里显式写明前提。

**Q2：编译后用 IMS_TRACE_MSG=1 IMS_ABORT_ON_RESTORE=1 确认 RestoreState 不再被走到？**

这个验证我同意并且是必须的，但**本机做不了**（补丁未编译，没有可注入的目标）。交接给有 Xcode 的人执行：

~~~bash
cd scripts/interposer
IMS_LOG=/tmp/ims.postpatch.log IMS_TRACE_MSG=1 IMS_ABORT_ON_RESTORE=1 IMS_VERBOSE=1 \
DYLD_INSERT_LIBRARIES=$PWD/build/libimsinterposer.dylib \
  /Applications/Ryujinx.app/Contents/MacOS/Ryujinx "<MK8DX.xci>"
# 预期：进程越过 23.1–23.5s 的 forward 点，日志里 **完全没有** fn=MachExceptionInfo::RestoreState
~~~

注意：一旦补丁删掉了 RestoreState 的调用点，interposer 的 `IMS_ABORT_ON_RESTORE` 就永远不会命中——所以「没有这条日志」既是成功信号，也不能单独作为证据；要配合「23.5s 之后仍在跑」和「无 EXC_GUARD」一起看。

**Q3：三连是整段跳过还是逐条？**

见 §2：是整段（删调用点），比逐条更干净。✅

---

## 8. 结论与必须修的四条

**needs_revision**，必须修：

1. **F1**：删掉/改写 §3.3 的「完整保真」，明确「只恢复 thread+neon，debug state 不恢复」；要么补一次 flavor 15 的写入（线程仍在挂起态，合法）。
2. **F3**：把「语义零变化」改成「可观测语义等价 + 新增分支清单」，并请 captain 确认判据变更。
3. **F2**：重写 §2.1 的论证（port 名不共享），换成「guard 判据是线程状态」的证据链。
4. **F4**：编译前核对 `GetRemotePort` 与 `ThreadState` 的真实名字，否则首建必然失败（本机无法验证）。

修完这四条后，B 的机制侧我这边 **accept**：前提正确、覆盖完整、终态与原实现同段代码、A 定位正确。
