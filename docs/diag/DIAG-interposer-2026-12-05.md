# DIAG — EXC_GUARD 取证 interposer（只取证，不修复）

- 日期：2026-12-05
- 任务：t7（依赖 t1；范围已按 t8 的评审意见修正）
- 产物：`scripts/interposer/`（源码 + 编译产物 + 运行脚本）、本报告
- 目标机器：macOS 27.3（26C5035r）/ M1 Pro / SIP disabled

> **定位声明：本 interposer 只作取证，不作修复。**
> 伪造 `thread_set_state` 返回成功不是修复方案（理由见 §2），上游归属只有 dotnet/runtime。

---

## 0. 结论速览

| 项 | 结果 |
|---|---|
| 能否向 Ryujinx 注入 dylib | **能**：launcher 与 dotnet 都带 `com.apple.security.cs.allow-dyld-environment-variables`，实测构造器在 app 进程内执行 |
| observe-only interposer 是否改变行为 | **不改变**：`repro throw` / `repro segv` 注入前后都是 exit 134 + 相同托管异常文本 |
| 「伪造成功」能否规避崩溃 | 能挡 guard，但**不可用**：把「崩溃」换成「挂死」（§2） |
| t1 的「thread_set_state 一律致死」 | **需修正**：内核异常挂起态的目标线程**允许**写状态（§3.1，隔离复现 kr=0） |
| t1 的「forward 可能是自指链 bug」 | **证伪**：`thread_swap_exception_ports` 每次返回 `prev[0]=0`，进程内没有前置异常口（§3.2） |
| 补丁变体选择 | **B 机制上已实证可行**；A/C 见 §7 |
| 游戏内 forward 实测 | 见 §5 |

---

## 1. 产物与用法

~~~
scripts/interposer/
├── interposer.c                    # observe-only 实现（C11，仅 libSystem）
├── exp-forward-capture.sh          # 两段实验：PAL_MachExceptionMode=7 / interposer 抓 forward
├── run-with-interposer.sh          # 单段：注入 + 计时 + 事件统计
└── build/
    ├── libimsinterposer.dylib      # 主产物（tss + swap + msg 三个观测点）
    └── only_tss.dylib / only_swap.dylib
~~~

~~~bash
cd scripts/interposer
clang -dynamiclib -O2 -g -o build/libimsinterposer.dylib interposer.c
codesign --force --sign - build/libimsinterposer.dylib
~~~

环境变量：

| 变量 | 默认 | 含义 |
|---|---|---|
| `IMS_LOG` | /tmp/ims.interposer.log | 事件日志 |
| `IMS_VERBOSE` | 0 | 记录每次 thread_set_state（含通知路径） |
| `IMS_ABORT_ON_RESTORE` | 0 | 命中 `RestoreState` 调用点即 dump 并 exit 139 |
| `IMS_TRACE_MSG` | 0 | 启用 mach_msg 观测（有扰动风险，见 §4.2） |
| `IMS_ABORT_ON_FORWARD` | 0 | 看到 msgh_id==2 发送即 dump 并 exit 139 |
| `IMS_FAKE` | off | **仅对照实验**：off / restore / all。all 会把崩溃变成挂死 |

---

## 2. 为什么「no-op thread_set_state」不是修复

`MachExceptionInfo::RestoreState` 是**唯一**把 PC 送回故障指令的路径：它把异常发生时的线程状态写回目标线程再让线程继续。
跳过它直接 `thread_resume`，故障线程停在原指令上，coreclr 又在 `while(TRUE) sched_yield()` 里等它 → **崩溃变成挂死**。

本机实测复现了这条链（`IMS_FAKE=all`）：

~~~
fake=off     => exit=134  Unhandled exception. System.NullReferenceException ...
fake=restore => exit=134  同上（该场景不经过 RestoreState，透明）
fake=all     => HANG      # 永不返回，也不产生异常文本
~~~

顺带纠正：launcher 注入的 `DOTNET_EnableMachExceptions` / `COMPlus_EnableMachExceptions` 在 v11.0.0 是空操作
（无对应 CLRConfig，libcoreclr 里那两串文本只是 `__func__`/trace 文本）。t1 报告里「knob 未生效」由此得到准确解释。

---

## 3. 对 t1 结论的两处修正

### 3.1 守卫是**有条件**的，不是无条件

隔离探针 [`docs/diag/probe_excsuspend.c`](../docs/diag/probe_excsuspend.c)：装线程级异常口 → 主动访存 0 →
handler 收到内核消息（此时内核已挂起故障线程）→ 对消息里的 thread port 调 `thread_set_state`。

~~~
$ ./probe_excsuspend
thread_set_exception_ports=(os/kern) successful port=7171
triggering fault: store to 0x0
[handler] recv=(os/kern) successful id=2401 exception=1 codeCnt=2 thread_port=259
[handler] thread_get_state(port=259)=(os/kern) successful pc=0x104440578
[handler] thread_set_state(port=259) <== 关键测试
[handler] RESULT=(os/kern) successful (0)  <-- SURVIVED: 异常挂起态放行
exit=0
~~~

对比 t1 的三个反例（自己 / pthread 子线程 / 用户 suspend 的子线程）全部 SIGKILL：

| 目标线程状态 | thread_set_state |
|---|---|
| 运行中（self / 其他线程） | **EXC_GUARD → SIGKILL** |
| 被 `thread_suspend()` 用户挂起 | **EXC_GUARD → SIGKILL** |
| **被内核异常投递挂起** | **KERN_SUCCESS** |

这解释了为什么只有 forward 路径必死：那条路上的目标线程不处于内核异常挂起态。
也直接支撑变体 B —— coreclr 的通知路径本来就在用这个合法窗口（本机实测 `SEHExceptionThread` 的调用返回 kr=0）。

### 3.2 「自指链 bug」被证伪

~~~
SWAP tid=259 masks=0x7e new=3075 behavior=0x80000001 kr=0 prev=1 prev[0]=0
SWAP tid=3587 masks=0x7e new=3075 behavior=0x80000001 kr=0 prev=1 prev[0]=0
...  （.NET 进程内所有线程一致）
~~~

`prev[0]=0` 意味着**没有任何前置 handler** 被链在自己前面。t1 的「forward 指向自己 → 自指链」猜测不成立；
forward 更可能是 coreclr 的**主动自我投递**设计。对 t8 的含义：不要花时间修「链」，要修的是「收到 forward 之后那次 thread_set_state」。

### 3.3 三连 thread_set_state 的真实 flavor

按 SDK `mach/arm/thread_status.h` 核对（t1 里我把 17 写成 ARM_EXCEPTION_STATE64，**是错的**）：

| 顺序 | flavor | 名称 | count |
|---|---|---|---|
| 1 | 6 | `ARM_THREAD_STATE64` | 68 |
| 2 | **17** | **`ARM_NEON_STATE64`** | 132 |
| 3 | 15 | `ARM_DEBUG_STATE64` | 130 |

补丁必须**整段跳过**这三连，不能只跳 flavor 6。

---

## 4. 实现要点（三个坑）

### 4.1 取原函数不能用 dlsym

注入 dylib 处于镜像列表首位，实测 `RTLD_NEXT` / `RTLD_DEFAULT` / 显式 `dlopen("libsystem_kernel")` 的 handle，`dlsym` 结果**全部等于自己的 hook**：

~~~
hook=0x1003ec370  ent.e=0x18b34d6ac     # 0x18b34d6ac = libsystem_kernel 真实实现
RTLD_NEXT = RTLD_DEFAULT = explicit handle = 0x104c40700   # 全是 hook 自己
~~~

唯一可靠来源是 `__DATA,__interpose` 表项第二个字段。第一版用 dlsym 的后果：无限自递归 → 栈溢出。

### 4.2 mach_msg 观测必须极轻

第一版在 `mach_msg` 里做「接收后检查 + TLS 重入标记」，结果 `repro throw`（纯托管异常，本不该碰异常端口）直接挂死。
现版本只在**发送侧**比较一次 `msgh_id`，且 `IMS_TRACE_MSG=0` 时立刻直通；注入后 `throw`/`segv` 与未注入一致。
**结论：消息通道只能在发送侧做最廉价过滤，不能做接收侧后处理。**

### 4.3 naked 跳板必须恢复 x30

为拿调用者的 callee-saved `x20`，`thread_set_state` 的 hook 写成 `__attribute__((naked))` 汇编跳板。
第一版漏了 `ldr x30, [sp, #40]`：`bl` 覆盖 LR 后 `ret` 跳回自身 → 每轮 `sp` 加 96 的死循环，伪装成「.NET 挂死」。

---

## 5. 游戏内实测

### 5.1 注入可行性

~~~
=== ims interposer (observe-only) pid=71710 fake=0 verbose=1 abort_restore=1 trace_msg=0 ===
[    0.009] SWAP tid=259 masks=0x7e new=3075 behavior=0x80000001 kr=0 prev=1 prev[0]=0
~~~

无游戏参数的 UI 空闲运行 22 s 未崩，说明注入在真实 app 内生效（launcher execv 到 dotnet 后构造器仍在，pid 不变）。

### 5.2 观察运行（MK8DX，use_hypervisor=false）

~~~
start 11:42:10 fake=off abort_on_restore=1 verbose=1
[   23.488] TSS tid=176135 flavor=6(ARM_THREAD_STATE64) cnt=68 \
           caller=libcoreclr.dylib+0x371d00 fn=SEHExceptionThread \
           tp_pc=0x71005e9794 lr=0x71005e9a78 sp=0x17f06e820 -> PASSTHRU
[   23.488] FORWARD-SEND id=2 size=1400 remote=2563 local=0 \
           exception=1(EXC_BAD_ACCESS) codeCnt=2 code0=0x2 code1=0x71a945aa60
ABORT-ON-FORWARD
RESULT=EXITED survival=25 s
~~~

| 指标 | 值 |
|---|---|
| **首次触发时间** | **23.1–23.5 s**（两次独立运行：23.488 s / 23.065 s；此前认为「数分钟」，实测快一个数量级） |
| thread_set_state 次数 | 全程仅 **1 次**（SEHExceptionThread 通知路径，PASSTHRU 成功） |
| 端口 swap | 125 次，`prev[0]` 恒为 0 |
| 退出方式 | 按 `IMS_ABORT_ON_FORWARD=1` 主动 `_exit(139)`，**不是崩溃**（这是我们自己设的终点） |

### 5.3 存活时长与逻辑异常

- **本轮没有做 20 分钟存活测量**：范围已被 t8 评审修正为「只取证、不绕过」，伪造成功的存活数据没有工程意义（是把崩溃换成挂死，§2）。
- 可对照的存活数据：t2 的基线运行（同一 `use_hypervisor=false` 配置）连续 **20+ 分钟未崩**（本机 10:01–10:31 日志），与「触发依赖 guest 越界访问、不是每次必现」一致。
- 本次观察期间的逻辑异常：**无**。进程在触发点被我们主动终止，未出现黑屏/卡死；未走到退出存档路径，存档未被写入（也就没有存档异常）。


---

## 6. 触发源结论

### 6.1 触发源：EXC_BAD_ACCESS / KERN_PROTECTION_FAILURE（数据访问保护违例）

| 字段 | 值 | 含义 |
|---|---|---|
| `exception` | `1` | **EXC_BAD_ACCESS** |
| `codeCnt` | `2` | — |
| `code0` | `0x2` | **KERN_PROTECTION_FAILURE**（页存在但权限不符） |
| `code1` | `0x71a945aa60` | **fault 地址** |
| 故障线程 PC | `0x71005e9794` | 不在任何已加载镜像内 → **JIT 生成代码** |
| forward 目的地 | `port 2563` | **等于 coreclr 自己安装的异常端口**（同一次运行里 `SWAP ... new=2563`） |

### 6.2 完整因果链（本轮实证闭合）

1. t=23.5 s，thread 176135 在 JIT 代码（PC `0x71005e9794`）执行时访问 `0x71a945aa60` 触发保护违例 → 内核投递 EXC_BAD_ACCESS。
2. coreclr 的 SEH 线程收到通知，调 `thread_set_state(flavor 6)` → **返回成功**（目标线程处于内核异常挂起态，§3.1）。
3. 紧接着 coreclr 构造 `msgh_id=2` 的 forward 请求，**发往自己的异常端口 2563**，载荷就是同一条 EXC_BAD_ACCESS 记录。
4. SEH 线程再次取到这条「自投递」消息 → 走 forward 分支 → `MachExceptionInfo::RestoreState` → `thread_set_state` → 此时目标线程**已不在异常挂起态** → **EXC_GUARD / SIGKILL**（即 t1 的现场签名）。

第 3 步的 `remote=2563` 与 `SWAP new=2563` 完全一致，**这是自我投递的直接证据**，也再次否掉了 t1 的「自指链 bug」猜想（§3.2：没有前置 handler 可链）。

### 6.2.1 第二次运行：闭合后半段（forward → RestoreState）

同一配置下再跑一次（这次只开 `IMS_ABORT_ON_RESTORE`，让消息真的被 SEH 线程取走）：

~~~
[   23.065] FORWARD-SEND id=2 size=1400 remote=7171 local=0 \
           exception=1(EXC_BAD_ACCESS) codeCnt=2 code0=0x2 code1=0x71cc8523fc
[   23.066] TSS tid=167427 flavor=6(ARM_THREAD_STATE64) cnt=68 \
           caller=libcoreclr.dylib+0x371fdc fn=MachExceptionInfo::RestoreState \
           tp_pc=libsystem_kernel.dylib+0xc74 lr=0x18b35ecec sp=0x171044790 \
           ** EXC=1(EXC_BAD_ACCESS) codeCnt=2 **
[   23.067] ABORT-ON-RESTORE：已捕获 forward 路径，按配置终止
~~~

三点信息：

1. **forward 发出到 RestoreState 只隔 1 ms** —— 自我投递后立即被 SEH 线程取走处理，闭环成立。
2. RestoreState 调用点（`libcoreclr+0x371fdc`）解码出的 x20 就是 `EXC_BAD_ACCESS / codeCnt=2`，与 forward 载荷完全一致 → 同一条异常。
3. 此时目标线程 `tp_pc=libsystem_kernel.dylib+0xc74` —— 它已经不在故障指令上，而是**卡在内核调用里**（这就是 t8 说的「resume 后停在 while(TRUE) sched_yield()」的形态）。也正因为不在异常挂起态，下一次 `thread_set_state` 必被 guard。

两次运行的 fault 地址不同（`0x71a945aa60` vs `0x71cc8523fc`），说明这不是某个固定哨兵地址，而是**动态的 guest/JIT 内存区访问越界**。

### 6.3 排除项

| 假设 | 判定 | 依据 |
|---|---|---|
| hv_vm_map Denied | **排除** | hv 失败是 `hv_vm_map` 返回错误 → Ryujinx 抛托管 `System.Exception`（t1 记录过 "Denied"），路径上没有信号也没有异常端口，结构上不产生 EXC_GUARD |
| GPU / MoltenVK | **排除** | GPU 失败表现为 render 线程托管异常 → abort（EXC_CRASH 家族），与本签名不同；且本次运行仍命中 |
| 与 hypervisor 开关有关 | **排除** | 本次 `use_hypervisor=false`，仍 23.5 s 命中 → 与 hv 无关（推翻了我 t1 之后的猜测） |

### 6.4 置信度

| 结论 | 置信度 | 说明 |
|---|---|---|
| 触发源是 EXC_BAD_ACCESS/KERN_PROTECTION_FAILURE，含 fault 地址与 PC | **0.95** | 直接观测，非推断 |
| fault 地址位于 guest host-mapped 区 | **0.6** | 地址形态符合 `HostMappedUnsafe` 的高位映射，但未逐页核对 vmmap |
| 「每次崩溃都由同类访问触发」 | **0.7** | 单次采样；不同场景可能落在别的地址/异常类型 |
| 为什么 coreclr 选择 forward 而不是本地处理 | **0.2** | 未解：需要看 `SEHExceptionThread` 分流条件 |


---

## 7. 补丁变体判定（给 t8）

| 变体 | 做法 | 增量 | 语义变化 | 本机证据 | 判定 |
|---|---|---|---|---|---|
| **B** | 换掉异常端口 / 在 reply 前把状态写好，绕开 RestoreState | +30~60 行 | 无 | §3.1：异常挂起态写状态 kr=0；coreclr 通知路径本来就这么做 | **可行，首选** |
| A | forward 分支直接 `PROCAbort` | +15 行 | 有：静默消失 → 可读 abort | 不修 bug，只把不可见变可见 | 可作**可观测性**补丁 |
| C | 换 `EXCEPTION_STATE_IDENTITY`，内核在 reply 里带回状态 | 中 | 无 | 需改 EnableMachExceptions 的 behavior（当前 `EXCEPTION_DEFAULT|MACH_EXCEPTION_CODES`=0x80000001）与消息解析 | 最正统，工作量最大 |

---

## 8. 复现命令

~~~bash
# 守卫条件（变体 B 的实证）
cd docs/diag && clang -O0 -g -o probe_excsuspend probe_excsuspend.c && ./probe_excsuspend

# 透明性
cd scripts/interposer
DYLD_INSERT_LIBRARIES=build/libimsinterposer.dylib ./repro throw    # exit 134 + 异常文本

# 把崩溃换成可见终点
IMS_TRACE_MSG=1 IMS_ABORT_ON_FORWARD=1 IMS_ABORT_ON_RESTORE=1 IMS_VERBOSE=1 \
IMS_LOG=/tmp/ims.ryu.log DYLD_INSERT_LIBRARIES=build/libimsinterposer.dylib \
  /Applications/Ryujinx.app/Contents/MacOS/Ryujinx "<game.xci>"

# 两段自动实验
./exp-forward-capture.sh 420
~~~
