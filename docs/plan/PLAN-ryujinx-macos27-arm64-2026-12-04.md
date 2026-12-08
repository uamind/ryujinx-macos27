# PLAN — Ryujinx 在 macOS 27.3 / Apple Silicon 上可用化

- 文档日期：2026-12-04
- 目标机器：MacBookPro18,1（M1 Pro）· macOS 27.3（26C5035r）· SIP disabled
- 一句话结论：**当前不可用。** 现有 /Applications/Ryujinx.app 能启动、能进游戏，但数分钟内必被 EXC_GUARD 静默杀死，拿不到托管异常文本；这是 .NET 运行时层问题，不是配置问题。

---

## 1. 现状（全部为实测事实）

| # | 层次 | 现象 | 证据 |
|---|---|---|---|
| 1 | 官方 arm64 二进制 | 起不来 | 1.3.3(.NET 9.0.9) / 1.4.0(.NET 10.0.15) / canary 1.4.4 纯 arm64 包，全部 Failed to create CoreCLR, HRESULT: 0x8007000C；框架依赖方式同样失败 |
| 2 | 运行时可用性 | 只有 .NET 11 能用 | SDK 11.0.100 自建 self-contained 单文件 arm64 app 正常；~/.dotnet10 里的 10.0.15 跑任何 app 都 0x8007000C |
| 3 | 托管层 | 能跑 | .NET 11 宿主 + 官方 1.4.0 托管程序集：窗口、游戏库、MoltenVK 交换链(1280x690)、AudioRenderer、HID、PlayReport 均正常，游戏可进入 |
| 4 | 崩溃签名 | 静默被杀 | EXC_GUARD / GUARD_TYPE_MACH_PORT：THREAD_SET_STATE on mach port 6 (guarded)，崩在 SEHExceptionThread -> MachExceptionInfo::RestoreState。21:22 / 21:25 / 21:27 / 21:34 四次同签名 |
| 5 | 唯一一次真实异常 | hypervisor 拒绝 | 精简 entitlements 那次：System.Exception: Unexpected result "Denied" @ Ryujinx.Cpu.AppleHv.HvVm.CreateAddressSpace（hv_vm_map） |
| 6 | 已修复 | Vulkan 加载 | MoltenVK 裸名 dlopen 在 cwd=/ 时解析失败 -> 启动器注入 DYLD_FALLBACK_LIBRARY_PATH；同时删掉重复 MoltenVK（避免重复 ObjC 类） |
| 7 | 未生效 | 关不掉 SEH 接管 | DOTNET_/COMPlus_EnableMachExceptions=0 已注入进程环境，但 21:29 那次仍以 EXC_GUARD 结束且无异常文本 |

---

## 2. 为什么还不能用（三层问题，必须逐层解）

1. **运行时层**：官方 arm64 构建依赖的 .NET 9/10 在这台机器上无法创建 CoreCLR，只能自建宿主（.NET 11）。这是非官方支持路径，任何不兼容都要自己扛。
2. **可观测性层**：.NET 11 在 macOS 27.3 上接管 Mach 异常端口，底层异常一律变成 EXC_GUARD 硬杀，连异常类型和消息都不打印，导致无法定位真凶、无法定点修复。
3. **根因层**：已知一次是 hypervisor Denied，其余数次未能取证。拿到栈之前谈稳定没有依据。

---

## 3. 路线（含取舍，按性价比排序）

| 路线 | 内容 | 工作量 | 预期 | 风险 |
|---|---|---|---|---|
| **A. 关 hypervisor 走软件 JIT** | use_hypervisor=false（ARMeilleure 软件执行） | 0.5h | 立刻可玩；CPU 模拟变慢 | 可能慢到不可接受；底层异常源(hv)消失但仍可能被 EXC_GUARD 打 |
| **B. 用 .NET 11 从源码重建** | 源码以 net11.0 目标发布 osx-arm64，按官方结构打包，去掉 launcher hack | 0.5-1 天 | 消除 TFM/运行时错配，hypervisor 与异常处理走同一套代码 | 需 Xcode + NuGet 还原；跨 TFM 可能有编译错误 |
| **C. 打补丁 + 提 PR（上游可复用）** | C1 MoltenVK 改显式绝对路径；C2 全局异常落盘 + 渲染线程异常不直接 abort + hypervisor 失败自动回退软件 | 1-2 天（含评审） | 一次解决可观测性与回退，社区受益 | 上游接受度未知 |
| **D. 应急：Rosetta x86_64** | 已验证可用（裁剪架构 + 重签） | 已完成 | 能玩但卡，用户已明确不接受 | 仅作对照/应急 |

推荐顺序：**A（先能玩）-> C1/C2（本周闭环并回馈上游）-> B（长期本地构建，摆脱 hack）**。

---

## 4. 分阶段计划（含验收与回滚）

### 阶段 0 · 立刻可玩（0.5h）— 路线 A
- 动作：Config.json 置 use_hypervisor: false，保留 MoltenVK dyld 修复与完整 entitlements。
- 验收：
  - 进游戏连续 20 分钟；`ls -lat ~/Library/Logs/DiagnosticReports/Retired/*.ips | head -1` 时间戳不再更新；
  - 记录帧率，判断能否长期接受。
- 回滚：use_hypervisor: true。

### 阶段 1 · 可观测性（1h）
- DOTNET_EnableMachExceptions=0 实测不生效，换取证手段：
  - 启动器注入 DOTNET_DbgEnableMiniDump=1、DOTNET_DbgMiniDumpType=2、DOTNET_DbgMiniDumpName=/tmp/ryu.dmp；
  - 崩溃后用 lldb 提取托管异常类型、消息与 Ryujinx 源码行号。
- 验收：能复现一次崩溃并导出异常类型 + 消息 + 源码行号。
- 回滚：删除注入的环境变量。

### 阶段 2 · 源码重建（0.5-1 天）— 路线 B
- 动作：clone https://git.ryujinx.app/projects/Ryubing/Ryujinx；以 net11.0 目标执行 dotnet publish -r osx-arm64 -p:PublishSingleFile=true --self-contained；按官方 .app 结构组装（Frameworks / Resources / Info.plist），adhoc 签名。
- 验收：lipo -info 显示 arm64（不再依赖 dyld 回退）；codesign --verify --deep --strict 通过；进游戏 30 分钟无新 .ips。
- 回滚：恢复 ~/Downloads/ryujinx-1.4.0-macos_universal.app.tar.gz 与现有 launcher（备份 /tmp/RyuNew）。

### 阶段 3 · 上游 PR（1-2 天）— 路线 C
- 分支：fix/ryujinx-macos27-arm64-native
- 提交（一功能一提交）：
  1. fix(vulkan): 显式路径加载 MoltenVK，避免裸名 dlopen 在 LaunchServices 下失败
  2. fix(app): 全局未处理异常落盘；hypervisor 初始化失败回退软件执行
  3. docs: macOS 27 arm64 兼容性说明与复现步骤
- MR：只推分支 + 开 MR，不合并、不代用凭据；CI 通过后请 owner 评审（遵守贡献规范）。

---

## 5. 应急与对照基线

- Rosetta 版：能玩、卡，作为能不能跑的对照（备份 /tmp/universal-backup.app，安装包在 ~/Downloads）。
- 一键裁剪脚本：~/.local/bin/ryujinx-force-rosetta（幂等）。
- 官方包：~/Downloads/ryujinx-1.4.0-macos_universal.app.tar.gz（73M）、ryujinx-canary-1.4.4-macos_arm64.app.tar.gz（43M）。

---

## 6. 待确认（影响路线选择）

1. macOS 27 的 mach port guard 是否只影响 .NET 11；若同样影响 .NET 10，则 B 路线无解，只能等运行时修复。
2. hypervisor 在 adhoc 签名下的真实条件：get-task-allow 是否必需（精简版实测 Denied，完整版未见报错但未单独验证）。
3. use_hypervisor=false 下 Mario Kart 实际帧率是否可接受（决定 A 是临时还是长期方案）。
4. EXC_GUARD 的底层异常源除 hypervisor 外是否还有 GPU/MoltenVK 侧故障（需阶段 1 的栈）。

---

## 7. 交付物清单

| 文件 | 说明 |
|---|---|
| /Applications/Ryujinx.app | 1.4.0 托管层 + 内置 .NET 11 + 自写启动器（arm64 原生） |
| /tmp/launcher6.c | 启动器源码（dyld 回退、日志重定向、运行时变量） |
| /tmp/universal-backup.app | 官方 universal 原包 |
| ~/Downloads/*.tar.gz | 官方 1.4.0 universal / canary 1.4.4 arm64 |
| ~/.local/bin/ryujinx-force-rosetta | Rosetta 版裁剪+重签脚本 |
| ~/Library/Logs/Ryujinx/ | Ryujinx 自带日志（诊断依据） |

---

## 8. 修订 v2（2026-12-05，依据 t1 取证结论）

**根因改写：** 静默崩溃与 hypervisor / GPU 无因果。macOS 27.3 内核对 `thread_set_state` 做了单点硬化：普通进程对任意 thread port 调用即触发 `EXC_GUARD / GUARD_TYPE_MACH_PORT / THREAD_SET_STATE` 并被 SIGKILL。coreclr 的 `MachExceptionInfo::RestoreState` 连续 3 次调用它，所以托管层还没拿到异常，进程已经死了 —— 这就是「无异常文本」的机械原因。40 行 C 探针（不碰 hv、不加载 MoltenVK）可 100% 复现。

**关键纠正：** 崩溃里的 `port 6` 是线程状态 flavor（`ARM_THREAD_STATE64 = 6`），不是端口号；探针实测端口 259/7939 仍报 `target=0x6`。

**被推翻的原假设：**

| 原假设 | 实际 | 影响 |
|---|---|---|
| 阶段 1 用 `DbgEnableMiniDump` + lldb 取栈 | 本机仅 CommandLineTools，lldb `target create` 自身 SIGILL（无 debugserver） | 该取证路径不可用，改 interposer 插桩 |
| 路线 A（关 hypervisor）能解 | 只去掉一个故障源，EXC_GUARD 与 hv 无关 | A 降级为对照实验 |
| 路线 B（.NET 11 重建 Ryujinx）能解 | 崩溃点在 coreclr 而非 Ryujinx；重建只消除 TFM 错配 | B 需改成「重建/替换 libcoreclr」 |
| `EnableMachExceptions=0` 可绕过 | 实测无效（仍死在 SEHExceptionThread） | 只能 hook 或改运行时 |

**新增路线：**

| 路线 | 内容 | 成本 | 说明 |
|---|---|---|---|
| **E. interposer 规避** | DYLD hook `thread_set_state`，记录调用者后对守卫场景返回 `KERN_SUCCESS`；同时 hook `mach_msg` 抓触发 forward 的真实异常 | 半天 | 最快验证「绕过能否活」，属伪成功，需写清失败模式 |
| **F. patched coreclr** | 用 dotnet/runtime 构建只改 `RestoreState`（macOS>=26 直接 return，或改 `EXCEPTION_STATE_IDENTITY`）的 `libcoreclr.dylib` | 1-2 天 | 本地最正统的根治；ABI/签名需验证 |
| **G. 上游** | 把 F 的改法提 dotnet/runtime issue/PR | 1 天 | 真正解决 macOS 27 上所有 .NET 应用 |

**新增任务：** t7 interposer 规避原型 + 触发源取证（diagnostician）；t8 patched coreclr 可行性评估；t5 评审依赖已扩到 t7/t8。

**修订后推荐顺序：** E 先验证绕过可行性 → F 做正统修复 → G 回馈上游；A 作对照，B 保留为干净基线构建。

---

## 9. 附：CommunityToolkit.Mvvm 裁剪缺陷（2026-12-05 确认，独立于主线）

官方 macOS 载荷内嵌的 `CommunityToolkit.Mvvm.dll` 被 ILLink 裁剪过：`ObservableObject` 仍声明 `INotifyPropertyChanging`，但 `PropertyChanging` 事件访问器被删。CLR 在**加载任何派生类型**时做接口映射校验即抛 `TypeLoadException`（10 行 Reflection.Emit 复现，报错点名的是空子类），与 Ryujinx 的 `BaseModel` 无关。

- 证据：33,280B vs NuGet 146,760B；18 vs 112 TypeDef；sha256 `db457d75…` vs `19b2144f…`；该 DLL 的 TFM 仍是 v8.0 但引用被改写成 CoreLib 10.0.0.0（发布期 ILLink 重写痕迹）；canary 1.4.4 同一份。
- 现状规避：打包脚本已固定替换为 NuGet 8.4.2 net8.0，并在自检中断言事件存在。
- 上游材料：`docs/pr/TOOLKIT-2026-12-05.md`（最小复现、证据表、修复建议 A/B/C、可直贴的英文 issue 模板）。
- 注意：仅打开 `MvvmToolkitEnableINotifyPropertyChangingSupport` 而不保留相关成员**不能**修复。

---

## 10. t10 结论（2026-12-05，字节补丁链路验证）

- **链路可行**：`--apply`（libcoreclr 0x371f9c: `fc6fbda9` → `c0035fd6`）→ 整包 adhoc 重签（378 sealed、8 项 entitlements 全保留）→ 安装到 `/tmp/t10` → `codesign --verify --deep --strict` 通过 → 实际启动成功（splash / 系统信息 / 应用库扫描 / `Up to date`），13s 后主动 SIGKILL；期间无 EXC_GUARD、无新 `.ips`、无 RenderTimer-6661。
- **ret = 挂死，已实证（置信度 0.90→0.99）**：同一个 5 行 C# repro 对比，原版 exit 137 + 内核 `EXC_GUARD … target=0x6`（与 Ryujinx 四份 .ips 逐帧一致）；补丁版不再被杀，`sample` 963/963 命中 `PAL_DispatchException+136 → cthread_yield/swtch_pri`，SEH 线程已回到 `MachMessage::Receive` 阻塞。**补丁①（直接 return）不可作为修复。**
- **回滚判据**：adhoc 重签后 sha256 必变（`a639c9e7…` → `14a6e29f…`），判断回滚成功要看「字节回到 `fc6fbda9` + codesign valid」；要逐字节原件需 `--revert --full` 或从官方包重取。

### 两个下游必须处理的新发现

1. **出厂 launcher 落后于源码**：`strings Contents/MacOS/Ryujinx` 不含 `RYUJINX_CONSOLE_LOG` / `RYUJINX_MACH_EXCEPTIONS` / `EnableMachExceptions`，而 `scripts/lib/launcher.c` 已有。含义：t8 所说「launcher 注入假 knob」只对源码成立；当前 bundle 既没有 console-log 覆盖也没有 mach-exceptions 逃生口。下一版 `build-native-app.sh` 应删掉两个假 knob（`DOTNET_/COMPlus_EnableMachExceptions`），改编入 `PAL_MachExceptionMode` 取证开关。
2. **临时 HOME 不隔离 Config.json**：macOS 走 `NSHomeDirectory()`，日志首行仍是真实用户路径；本次启动重写了 `Config.json`（mtime 变化，内容与 09:43 备份 diff 仅 `use_hypervisor:false`）。要彻底隔离需 `sandbox-exec deny-write` 或临时替换目录。

---

## 11. t12 结论（2026-12-05，coreclr 补丁落地）

**t8 对 B 的字面两读都被推翻：** ①「换端口」是 no-op —— 通知里的 thread port 与 `mach_thread_self()` 在同一 task 空间是同一个 port 名，guard 不按 right 判定；②「reply 之前写状态」不可达 —— 线程要等 reply 才恢复运行，不 reply 就发不出 forward。

**B 的真实形态（150 行 / 7 hunk）**：让故障线程自己重新落回「被内核异常挂起」的状态，再在那一格写状态 —— forward 消息 + ack 握手 → 故障线程执行 `RestoreCompleteContext`（arm64 上是 `UDF #0`）→ SEH 线程在 feList 命中分支识别该 PC，用 `CONTEXT_SetThreadContextOnPort` 写回原 CONTEXT（仍挂起 → 合法）→ reply `KERN_SUCCESS` 并保留 feList 条目 → 重新 fault → 命中 → 无 saved handler（t7：`prev[0]=0`）→ `KERN_FAILURE` → 内核默认动作。终态与原实现同段代码，且**没有动通知路径上那两处合法的 `thread_set_state`**。

**A（对照，79 行 / 3 hunk）**：forward 分支直接 `PROCAbort`（按 Mach 类型映射 SIGSEGV/SIGILL/SIGFPE/SIGTRAP/SIGABRT）。语义有损（不再 re-raise），但最小、可立即止血。

**校验程度**：`git apply --check` 与 `patch -p1 --dry-run` 双通道通过；补丁后文件 clang-format 解析 exit 0、括号配平。**未编译**（本机无 Xcode）。

**装好 Xcode 后的 30 秒判定**：用 t10 的 5 行 repro —— 原版 137/EXC_GUARD；B 与 A 都应 139/SIGSEGV，但 **B 的 `.ips` 触发线程是故障线程（`_platform_strlen`），A 的是 SEH 线程（`PROCAbort`）**，一眼可辨。

**C 不选的理由**：6 层改动、200–300 行，且修不了 `msgh_id==1` 的 set-thread 路径（那条也调 `thread_set_state`）。

---

## 12. t5 评审结论与遗留处理（2026-12-05）

**结论：pass**（评审对象 t1–t4 + t18 稳定性补充）。评审只判「声称是否被证据支撑」，九项全过；六条遗留均不阻断。

| # | 遗留 | 处理 |
|---|---|---|
| F1 | 阶段 0 的验收写法已过期（只关 hypervisor 的官方载荷仍 17–23s 必崩，20 分钟数据来自 t18 的重建版） | 采纳：阶段 0 判不成立；20 分钟证据指向 t18（重建版、未用 PAL knob） |
| F2 | t4 的 52–55 FPS 是 mode=7 下约 84s 短跑，稳定性依据应指向 t18 | 采纳：`ROUTE-B-source-build.md` 已加交叉引用（由 owner 补） |
| **F3** | 称 `/Applications` 是 12-04 旧包（launcher 无 `RYUJINX_*`） | **实为误判，撤回**：实测 `/Applications/Ryujinx.app` 175M、`codesign --deep --strict` 通过、`PAL_MachExceptionMode` 命中 1，与 `build/t4/app` 同尺寸；它是 t4 用官方 `create_app_bundle.sh` 组装的**自包含重建版**，本来就不使用 `scripts/lib/launcher.c`，因此不含 `RYUJINX_*` 属正常 |
| F4 | 三次「干净退出」（25s/53s/913s）原因未定，20 分钟靠「启动 6s 后让出前台」回避 | 保留待办：与「30 分钟没跑满」相关，需在有 UI 自动化权限时抓 WindowServer 事件序列 |
| F5 | 同一 run3 时长两处不一致（17 分钟 vs CSV ≥21 分 36 秒） | 已修：`phase0-playability.md` 统一为「CSV 采样 ≥21 分 36 秒；目视 17 分钟为最后一次确认时间」 |
| F6 | `phase0-playability.md` 仍写「B 语义零变化」 | 已修：改为「可观测语义等价 + 新增分支清单」 |

**F3 的教训**：验「装的哪份」要看 `CFBundleVersion` / 尺寸 / 来源脚本，不能只看 `strings` 里有没有自家 launcher 的变量名——官方脚本组装的包天然没有它们。
