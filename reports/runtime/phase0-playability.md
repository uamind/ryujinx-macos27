# 阶段0 可玩性验证结论（t2，captain 代收尾）

- 日期：2026-12-05
- 配置：`use_hypervisor: false`（软件 JIT）· Vulkan · shader cache 开 · vsync 关
- 结论：**A 路线（关 hypervisor）不成立。** EXC_GUARD 依旧发生，只是从「进游戏必崩」变成「晚几分钟崩」。

## 证据

| 会话 | 起止 | 结果 |
|---|---|---|
| 10:01:15 | CSV 采样 ≥21 分 36 秒（目视最后一次确认在 00:17:02） | 目视可玩；随后退出 |
| 10:24:58 | 2106 行，最后日志 00:06:00 | 10:15:39 `EXC_GUARD`（Retired `dotnet-2026-12-05-101539.ips`） |
| 11:28:49 | 366 行，最后日志 00:00:16 | 11:29:17 `EXC_GUARD`（距启动约 28 秒） |

两份新 `.ips` 与 12-04 四份**逐帧一致**：

```
EXC_GUARD / GUARD_TYPE_MACH_PORT / "THREAD_SET_STATE on mach port 6 (guarded with 0x0)"
  mach_msg2_trap ← thread_set_state ← MachExceptionInfo::RestoreState ← SEHExceptionThread
```

对应会话日志里 `Unhandled exception` 计数为 0 —— 仍然没有任何托管异常文本，符合 t1/t10 的机制判断：进程在 `DispatchManagedException` 之前就死了。

## 对比：Rosetta x64 没有同类崩溃

DiagnosticReports 中所有 `EXC_GUARD` 报告的 `Code Type` 均为 `ARM-64`；x86_64（Rosetta）跑的多次会话没有产生任何 `.ips`。推断：x64 coreclr 走信号路径，不碰 `thread_set_state`，因此**稳定但慢**。

## 结论与去向

- 软件 JIT 不能解决静默崩溃，**不作为交付方案**（t10 已实证 `ret` 会挂死，t1 已定位内核硬化，A 只是去掉 hv 这个故障源）。
- 本地唯一能同时拿到「原生 arm64 + 稳定」的路径是 **F：打补丁重编 libcoreclr**（t8 给出 A/B/C 三个变体，B 可观测语义等价；t10 的 5 行 repro 可秒级判定变体）。前置条件：完整 Xcode（当前只有 CommandLineTools）。
- 过渡期若需要「能玩」：Rosetta x64 版（历史实测无崩溃，代价是帧数）。
