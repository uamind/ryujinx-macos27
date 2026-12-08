# REVIEW（round 2）— coreclr A/B 补丁的增量复核

- 日期：2026-12-05
- 复核对象：t16 对 t14 findings 的修订增量（docs/pr/RUNTIME-EXC_GUARD-2026-12-05.md、reports/runtime/coreclr-patch-B.diff）
- 只核增量，不重开机制讨论。第一轮全文见 docs/diag/REVIEW-coreclr-patch-2026-12-05.md

## 判定：**accept**

四条 findings 的实质要求全部闭合。另有一条**非阻塞**的措辞残留（见 §3），建议写 PR 正文前统一，不需要再走一轮。

| # | 要求 | 状态 | 依据 |
|---|---|---|---|
| F1 | 改成「不恢复 debug state + 理由」 | ✅ 闭合 | §3.3:131 表格明写「只写 thread(6,68)+neon(17,132)，不写 debug(15,130)（该函数体内 flavor 15 出现 0 次，t14 反汇编确认）」；:137-141 给了三条理由（无人改过 BVR/BCR/WVR/WCR；终态是 re-fault→KERN_FAILURE→内核默认动作；将来可补 flavor 15）。补丁侧同步：B.diff:72 注释「the debug state is deliberately not written back」 |
| F2 | 改为「guard 判据是线程状态」 | ✅ 闭合 | §2.1:60 明确**撤回**旧前提（port 名按 right 分配，同一 port 的不同 send right 可以是不同名字，并列出 176135/167427 vs 259）；:61-64 换成 probe_excsuspend（KERN_SUCCESS）对照 probe_suspend（137）；结论落在 :66「必须改变的是写状态时线程所处的状态，不是端口」。全文「同一个 port 名」命中 0 |
| F3 | 清除 zero-semantic-change 表述并列出新增分支 | ✅ 实质闭合 | §3.3 标题改为「可观测语义等价，不是逐行等价」；新增 §3.5 列 N1 ack 握手 / N2 UDF 往返 / N3 feList 特判，各自失效模式齐全；「零变化 / zero semantic」命中 0 |
| F4 | 给出可核验的符号/成员 checklist | ✅ 闭合 | 新增 §7.1，10 项 file:line；见 §2 的独立核对与「仍是纸上」的清单 |
| 附 | §9.2 两条验收注意、§11 第 6 条上游加固建议 | ✅ 已写 | §9.2:325-326 与 §11:354-357 与我 t14 的原话一致 |

---

## 1. 独立校验（我自己跑的，不采信声明）

**diff 结构自检**（不依赖源码树，可独立复现）：

~~~
B: 153 lines, 7 hunks, 0 mismatched
A:  80 lines, 3 hunks, 0 mismatched
（方式：逐 hunk 核对 @@ -a,b +c,d @@ 头与 hunk 体的 +/-/空格 行数是否相符）
~~~

**关于 git apply --check**：本机没有 coreclr 源码树，用空文件建假树复现不了上下文，所以**这一项我无法独立验证**，采信 t16 的声明。真正的验证必须在有源码的机器上做一次，建议并入 §7.1 的第一项。

---

## 2. 回答 reviewer 的两个问题

### Q① §3.5 的 N3 失效模式描述够不够？

**够，建议补一个现场可观测症状**。

现在写的「写回失败被 CHECK_MACH 吞掉 → 线程再次 UDF → 无限往返（卡住而非泄漏）」在机制上准确，缺的是**怎么在现场把它和正常崩溃区分开**：

- 症状是 **CPU 单核打满 + 进程不退出 + ~/Library/Logs/DiagnosticReports 里没有新 .ips**；
- 真崩溃会留 .ips，真挂死不会 —— 这条可以直接细化 §9.1 的第 4 条「不得永不返回」。

补这一句即可，不必改代码。

### Q② §7.1 里哪些还是「纸上核对」？哪些我能从二进制补证？

按 t14 的方法（v11.0.0 libcoreclr.dylib 反汇编）逐项过了一遍：

**已由我独立从二进制证实**（与 checklist 一致）：

| 项 | 我的证据 |
|---|---|
| MachExceptionInfo(mach_port_t, MachMessage&) 构造 | 符号 __ZN17MachExceptionInfoC2EjR11MachMessage @0x372064，签名对得上 |
| CONTEXT_SetThreadContextOnPort 存在且**只写 17+6** | @0x370da4；函数体内 mov w1,#0x11(17,132) 与 mov w1,#0x6(6,68) 各一次，flavor 15 出现 0 次 |
| ReplyToNotification(MachMessage&, int) | __ZN11MachMessage19ReplyToNotificationERS_i @0x373060 |
| RestoreCompleteContext 是裸 UDF | @0x371200 单条 udf #0x0（4 字节，无 prologue）→ 用 __x[0] 取 CONTEXT*、用 PC 比较都成立 |
| GetRemotePort 无导出符号 | nm 命中 0，与「内联」判断不矛盾（但不构成证明） |

**补强一条 checklist 里没有的**：MachExceptionInfo 的字段偏移可以反推，且顺序支持 ThreadState/FloatState/DebugState 的命名——
RestoreState 用 this+0x18（flavor 6，68 words=0x110）、this+0x130（17，132=0x210）、this+0x340（15，130=0x208），
三段长度与三个 flavor 的 count 完全吻合、顺序一致。这间接证明成员顺序正确（名字仍需源码确认）。

**仍然是纸上核对、需要源码或编译才能确认的**：

- struct 成员**名字** ThreadState / FloatState / DebugState（偏移对，名字只能看头文件）；
- machmessage.h:139 等**具体行号**（无法验证是否随版本漂移）；
- CONTEXT_SetThreadContextOnPort 的 LPCONTEXT 形参名（我按 ABI 推的，没看声明）；
- ARM_DEBUG_STATE64_COUNT 在 :1341 的既有用法。

这四项不影响 B 的机制结论，但决定**首建能不能过**。所以 §7.1 的第一项应写成「装好 Xcode 后先跑 git apply --check + 首建」，不要停在符号表层面。

---

## 3. 非阻塞残留 —— **已闭合（resolved, 2026-12-05 12:21 复核）**

F3 的实质是「不要再声称零变化」。§3.3 已改到位，但两处**摘要级**表述还留着未加限定的说法：

| 位置 | 现文 | 建议 |
|---|---|---|
| §5:181 | 语义：等价（保留转发给上一层 handler） | 改成「可观测等价」 |
| §11:350 | PR 只带 B（语义不变） | 改成「可观测语义等价」——这句会直接影响 PR 正文措辞 |

写 PR 正文前统一即可，不需要再走一轮复核。

### 3.1 闭合确认（round 2 之后，我只验证这三行，未重开全文）

| 检查 | 结果 |
|---|---|
| 残留措辞 | `grep -cE '语义不变|语义 \| 等价|（语义不变）'` = **0**；`可观测语义等价` 出现 5 次（§0 / §3.3 / §5 / §6.2 / §11 已统一） |
| §9.1 第 4 条 | 已补现场症状：「单核 CPU 打满 + 进程不退出 + DiagnosticReports 无新 .ips → 卡住；真崩溃必留 .ips」 |
| §7.1 | 已加「第 0 步：git apply --check + 首建」，四项纸上核对标 ⚠️；我给的字段偏移证据（+0x18/+0x130/+0x340 vs 0x110/0x210/0x208）已写进 ThreadState 行作为「成员顺序无误」的补强 |

结论不变：**accept**。补丁字节未变（B 153 行/7 hunk、A 80 行/3 hunk），本条残留属文档措辞，闭合后不影响任何机制结论。

---

## 4. 结论

**accept**。B 的机制侧我已无异议：前提正确（异常挂起态才可写状态，probe_excsuspend 实证）、三连整段绕开（RestoreState 在 v11.0.0 只有 1 个调用点，删除即无残留）、终态与今天同段代码、新增分支已显式列出并给出失效模式、A 的定位（止损/对照，不是修复）也正确。

下一步真正的门槛不在文档，而在**编译**：§7.1 那四项纸上核对 + 首建，建议交给有 Xcode 的人；编译通过后再用 t7 的 interposer 跑 §9.1 的判定。
