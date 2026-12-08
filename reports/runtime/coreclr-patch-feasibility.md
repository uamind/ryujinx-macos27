# 评估 — patched coreclr 路线的成本与可行性

- 评估日期：2026-12-05
- 任务：t8 — 评估“用 dotnet/runtime 源码重建一个只改 `MachExceptionInfo::RestoreState` 的 `libcoreclr.dylib`，替换 app 内 runtime”是否可行，并与 interposer hook 方案取舍，给出最小 PoC 与机时
- 前置结论来源：`docs/diag/DIAG-exc-guard-2026-12-05.md`（t1）
- **本次未执行任何构建**（遵守任务约束）。所有“可行/不可行”判断基于：二进制取证、上游 v11.0.0 源码逐行核对、工具链实测、以及 3 组运行期对照实验
- 本机：MacBookPro18,1 / M1 Pro 10 核 / macOS 27.3 (26C5035r) / SIP disabled

---

## 0. 结论摘要

| # | 结论 | 置信度 |
|---|---|---|
| 1 | **技术上可行**：同 commit 重建 `libcoreclr.dylib` 并替换进 app 没有 ABI 拦路虎——运行时是标准 shared framework 布局（`shared/Microsoft.NETCore.App/11.0.0`），app 已 adhoc 签名且带 `disable-library-validation`，重签后必定能加载 | 0.90 |
| 2 | **但成本不在“构建”，在三件固定开销**：① 本机没有完整 Xcode（dotnet/runtime 官方硬要求，约 10 GB / 30 min）；② 必须与 `11.0.0` 同 commit 构建，否则 coreclr ↔ `System.Private.CoreLib` 的 RuntimeExport/对象布局契约会破；③ 替换后必须整包重签（bundle 有 378 个 sealed 文件） | 0.85 |
| 3 | **t1 提的补丁 ①「macOS≥26 直接 return」按字面写会从“崩”变“挂”**：forward 之前 `HijackFaultingThread` 已把线程 PC 改到 `PAL_DispatchException`，`RestoreState` 是把 PC 送回故障指令的唯一手段；不还原就 `thread_resume`，线程永远在 `while (TRUE) sched_yield()` 里空转。必须配套终止路径（详见 §2.2） | 0.90 |
| 4 | **interposer 不是修复方案，是取证方案**：同理由（§2.2），no-op `thread_set_state` 同样导致挂死。它的真实价值是 ~1 h 内定位“到底什么故障触发了 forward”（t1 §9.2 当前置信度仅 0.30），并顺带近似验证“abort 替代 forward”这条最小补丁 | 0.85 |
| 5 | **launcher 现在注入的 `DOTNET_EnableMachExceptions=0` 是空操作**：.NET 11 里没有这个配置项（`src/coreclr` 全树 grep 无 CLRConfig，二进制里那两个字符串是 `NONPAL_TRACE`/`__func__` 文本）。唯一真实的 knob 是 `PAL_MachExceptionMode`，实测 `=7` 会**关掉托管异常翻译**（exit 139、无任何异常文本），不能当修复，但**可以当取证工具**（§2.1） | 0.95 |
| 6 | **推荐顺序**：~1 h interposer 取证（拿到真实故障 + 验证 abort 语义）→ ~0.5 h“文件级字节补丁 + 重签”验证安装/签名链路 → **最后**才决定是否投 1.8–3.2 h 做同 commit 重建 | — |

**一句话**：patched coreclr 这条路本身没有技术障碍，真正的问题是——**在花两天构建之前，你其实只需要一小时就能知道这个补丁该长什么样**。

---

## 1. 事实基线（本次实测）

### 1.1 运行时与版本

| 项 | 值 | 来源 |
|---|---|---|
| 私有运行时根 | `/Applications/Ryujinx.app/Contents/Resources/dotnet` | 目录结构 |
| 分享框架 | `shared/Microsoft.NETCore.App/11.0.0/`（199 个条目） | `ls` |
| `.version` | `297acf930fb0f5c07fd4e51d78e521b4ad2e5d1f` / `11.0.0` | `cat .version` |
| `dotnet --info` | Host 11.0.0 / arm64 / commit `297acf930f` / RID `osx-arm64` | 实测 |
| `libcoreclr.dylib` | 5,451,056 B，arm64 thin，UUID `CA039466-FDB0-358D-A4B1-3A0472B0127C` | `file` / `dwarfdump --uuid` |
| 构建目标 | `LC_BUILD_VERSION platform=1 minos=14.0 sdk=15.5` | `otool -l` |
| 官方签名 | `Developer ID Application: Microsoft Corporation (UBF8T346G9)`，flags=0x10000(runtime)，带时间戳 | `codesign -dvvv` |
| 上游源码锚点 | `dotnet/runtime` tag `v11.0.0` = `deae2e32bf0e018e09d64597b7c59b62b73bb3ce` | GitHub API |
| host commit 归属 | `297acf930f…` 在 dotnet/runtime **查不到**（API 404）→ 属 VMR / `dotnet/dotnet` 侧 host 构建 commit，**不能**当 coreclr 源码锚点 | GitHub API |
| `System.Private.CoreLib.dll` | `AssemblyVersion=11.0.0.0`，PublicKeyToken 8 字节 | `AssemblyName.GetAssemblyName` 实测 |

> 版本对齐的含义：GA tag 构建出来的 `libcoreclr` 版本串同样是 `11.0.0`，`System.Private.CoreLib` 仍是 `11.0.0.0`——这是“只换一个 dylib”能成立的前提。**若拿 main / 其他 tag 构建，这一条立刻不成立**（§3.1）。

### 1.2 app 的签名词形（决定能不能替换）

| 项 | 值 |
|---|---|
| bundle 签名 | `Signature=adhoc`，`CodeDirectory v=20400`，`Sealed Resources version=2 rules=13 files=378` |
| `codesign --verify --deep --strict` | 当前 **exit 0**（基线干净，可直接对比替换后） |
| 主程序 entitlements | `allow-jit` / `allow-unsigned-executable-memory` / `allow-dyld-environment-variables` / `disable-library-validation` / `disable-executable-page-protection` / `debugger` / `get-task-allow` / **`hypervisor`**（8 项） |
| quarantine | 无（`xattr` 为空） |
| 体积 | 206 MB |

> 两个直接推论：① `disable-library-validation` 意味着**换成自己 adhoc 签的 dylib 不会被 AMFI 拒绝**；② `allow-dyld-environment-variables` 意味着 **DYLD 注入类方案（interposer）现在就能用**，不需要额外签名手术。

### 1.3 构建工具链现状（实测）

| 依赖 | 要求（v11.0.0 `docs/workflow/requirements/macos-requirements.md`） | 本机 | 判定 |
|---|---|---|---|
| Xcode | **完整 Xcode**（`xcode-select --switch /Applications/Xcode.app/...`） | 只有 CommandLineTools；`xcodebuild -version` 直接报错；`/Applications/Xcode*.app` 不存在 | **P0 缺口** |
| CMake | ≥ 3.26（`src/coreclr/CMakeLists.txt` 第 1 行 `cmake_minimum_required(VERSION 3.26)`） | 4.5.1 | OK（cmake 4 对旧子工程策略收紧，需首建验证） |
| ninja | 需要 | 1.13.2 | OK |
| python3 | 需要 | 3.15.2 | 风险（3.15 太新，`eng/` 脚本可能踩弃用） |
| icu4c | 需要 | 79.1 | OK |
| pkg-config | 需要 | 3.0.11 | OK |
| macOS SDK | 需要 | 26.2（CLT 内） | OK |
| 磁盘 | 数十 GB | 196 GiB 可用 | OK |
| 网络 | NuGet + GitHub | `api.github.com` 200 / 0.7 s；`api.nuget.org` 302 | OK |
| 源码包 | — | `codeload` v11.0.0 tar.gz = 89 MB，下载 14 s | OK |

---

## 2. 先把三个必须先纠正的点钉住（review findings）

这一节是本次评估最重要的部分：它们直接改变“补丁该怎么写”和“该先做哪一步”。

### 2.1 F1：现在注入的 `EnableMachExceptions` 是个假 knob；真 knob 会把托管异常翻译一起关掉

**事实链**

1. `scripts/lib/launcher.c:153-156` 每次启动都 `setenv("DOTNET_EnableMachExceptions","0")` + `setenv("COMPlus_EnableMachExceptions","0")`。
2. 全树 grep（`src/coreclr` 105 MB 全量）：`EnableMachExceptions` 只以**函数名/日志文本**出现（`CPalThread::EnableMachExceptions`、`NONPAL_TRACE("EnableMachExceptions: THREAD PORT…")`）；`src/coreclr/inc/clrconfigvalues.h` 里**没有任何 mach 相关配置项**。
3. 二进制里 `EnableMachExceptions` / `DisableMachExceptions` 与 `SEHExceptionThread`、`SuspendMachThread`、`CONTEXT_SetThreadContextOnPort`、`thread_resume` 连成一片（文件内相邻偏移 0x3e6352/0x3e637c）——典型的 `__func__`/trace 字面量簇，不是配置表。
4. 结论：**这个 env 从 .NET 11 起就没有消费方**。t1 §8「注入没生效」不是配置没读到，是 knob 根本不存在。

**唯一真实的 PAL knob**：`PAL_MachExceptionMode`（`EnvironGetenv` 直读、无前缀；值 1/2/4 按位抑制 illegal/debugging/managed，7 = 全抑制）。为 7 时 `GetExceptionMask()` 返回 0 → `CPalThread::EnableMachExceptions()` 提前 return → 线程根本不装 mach 异常端口。

**实测**（本机、`docs/diag/dotnet-repro` 现成二进制，未构建任何东西）

| 运行 | exit | 输出 |
|---|---|---|
| 默认 | **134**（SIGABRT） | `Unhandled exception. System.NullReferenceException … at Program.Boom` |
| `PAL_MachExceptionMode=1` | 134 | 同上（托管 mask 仍开） |
| `PAL_MachExceptionMode=3` | 134 | 同上 |
| `PAL_MachExceptionMode=7` | **139**（SIGSEGV） | **只有启动 banner，没有任何异常文本** |

**判定**：mach 异常接管在 macOS 上是**承重结构**——关掉它，真实原生故障退化成裸 SIGSEGV，托管异常链直接消失。所以“用环境变量绕开 RestoreState”这条零成本路**已被实测否决**（0.95）。

**但它有一个高价值副作用**：`PAL_MachExceptionMode=7` 把“不可观测的 EXC_GUARD 静默杀”换成“一次带真实 fault 地址、真实 PC、真实线程栈的正常崩溃报告”。t1 §9.2 缺的正是“谁触发了 forward”。**建议把它当取证仪器用，5 分钟、零构建**（§5 P0a）。

### 2.2 F2：`RestoreState` 直接 return = 挂死，不是修好

源码链条（v11.0.0 逐行核对）：

| 步骤 | 位置 | 行为 |
|---|---|---|
| 1 | `HijackFaultingThread`（machexception.cpp:939） | `arm_thread_state64_set_pc_fptr(ts64, PAL_DispatchException)` → **把故障线程 PC 改到 PAL_DispatchException**，伪造栈帧，然后 `thread_set_state` |
| 2 | `PAL_DispatchException`（:435） | 在本线程分发托管异常；**未处理**时 `SendForwardException(s_ExceptionPort, …)` → 消息投回 coreclr 自己的异常口，然后 `while (TRUE) sched_yield();` 自旋等 |
| 3 | `IsForwardExceptionRequest` 分支（:1200） | `SuspendMachThread(thread)` → `RestoreState(thread)`（把 PC/NEON/DEBUG 还原成故障现场）→ 登记 feList → `thread_resume(thread)` |
| 4 | 重跑 | 线程回到故障指令 → **再次 fault** → 内核再发一次 2405 → SEH 线程按 feList 命中，转发给前一个 handler 或回 `KERN_FAILURE` → 进程以真实信号死掉（.ips 里“真实崩溃地址”的来源） |

若第 3 步把 `RestoreState` 变成空操作：PC 仍停在 `PAL_DispatchException` 的返回路径上，`thread_resume` 之后线程持续 `sched_yield()`——**第 4 步永远不会发生，进程既不崩也不退，表现为卡死**（其它线程活着，用户看到冻结）。

**判定**：`RestoreState` 在 forward 路径里是**唯一**能把 PC 送回故障点的手段，不是“可忽略的错误恢复”（0.90）。t1 §8 的改法 ① 必须改写成下面三条之一：

| 变体 | 做法 | 改动量 | 语义代价 | 可上游性 |
|---|---|---|---|---|
| **A. forward 路径改成“主动终止”** | macOS≥26 时，在 `IsForwardExceptionRequest` 分支不做 restore/resume，直接 `PROCAbort(<exceptionType 对应信号>)`（或先落日志再 `abort()`） | +15 行 | 不再把异常转发给前一个 handler（调试器/第三方 crash reporter 收不到原生通知），但进程以正确信号终止、.ips 指向 SEH 线程 | 中（维护者会问“为什么在 PAL 里 abort”） |
| **B. 换端口/换时机** | 让 restore 用**内核在通知里交付的 thread port**，或在 `ReplyToNotification` 之前完成状态回写（见 F4） | +30~60 行 | 若假设成立，语义**完全不变** | 高（成立即“正确修复”） |
| **C. `EXCEPTION_STATE_IDENTITY` 重构** | 端口注册改用 `EXCEPTION_STATE_IDENTITY \| MACH_EXCEPTION_CODES`，reply 里带回状态，内核替我们写回线程 | 150~300 行 | 无（架构上最正确） | 最高，但周期以周计 |

> 注：`MachMessage` 已枚举 `EXCEPTION_RAISE_STATE_IDENTITY_64_MESSAGE_ID = 2407`，协议层有基础；但现有 handler 只实现 EXCEPTION_DEFAULT 语义，B/C 都不是“改一行”。

### 2.3 F3：反汇编里 flavor 17 是 `ARM_NEON_STATE64`，不是 `ARM_EXCEPTION_STATE64`

实测（本机 SDK `mach/arm/thread_status.h` + clang 打印 sizeof）：

| flavor | 名称 | sizeof | count |
|---|---|---|---|
| 6 | `ARM_THREAD_STATE64` | 272 | 68 (0x44) |
| **17** | **`ARM_NEON_STATE64`** | 528 | **132 (0x84)** |
| 15 | `ARM_DEBUG_STATE64` | 520 | 130 (0x82) |
| 7 | `ARM_EXCEPTION_STATE64` | 16 | 4 |

对应反汇编 `0x371fd0: mov w1,#6 / w3,#0x44`、`0x371fe8: mov w1,#0x11 / w3,#0x84`、`0x372000: mov w1,#0xf / w3,#0x82`——与源码 `thread_set_state(ARM_THREAD_STATE64 / ARM_NEON_STATE64 / ARM_DEBUG_STATE64)` 一一对应；`MachExceptionInfo` 的 `ThreadState` 在 +0x18、`FloatState` 在 +0x130、`DebugState` 在 +0x340，与 `add x2,x0,#0x18 / #0x130 / #0x340` 完全吻合。

**影响**：t1 文档里“flavor 17（ARM_EXCEPTION_STATE64）”需更正；写补丁时**不要只跳第一段 `thread_set_state`**——三连是同一个“还原现场”的原子动作，要么全跳要么全留。

### 2.4 F4（假设，待验）：为什么 hijack 自己的 `thread_set_state` 没死，`RestoreState` 却死了

这是 t1 没能解释、但对“选哪种补丁”很关键的不对称：

| 调用 | 目标 port 的来源 | 时机 | 结果 |
|---|---|---|---|
| `HijackFaultingThread`（:939） | **内核异常通知消息里带过来的** thread port | 收到 2405 之后、**尚未 reply** | **活着**（否则走不到 forward 分支） |
| `RestoreState`（:1335） | 故障线程自己 `mach_thread_self()`，经 `COPY_SEND` 投进 forward 消息（`machmessage.cpp:466`） | 另一条消息、**原通知早已 `ReplyToNotification(KERN_SUCCESS)`** | **EXC_GUARD 打死** |
| t1 探针 A/B/D | `mach_thread_self()` / `task_threads` 取到的 port | 无异常在飞 | **137** |

两个都说得通、且指向同一结论（“越界写状态”）的机制：
- **端口来源**：只有内核在异常通知里交付的 port 才允许写状态；
- **时间窗**：只允许在“异常未 reply”的窗口内写状态，reply 之后内核把该 thread port 视为已关闭。

**验证成本 ~15 min，零构建**：扩现有 `docs/diag/probe_mach.c`——收到一条真实异常通知后，对**消息里的 port** 调一次 `thread_get_state` + `thread_set_state`（内容不改），看是否 137。存活 → 假设成立，补丁走 B（语义零变化，最易上游）；137 → 只能走 A 或 C。

> 这条实验决定补丁是“+15 行 abort”还是“+50 行修端口”，而两者的上游接受度和风险完全不同。

---

## 3. 问题一：重建 + 替换 `libcoreclr.dylib` 是否可行

### 3.1 版本 / ABI 约束（硬约束，逐条）

| # | 约束 | 具体内容 | 违反后果 |
|---|---|---|---|
| 1 | **同 commit** | 必须用 tag `v11.0.0`（deae2e32），不能 main 或 11.0.x 其他 patch | coreclr 与 `System.Private.CoreLib` 通过 `RuntimeExport` 表名、托管对象布局（`Object`/`Exception`/`MethodTable`）、GC 接口强耦合；错版本表现为启动即 `TypeLoadException` / `EntryPointNotFoundException` / FailFast，而不是“慢慢出问题” |
| 2 | **程序集版本** | 本地构建产出的 `System.Private.CoreLib` 必须是 `11.0.0.0` | 版本串带 `-dev`/`-servicing` 后缀会同时踩运行时绑定与下面第 4 条 |
| 3 | **`libclrjit` 同源** | JIT 内嵌 `CORINFO_HELP` 编号与 `MethodDesc`/precode 布局 | 混用不同 commit 的 coreclr+jit = 随机 AV / 栈错乱 |
| 4 | **framework 版本目录** | app 的 `Ryujinx.runtimeconfig.json` 写死 `"version": "11.0.0"` + `"rollForward": "latestPatch"` | 本地构建若产出 `11.0.0-dev`，host 会认为“没有满足 11.0.0 的框架” → `0x8007000C`（阶段 0 踩过的错）。对策：`/p:VersionSuffix=`、`/p:OfficialBuildId=…` 固定成 11.0.0，或改 runtimeconfig |
| 5 | **`deps.json` / `.version` 自洽** | 整目录替换时用构建产物自带的 `Microsoft.NETCore.App.deps.json`；只换单 dylib 则保留原文件 | host 按 deps.json 生成 TPA，列出不存在的文件会静默缺程序集 |
| 6 | **构建配置** | 官方 ship 构建带 PGO/LTO、`OfficialBuildId`、EventPipe/诊断导出；本地 `-c Release` 默认没有 | 不致命，但**帧率/启动时间不可直接与官方包对比**；诊断类功能（`dotnet-trace` / `createdump`）行为可能不同 |
| 7 | **minOS** | 官方 `minos 14.0`；本地用 SDK 26.2 构建时 `CMAKE_OSX_DEPLOYMENT_TARGET` 由 repo 设定（应为 14.0） | 若被抬到 26.x，只能在本机 27.3 跑（单机自用无影响，分发有影响） |

**结论**：约束清晰且可满足，但**只有“同 tag + 成套替换”才安全**——直接推出 §3.3 的推荐做法。

### 3.2 构建可行性

| 步骤 | 命令（预期） | 现实评估 |
|---|---|---|
| 取源码 | `git clone --depth 1 -b v11.0.0 https://github.com/dotnet/runtime`（或 89 MB tarball，实测 14 s） | 无风险 |
| 装 Xcode | App Store / xip，约 10 GB；`sudo xcodebuild -license accept` | **唯一 P0 阻塞**；非交互环境可能需人工点一次 |
| 还原 | `./build.sh clr+libs -c Release -arch arm64`（首次触发 NuGet 还原） | 500 MB–1.5 GB 包；网络实测良好 |
| 编译 | 同上（coreclr native + libs + `System.Private.CoreLib`） | 见 §5.1 机时表 |
| 产物 | `artifacts/bin/coreclr/osx.arm64.Release/libcoreclr.dylib`（路径以实际布局为准） | 需首建核对 |

**未验证风险（诚实标注）**：
- `cmake 4.5.1` 对 repo 内某些旧子工程（外部依赖）可能触发 `cmake_minimum_required < 3.5` 的策略错误（约 0.3 概率，需 `-DCMAKE_POLICY_VERSION_MINIMUM=3.5` 之类兜底）；
- `python 3.15` 可能踩 `eng/` 脚本的 `distutils`/语法弃用（约 0.25 概率）；
- 只构建 `clr` subset 是否自足随版本而变，**计划里不依赖它**，一律按 `clr+libs`。

### 3.3 安装方式（三选一）

| 方案 | 做法 | 优点 | 缺点 | 建议 |
|---|---|---|---|---|
| **I. 只换 dylib** | 备份原 `libcoreclr.dylib` → 覆盖 → `codesign --force --sign -` 该 dylib → 重签 bundle | 改动面最小（5.4 MB），回滚一条 `cp` | 与官方 `libclrjit`/EventPipe 混搭；本地构建若缺导出符号，诊断路径可能在首次使用时才炸 | **PoC 阶段用这个**（配合字节补丁，§5 P1） |
| **II. 整目录替换 shared framework** | 用构建产物整个 `11.0.0/` 目录替换 | ABI 自洽，最干净 | 体积/性能与官方包不同；需校验 `deps.json` | **产品阶段推荐** |
| **III. 换官方 runtime pack** | `Microsoft.NETCore.App.Runtime.osx-arm64` 本地打包后由 `scripts/build-native-app.sh` 注入 | 与现有打包脚本天然契合（脚本已有“注入私有 runtime”这一步） | 需先把产物打成 pack 布局 | 工程化后的目标形态 |

安装/回滚要点：
- app 是 adhoc + 无 quarantine，替换**不触发 Gatekeeper**，也不会重置 TCC（无摄像头/麦克风依赖）；
- bundle 有 378 个 sealed 文件，**替换后 `codesign --verify --deep --strict` 必然失败**，必须重签；
- 现有 `scripts/build-native-app.sh` step 4 已做 `codesign --force --deep --sign - --timestamp=none --entitlements <plist>`，可直接复用（**必须带 entitlements**，否则 `com.apple.security.hypervisor` 丢失 → AppleHv 直接 Denied）。

### 3.4 签名注意事项（易踩）

1. **先内后外**：先签 `libcoreclr.dylib`（及任何被改动的嵌套 dylib），再签 bundle；`--deep` 能用但已被 Apple 标记为不推荐。
2. **entitlements 必须显式带**：`--entitlements` 指向含 8 项的 plist（脚本里是内联生成）。
3. **不要 strip/改 UUID**：本地构建 UUID 与官方不同是正常的；`disable-library-validation` 让 AMFI 不看 team id。
4. **验证三件套**：`lipo -info`（arm64）、`codesign --verify --deep --strict`（exit 0）、实际启动进游戏。
5. **保留官方原件**：`cp libcoreclr.dylib libcoreclr.dylib.msft-11.0.0.bak`，回滚 = 覆盖 + 重签（1 分钟）。

---

## 4. 问题二：与 interposer hook 方案的取舍

### 4.1 interposer 能做什么、不能做什么

| 能力 | 可行性 | 说明 |
|---|---|---|
| 拦截 `thread_set_state` 并**记录**调用点/flavor/port | ✅ 容易 | 符号从 libSystem 导入（`nm -u` 可见 `_thread_set_state`），`__DATA,__interpose` 即可；app 已带 `allow-dyld-environment-variables` + `disable-library-validation`，SIP 已关，注入无障碍 |
| 拦截后**精确过滤到 RestoreState 一个调用点** | ✅ 可行但脆 | `MachExceptionInfo::RestoreState` **未导出**（`nm -gU` 无），只能按 `__builtin_return_address(0)` 落在 `0x371f9c..0x372100`（本 build 固定偏移）或按 prologue 特征扫描（`fc6fbda9 f44f01a9 fd7b02a9`） |
| no-op 掉 `thread_set_state` 来“修好”崩溃 | ❌ **不行** | 见 §2.2：restore 是承重的，no-op = 挂死 |
| 拦截 `mach_msg`/`mach_msg_overwrite`，`msgh_id==2`（forward 请求）时落盘 `MachExceptionInfo` 再 `abort()` | ✅ **这才是正确用法** | ① 打印 exception type + subcodes（含 fault 地址）；② 用“abort 替代 forward”近似补丁 A 的行为，**零构建**验证 §2.2 结论 |

### 4.2 取舍对照

| 维度 | patched coreclr（同 tag 重建） | interposer hook |
|---|---|---|
| 首次见效时间 | 1.8–3.2 h 构建 + 0.5–1 h Xcode（合计 1.5–2 天含调试） | **30–60 min**（clang 已在，不需要 Xcode） |
| 单次迭代成本 | 增量编译 1–3 min；全量 0.5–1 h | 改代码 ~10 s + 重启 app |
| 能否修好（不挂死） | ✅ 可以（A/B/C 任一变体） | ❌ 不能（no-op 会挂）；只能取证/近似验证 |
| 语义正确性 | 可与源码一致 | 只能近似；按调用点/偏移过滤，换版本即失效 |
| 版本耦合 | 锁 `11.0.0`；换运行时需重编 | 锁 build UUID；**每次 runtime 更新都要重算偏移**（更脆） |
| 运行时开销 | 0（原生代码） | 每次 `thread_set_state` 一次 trampoline（可忽略） |
| 发布形态 | 可做成“自带 runtime 的 app”（现状架构已支持） | 必须靠 `DYLD_INSERT_LIBRARIES` 注入——Ryujinx 上游**不可能**接受 |
| 可上游性 | **可以**：PR 到 `dotnet/runtime`（影响所有 macOS 26/27 上的 .NET 应用） | **不可以**：既不能进 dotnet/runtime，也不该进 Ryujinx |
| 取证价值 | 低（要先建起来才能看） | **极高**：一次拿到触发 forward 的真实异常类型/地址 |
| 失败模式 | 构建失败（工具链）；补丁语义错（挂死/丢崩溃报告） | 偏移对不上（静默不生效）；注入被拒（本机不会）；**误伤其它 `thread_set_state` 调用点** |

### 4.3 上游可行性（两条线，别混）

| 目标仓库 | 提案内容 | 接受度评估 |
|---|---|---|
| `dotnet/runtime` | macOS ≥ 26 上 `thread_set_state` 受限时的 forward 路径处理 | **中（0.5）**。有利：影响面大、有明确 .ips + 40 行 C 探针可复现、`PAL_MachExceptionMode=7` 的实验正好证明“不能简单关掉 mach 异常”（维护者要的证据）。不利：GitHub 上**目前 0 条相关 issue**（`repo:dotnet/runtime EXC_GUARD` 仅 2 条无关），我们是最早发现者需自证；版本门控（`sysctlbyname("kern.osproductversion")`）在 PAL 里不好看，维护者更可能要求 B 或 C |
| Ryujinx（Ryubing） | 不提 runtime 补丁；只提“macOS 27 兼容性说明/打包脚本” | 与 t8 无关，但提醒：**别把 interposer 塞进 Ryujinx 的 PR**——那是把运行时 bug 的锅甩给模拟器 |

---

## 5. 最小 PoC 计划（先便宜后昂贵，含机时）

> 原则：每一步都能**独立否决**后面更贵的一步。任一步失败就止损，不要硬推到重建。

| 阶段 | 目标 | 动作 | 判据（pass） | 机时（估） | 需要构建？ |
|---|---|---|---|---|---|
| **P0a** | 拿到“谁触发 forward” | launcher 临时加 `PAL_MachExceptionMode=7`（`RYUJINX_MACH_EXCEPTIONS` 那套已就绪，改一行），进游戏复现 | 产生一份**带真实 fault 地址/PC/线程栈**的 .ips（而不是全线程正常的 EXC_GUARD） | 0.2 h | 否 |
| **P0b** | 判定 F4（端口 vs 时机） | 扩 `probe_mach.c`：收到真实通知后对**消息里的 thread port** 做 get+set | 存活 → 补丁走 B；137 → 走 A/C | 0.3 h | 否（clang 现成） |
| **P1** | 验证“改这一处就不崩” | **文件级字节补丁**：`nm` 定位 `0x371f9c`（符号已在符号表，`__TEXT` fileoff=0）→ `fc6fbda9` 改成 `c0035fd6`（`ret`）→ 重签 dylib → 重签 bundle → 跑 | 该路径不再产生 EXC_GUARD；**同时观察是否变成“卡死”**（预期会，这正是 F2 的现场验证） | 0.5 h | **否**（只改字节 + 签名） |
| **P2** | 近似验证“abort 替代 forward” | interposer：拦 `mach_msg`，`msgh_id==2` 时 dump `MachExceptionInfo` 后 `abort()` | 进程以可读异常文本 + 真实信号退出（而不是静默/挂死） | 0.75 h | 否 |
| **P3** | 真补丁 | 按 P0b/P2 结论写 A/B/C 变体；`clr+libs -c Release -arch arm64` 同 tag 构建 | 产物 ABI 自洽；`System.Private.CoreLib = 11.0.0.0` | 见 §5.1 | 是 |
| **P4** | 整目录替换 + 签名 + 实测 | 方案 II/III 安装；`codesign --verify --deep --strict`；进游戏 30 min；比对 .ips 与帧率 | 30 min 无新 .ips；帧率不低于当前软件路径基线 | 1.5 h | 否（用 P3 产物） |
| **P5**（可选） | 上游 PR | 分支 + 最小复现 + 说明（引用 `PAL_MachExceptionMode=7` 实验作为“不能关 mach 异常”的证据） | MR 提交、CI 通过 | 4–6 h（含文档） | 否 |

### 5.1 P3 机时分解（估算，假设 10 核 M1 Pro、`-j10`）

| 项 | 估时 | 说明 |
|---|---|---|
| 装 Xcode + 授权 | 0.5–1.0 h | 10 GB 下载为主；`xcodebuild -license accept` 可能需人工 |
| 取源码 + NuGet 还原 | 0.3–0.5 h | 89 MB 源码实测 14 s；包 0.5–1.5 GB |
| coreclr native 编译 | 0.5–1.0 h | 首次全量，含 CMake configure |
| libs + `System.Private.CoreLib` | 0.2–0.4 h | — |
| 打包 + 替换 + 签名 | 0.3 h | 复用 `build-native-app.sh` |
| **合计（首次）** | **1.8–3.2 h 墙钟 / 约 1.0–1.5 h CPU** | 磁盘峰值约 12–15 GB |
| 增量（只改一个 .cpp） | 1–3 min | 后续迭代极便宜 |

### 5.2 总机时（按推荐路径 P0a → P0b → P1 → P2 → 决策）

- **决策前投入：约 1.75 h**（P0a 0.2 + P0b 0.3 + P1 0.5 + P2 0.75），**零构建、零 Xcode**；
- 若 P1/P2 证明“改这一处即可”，再投 **1.8–3.2 h** 做 P3/P4，总计 **≤ 5 h** 就能拿到“可玩 + 有实证”的结论；
- 若不先做 P0/P1 直接上 P3，最坏情况是**花 3 h 建完才发现补丁方向错（挂死/丢崩溃报告）**——正是 §2.2 要避免的。

---

## 6. 建议

1. **短期**：把 `scripts/lib/launcher.c:153-156` 那两行 `EnableMachExceptions` 注入**标为无效并注明原因**（避免后人误以为“已经关了 mach 异常”）。它不产生任何效果，却会误导排查方向（t1 §8 就吃了这个亏）。
2. **取证**：立刻用 `PAL_MachExceptionMode=7`（P0a）把不可见的 EXC_GUARD 换成可读崩溃——当前**性价比最高的一步**，5 分钟起步。
3. **补丁方向**：以 P0b 结论为准——存活走 B（改端口/时机，语义零变化，最易上游），否则走 A（+15 行 abort，可接受），而不是 t1 的“直接 return”。
4. **不要**把 interposer 当产品；它只用于取证与近似验证（P2）。
5. **构建只在 P1/P2 通过后进行**；构建本身没有技术障碍，障碍是 Xcode 与“同 tag”纪律。
6. 若目标是“给社区一个可复用的修复”：**PR 提到 `dotnet/runtime`，不是 Ryujinx**；Ryujinx 侧只提“macOS 27 兼容性说明 + 打包脚本改进”。

---

## 7. 证据清单（本次全部实测，未构建）

| 证据 | 命令/来源 |
|---|---|
| 运行时版本/commit | `cat shared/Microsoft.NETCore.App/11.0.0/.version`；`dotnet --info` |
| `RestoreState` 定位 | `nm libcoreclr.dylib \| grep RestoreState` → `0000000000371f9c t __ZN17MachExceptionInfo12RestoreStateEj`；`otool -l` 显示 `__TEXT vmaddr=0 fileoff=0`；`xxd -s 0x371f9c` → `fc6f bda9 …` |
| 三连 `thread_set_state` 的 flavor/count | `docs/diag/evidence/coreclr-static-analysis.txt` + 本机 SDK 头文件 + clang sizeof 实测（68/132/130，flavor 6/17/15） |
| 唯一调用点 / forward 分支 | 全树 grep v11.0.0 源码：`machexception.cpp:1212`（唯一调用）、`:435`（发送 forward）、`:939`（hijack 改 PC） |
| 假 knob | 全树 grep：`clrconfigvalues.h` 无 mach 项；`EnableMachExceptions` 仅函数名/日志；二进制字符串簇与 `SEHExceptionThread` 相邻（0x3e6352） |
| 真 knob 行为 | `PAL_MachExceptionMode` 源码（machexception.cpp:54、124-210）+ 运行期实测 134/134/134/139 |
| 签名基线 | `codesign -dvvv`（Microsoft Developer ID / adhoc bundle / 378 sealed）+ `codesign --verify --deep --strict` exit 0 |
| 上游锚点 | GitHub API：`tags/v11.0.0` = deae2e32…；`commits/297acf930f` = 404 |
| 工具链 | `xcodebuild -version`（报错）、`cmake --version` 4.5.1、`ninja` 1.13.2、`python3` 3.15.2、`pkg-config` 3.0.11、`brew list --versions icu4c@79 krb5 openssl@3` |
| 构建要求 | `docs/workflow/requirements/macos-requirements.md` @ v11.0.0；`src/coreclr/CMakeLists.txt` 第 1 行 `cmake_minimum_required(VERSION 3.26)` |
| 源码获取 | `codeload.github.com/dotnet/runtime/tar.gz/refs/tags/v11.0.0` = 89 MB / 14 s |
