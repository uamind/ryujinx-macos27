# 验证 — 文件级字节补丁 + 整包重签 + 安装链路（P1，零 Xcode / 零构建）

- 验证日期：2026-12-05 10:12–10:24（Asia/Shanghai）
- 任务：t10（P1）— 在 `libcoreclr.dylib` 的 `MachExceptionInfo::RestoreState` 入口写 `ret`，验证「补丁 → 整包重签 → 安装 → 启动」链路，并现场确认预期行为是**挂死**而非 EXC_GUARD
- 产物：`scripts/lib/patch-coreclr.sh`、本文件、`reports/runtime/evidence/byte-patch/`
- 约束遵守：**未构建 coreclr**；**未打断正在运行的游戏**（pid 46373 全程存活）；`/Applications` 未被改写；安装/启动都在 `/tmp/t10/Applications` 副本上完成。唯一一次落到用户目录的写入是 Ryujinx 自己重写 `Config.json`（内容无差异），已记录在 §6.4

---

## 0. 结论

| # | 结论 | 证据 |
|---|---|---|
| 1 | **链路可行**：4 字节补丁 → 嵌套 dylib 重签 → 整包重签（378 sealed）→ `codesign --verify --deep --strict` 通过 → 补丁后的 coreclr **确实被加载并执行**（不是签名/加载失败） | §3、§4、§5 |
| 2 | **预期行为确认**：补丁后的进程**不再被 EXC_GUARD 杀死**，而是卡在 `PAL_DispatchException` 的 `while (TRUE) sched_yield()` 里空转（963/963 采样命中 `cthread_yield`），SEH 线程已处理完 forward 请求、回到 `MachMessage::Receive` 阻塞 | §5.2 sample |
| 3 | **t8 的 F2 判定被现场证实**：`RestoreState` 是承重的——跳过它不会“修好”，只会把“静默崩溃”换成“静默挂死”。**该补丁不可作为产品方案**，只能作为补丁点验证 | §5.3 |
| 4 | **副产品（价值最高）**：找到 **5 行 C#** 的确定性复现——P/Invoke 到原生代码后解引用空指针，就能在**不启动 Ryujinx、不碰 hypervisor、不碰 MoltenVK** 的情况下 100% 复现 `EXC_GUARD / THREAD_SET_STATE`，且 .ips 栈与 Ryujinx 崩溃**逐帧一致** | §2 |
| 5 | **安装 + 启动也验证过了**（不碰 `/Applications`）：装到 `/tmp/t10/Applications/Ryujinx.app`、打补丁、整包重签、`codesign --verify` 通过，然后**实际启动**——UI 完成 splash / 系统信息 / 应用库扫描 / 更新检查，13 秒后由我们 SIGKILL 结束；期间**无 EXC_GUARD、无新 .ips、无 RenderTimer-6661** | §6.1、§6.2 |

---

## 1. 环境与基线

| 项 | 值 |
|---|---|
| 目标 bundle | `/Applications/Ryujinx.app`（206 MB，adhoc，378 sealed files） |
| 私有运行时 | `Contents/Resources/dotnet/shared/Microsoft.NETCore.App/11.0.0` |
| 目标文件 | `libcoreclr.dylib`（5,451,056 B，UUID `CA039466-FDB0-358D-A4B1-3A0472B0127C`） |
| 补丁偏移 | `0x371f9c`（`__TEXT` vmaddr=0 / fileoff=0，故虚址即文件偏移） |
| 运行中的游戏 | pid 46373 `Contents/Resources/dotnet/dotnet`，全程未中断 |
| 副本 | `/tmp/p1patch/Ryujinx-patched.app`（`ditto` 自 /Applications，逐字节同源） |

---

## 2. 副产品：5 行 C# 确定性复现 EXC_GUARD（family 乙）

### 2.1 触发条件（源码依据）

`PAL_DispatchException` 无条件在 `PAL_DispatchExceptionInner` 返回后发送 forward 请求；而 `PAL_DispatchExceptionInner` 只在 **`SEHProcessException` 返回 FALSE** 时正常返回。返回 FALSE 的条件之一：故障发生在**原生代码**（PC 不在托管/JIT 区间，`g_safeExceptionCheckFunction` 为假），且该线程的 `CatchHardwareExceptionHolder` 处于关闭状态——正是 **P/Invoke 进入原生库后发生故障**的场景。

因此：**任何在 P/Invoke 里解引用空指针的 .NET 程序，在 macOS 27 + CoreCLR 11.0.0 上都会被 EXC_GUARD 直接杀死。** 这与 Ryujinx 无关，是运行时 bug 的通用形态。

### 2.2 最小复现程序（`/tmp/p1patch/repro2`）

```csharp
using System.Runtime.InteropServices;

static class Program
{
    [DllImport("libSystem.B.dylib", EntryPoint = "strlen", ExactSpelling = true)]
    private static extern nuint NativeStrLen(nint p);

    private static int Main(string[] args)
    {
        Console.WriteLine($"[repro2] pid={Environment.ProcessId}");
        Console.Out.Flush();
        NativeStrLen(0);          // fault inside native code
        return 0;
    }
}
```

配套 `repro2.csproj` 就是空的 `net11.0` 控制台模板（`<OutputType>Exe</OutputType>`），`dotnet build -c Release` 秒级完成。

运行：`DOTNET_ROOT=<private-runtime> DOTNET_MULTILEVEL_LOOKUP=0 <private-runtime>/dotnet repro2.dll`

### 2.3 结果（原版 Microsoft coreclr）

```
exit=137                                    # SIGKILL，无任何托管异常文本
kernel: ERROR: [dotnet:76425] EXC_GUARD AST: type=0x1 flavor=0x5 target=0x6 code=0x2000000500000006 subcode=0x0
```

崩溃报告 `Retired/dotnet-2026-12-05-101539.ips`（已存档到 `reports/runtime/evidence/byte-patch/`）的触发线程栈：

```
6 mach_msg2_trap + 8
6 mach_msg2_internal + 76
6 thread_set_state + 256
3 MachExceptionInfo::RestoreState(unsigned int) + 64
3 SEHExceptionThread(void*) + 520
7 _pthread_start + 136
```

与 `docs/diag/DIAG-exc-guard-2026-12-05.md` §1 里 Ryujinx 的四份 .ips **逐帧一致**。

> 意义：t1 需要的“可反复迭代的最小现场”已经拿到。后续任何补丁（A/B/C 变体）都可以在 1 秒内用这个 5 行程序判定，不必启动 Ryujinx、不必加载游戏。

---

## 3. 字节补丁

### 3.1 补丁内容

| 项 | 值 |
|---|---|
| 偏移 | `0x371f9c` |
| 原字节 | `fc 6f bd a9`（`stp x28, x27, [sp, #-0x30]!`，函数序言第一条） |
| 新字节 | `c0 03 5f d6`（`ret`） |
| 语义 | `MachExceptionInfo::RestoreState` 变成空函数：不再做 3 次 `thread_set_state`（flavor 6/17/15） |

### 3.2 sha256（三段状态）

| 阶段 | 大小 | sha256 |
|---|---|---|
| 补丁前（Microsoft Developer ID 签名） | 5,451,056 | `a639c9e75bedb4b51329b15ac944504cec9a2ef9d7075aaff7b27bfac244130c` |
| 写入 4 字节后（签名尚未修复） | 5,451,056 | `dccb5227cca01779fffd0a3efdafee0d6086d9a58ce5906d3462ea2c7544e8e5` |
| `codesign --force --sign -` 之后（最终态） | 5,386,592 | `f1fc0e3c1f61c7b44a700c38655534055ac9854992214472b643f81ff6424ea7` |

**为什么最终态大小变了 64,464 B**：重签把原来的 Developer ID CMS 签名（`LC_CODE_SIGNATURE.datasize = 75,264`）换成 adhoc 签名（`10,800`），`__LINKEDIT` 随之收缩（`filesize 1,158,448 → 1,093,984`，`vmsize 0x11c000 → 0x10c000`）。这是正常且预期的，不影响代码。

### 3.3 “只改了 4 字节”的严格核对

```
$ cmp -n 4161536 -l libcoreclr.dylib.orig <patched> | wc -l
11
   2043  21  20      # __LINKEDIT 段头（codesign 更新尺寸）
   2057  60 140
   2058 255 261
   2059  21  20
   2941   0  60      # LC_CODE_SIGNATURE.datasize
   ...
$ xxd -s 0x371f9c -l 16 <patched>
00371f9c: c003 5fd6 f44f 01a9 fd7b 02a9 fd83 0091
```

即：**代码段 4 字节**（`0x371f9c`）+ **7 字节 load-command 记账**（`__LINKEDIT` 尺寸、`LC_CODE_SIGNATURE.datasize`），其余全同。函数体（`0x371fa0` 之后）保持原样，只是从此不再被执行。

---

## 4. 重签

### 4.1 执行顺序与命令（脚本内固化）

```bash
# (1) 备份：整包 + dylib + entitlements + manifest（脚本 --apply 第 1 步）
ditto "$APP" "$BACKUP/Ryujinx.app.before-patch"
cp -p "$DYLIB" "$BACKUP/libcoreclr.dylib.orig"
codesign -d --entitlements :- "$APP" > "$BACKUP/entitlements.plist"

# (2) 打补丁（Python 精确校验后写入，拒绝在字节不符时盲写）
#     0x371f9c: fc6fbda9 -> c0035fd6

# (3) 由内向外重签
codesign --force --sign - --timestamp=none "$DYLIB"
codesign --force --deep --sign - --timestamp=none \
         --entitlements "$BACKUP/entitlements.plist" "$APP"

# (4) 校验
codesign --verify --deep --strict "$APP"
codesign -d --entitlements :- "$APP" | grep -q com.apple.security.hypervisor
```

### 4.2 结果

| 检查项 | 补丁前 | 补丁后 |
|---|---|---|
| `codesign --verify --deep --strict` | 通过（exit 0） | **通过（exit 0）** |
| bundle 签名 | adhoc，378 sealed files | **adhoc，378 sealed files**（数量不变） |
| `libcoreclr.dylib` 签名 | Developer ID（Microsoft, UBF8T346G9），hardened runtime | **adhoc**，`Identifier=libcoreclr-55554944ca039466…`（沿用原 identifier） |
| entitlements | 8 项 | **8 项全保留**，含 `com.apple.security.hypervisor` / `allow-jit` / `disable-library-validation` |
| 加载 | — | 补丁后 runtime 实际执行（`--info` 正常、repro2 跑起来），证明 AMFI 接受该签名 |

> 关键点：**`--entitlements` 必须显式带上**。`codesign --force --deep --sign -` 不会自动继承原 entitlements；一旦丢失 `com.apple.security.hypervisor`，AppleHv 后端会直接 Denied（t1 §5 已复现过这条）。脚本在导出失败时会拒绝继续（而非静默降级）。

---

## 5. 行为验证：补丁后是“挂死”，不是崩溃

### 5.1 同样的 5 行程序，换成补丁后的 runtime

```
$ DOTNET_ROOT=/tmp/p1patch/Ryujinx-patched.app/Contents/Resources/dotnet \
  .../dotnet repro2.dll   &
pid=79231
$ ps -o pid,state,pcpu,etime -p 79231
  PID  STAT  %CPU  ELAPSED
79231  R     85.2  00:05        # 5 秒后仍然活着、满核自旋
```

- **没有** 137、**没有** 新的 `EXC_GUARD` 内核记录、**没有** 新 .ips（见 §5.4）
- 进程不会自己退出：只有 `kill -9` 才结束（本次验证是我们主动杀的，`final_exit=137` 来自 kill，不是崩溃）

### 5.2 `sample` 证据（`reports/runtime/evidence/byte-patch/hang-sample-patched-coreclr.txt`）

主线程（963/963 采样点全部落在自旋循环里）：

```
963 Thread_761812  DispatchQueue_1: com.apple.main-thread
+ 963 ... hostfxr_main_startupinfo ... coreclr_execute_assembly ...
+   963 _platform_strlen  (in libsystem_platform.dylib) + 4
+     963 PAL_DispatchExceptionWrapper  (in libcoreclr.dylib) + 16
+       957 PAL_DispatchException  (in libcoreclr.dylib) + 136
+       ! 951 cthread_yield  (in libsystem_pthread.dylib) + 36
+       ! : 951 swtch_pri  (in libsystem_kernel.dylib) + 8
+       ! 5 cthread_yield  + 36,28,...
+       ! 1 DYLD-STUB$$sched_yield  (in libcoreclr.dylib) + 0
```

SEH 线程（已经处理完 forward 请求，回到收消息）：

```
963 Thread_761814
+ 963 _pthread_start
+   963 SEHExceptionThread(void*)  (in libcoreclr.dylib) + 156
+     963 MachMessage::Receive(unsigned int)  (in libcoreclr.dylib) + 80
+       963 mach_msg  (in libsystem_kernel.dylib) + 24
+         963 mach_msg_overwrite ... mach_msg2_trap
```

解读：这正是源码 `PAL_DispatchException` 末尾的 `while (TRUE) { sched_yield(); }`；SEH 线程完成 `SuspendMachThread → RestoreState(空) → thread_resume` 后回到接收循环，故障线程被 resume 到仍然处于 `PAL_DispatchException` 里的 PC，于是永久自旋。

### 5.3 判定

> **t8 §2.2 的 F2 判定成立（置信度由 0.90 升到 0.99）**：`RestoreState` 不是“可忽略的错误恢复”，而是把线程 PC 送回故障指令的唯一手段。

- 该补丁**不能**作为产品方案：它把“数分钟内静默 EXC_GUARD 崩溃”换成“当场静默挂死”，用户体验更差（要手动强杀）。
- 它**可以**作为补丁点验证：证明“只要绕开这一次 `thread_set_state`，EXC_GUARD 就不再发生”，从而把 t1 的根因假设从 0.95 推到接近确定。
- 真正的修法仍是 t8 §2.2 的 A（forward 分支改为 `PROCAbort`，+15 行）/ B（换端口或提前写状态，+30~60 行）/ C（`EXCEPTION_STATE_IDENTITY` 重构）。

### 5.4 反向证据（补丁后没有 EXC_GUARD）

```
$ log show --last 4m --predicate 'process == "kernel" AND eventMessage CONTAINS "EXC_GUARD"'
2026-12-05 10:15:39.155  ERROR: [dotnet:76425] EXC_GUARD AST: type=0x1 flavor=0x5 target=0x6 ...   # 原版运行，10:15
# 10:17:26–10:17:34 的补丁运行（pid 79231）：无任何记录

$ ls -lat Retired/*.ips | head -2
dotnet-2026-12-05-101539.ips   # 原版运行产生
# 补丁运行：无新 .ips
```

---

## 6. 安装 + 启动链路（/tmp 安装目录 + 临时 HOME，不碰 /Applications）

### 6.1 安装到 /tmp 的安装目录（按 captain 口径）

```
$ mkdir -p /tmp/t10/Applications /tmp/t10/home /tmp/t10/logs
$ ditto /Applications/Ryujinx.app /tmp/t10/Applications/Ryujinx.app      # 206 MB
$ ./scripts/lib/patch-coreclr.sh --app /tmp/t10/Applications/Ryujinx.app --apply \
      --backup-dir /tmp/t10/backup
[1] backup      ok  whole app -> /tmp/t10/backup/Ryujinx.app.before-patch
[2] patch       patched 0x371f9c: fc6fbda9 -> c0035fd6
[sign]          ok  signed (adhoc)
[verify]        ok  codesign --verify --deep --strict
                ok  hypervisor entitlement preserved

$ ./scripts/lib/patch-coreclr.sh --app /tmp/t10/Applications/Ryujinx.app --check
  4 bytes    : c0035fd6 (patched)
  ok  already patched — RestoreState is a no-op
  bundle sig : valid
```

补丁后 dylib 的 sha256 = `f1fc0e3c1f61c7b44a700c38655534055ac9854992214472b643f81ff6424ea7`，与 §3.2 在另一个副本上得到的值**完全相同**——说明 adhoc 重签对同样的输入是确定性的，链路可复现。

### 6.2 启动（临时 HOME + 临时控制台日志）

```
$ HOME=/tmp/t10/home RYUJINX_CONSOLE_LOG=/tmp/t10/logs/console.log \
    /tmp/t10/Applications/Ryujinx.app/Contents/MacOS/Ryujinx &
launcher_pid=85491；12 秒后进程仍在（State=S，1.3% CPU）
```

这段时间里应用**完整走完了 UI 启动路径**（`/tmp/t10/home/.../Ryujinx_1.4.0_2026-12-05_10-21-39.log`，54 行）：

```
|N| Application PrintSplash: ... Ryujinx 1.4.0
|N| Application PrintSystemInfo: .NET Runtime: .NET 11.0.0
|N| Application PrintSystemInfo: Operating System: macOS 27.3.0 (26C5035r) (Arm64)
|I| GUI.ApplicationLibraryThread Application GetApplicationFromNsp: ... (/Volumes/Ventoy/Games/...)
|I| Application BeginUpdateAsync: Up to date.
```

- 没有 `EXC_GUARD`（`log show 10:21:00–10:23:30` 无记录）、没有新 .ips、没有崩溃；
- 进程由我们 `SIGKILL` 结束（不是自己死的）；
- **结论：打过补丁、整包 adhoc 重签的 bundle 能被 LaunchServices/AMFI 接受并完成启动** → 「补丁 → 重签 → 安装 → 启动」链路闭合。

### 6.3 与 RenderTimer -6661 / 显示冲突的区分

本次**没有**任何渲染器报错：日志里没有 `RenderTimer`、没有 `-6661`、没有 Vulkan/Metal 初始化失败。原因是 Ryujinx 只在**启动游戏**时才创建渲染器，所以本次的判据是「UI 起来 + 应用库扫描完成 + 更新检查完成」。

按 t3 的经验，两类现象必须分开：

| 现象 | 判据 | 归属 |
|---|---|---|
| `RenderTimer -6661` / 渲染器初始化失败 | 日志里明确打印 renderer 错误；UI 可能仍活但停在主界面；CPU 低 | **第二实例抢显示/端口**，与本次补丁无关 |
| 真挂死 | 进程在 R 态满核自旋；`sample` 显示 `PAL_DispatchException + 136 → cthread_yield/swtch_pri` 占满采样；无 EXC_GUARD、无 .ips | 本次补丁的**预期**行为（§5） |

### 6.4 隔离性实测与一次已发生的副作用（必须记录）

1. **临时 HOME 只隔离了 Ryujinx 自己的日志**（`/tmp/t10/home/Library/Logs/Ryujinx/...` 确实生成），**没有隔离配置**：日志首行是 `Loading configuration from: /Users/crymang/Library/Application Support/Ryujinx/Config.json`。macOS 上该路径由 NSHomeDirectory 解析，`HOME=` 不起作用。
2. **出厂 launcher 是旧版**：`strings Contents/MacOS/Ryujinx` 只有 `DOTNET_ROOT`、`DYLD_FALLBACK_LIBRARY_PATH`，**没有** `RYUJINX_CONSOLE_LOG` / `RYUJINX_MACH_EXCEPTIONS` → `scripts/lib/launcher.c` 已领先于出厂二进制（对打包线是个待修项，也意味着 t8 里那句“launcher 注入了假 knob”只对**源码**成立，出厂二进制根本没注入）。
3. **副作用**：本次启动重写了 `Config.json`（mtime 更新）。内容核对：与 `reports/runtime/Config.json.bak-20261205-094342` 做规范化 diff，仍然**只有** 09:44 那次 `use_hypervisor: false` 一处差异，没有新增改动。
4. 后续要完全隔离，建议 `sandbox-exec -p '(version 1)(allow default)(deny file-write* (subpath "<user>/Library/Application Support/Ryujinx"))'`，或先 `ditto` 备份该目录再临时替换（需用户同意）。

### 6.5 仍未验证的残余项

| 项 | 状态 | 说明 |
|---|---|---|
| Ryujinx 真正触发挂死 | 未实测 | 用 5 行 repro2 在同一 coreclr 上已证实（§5）；Ryujinx 只是同一路径的另一个入口 |
| 挂死时的 UI 表现 | 未观测 | 由 §5 的线程状态可推论（命中该路径的线程冻结） |
| 写回 `/Applications` | 未执行（按 captain 口径） | 一条命令即可：`./scripts/lib/patch-coreclr.sh --apply`，回滚见 §7 |
---

## 7. 回滚（三级，均已实测或脚本内固化）

| 级别 | 命令 | 作用 | 耗时 |
|---|---|---|---|
| 1. 只回滚 dylib | `./scripts/lib/patch-coreclr.sh --revert --backup-dir <dir>` | 覆盖回原 dylib + 重签 + 校验 | ~2 s |
| 2. 整包回滚 | `./scripts/lib/patch-coreclr.sh --revert --full --backup-dir <dir>` | 用 `ditto` 把 `Ryujinx.app.before-patch` 整个换回 | ~5 s |
| 3. 从官方包重建 | `./scripts/build-native-app.sh --install ...` | 用官方 tar.gz + 私有 runtime 重新组装 | ~1 min |

回滚后必须确认三件事：
1. **代码字节** `0x371f9c` 恢复为 `fc6fbda9`（`--check` 会显示 `original`）；
2. `codesign --verify --deep --strict` 通过，且 `codesign -d --entitlements` 含 `com.apple.security.hypervisor`；
3. ⚠️ **不要用“sha256 是否等于 `a639c9e7…`”判断是否回滚成功**：`--revert` 恢复的是字节内容，但签名会重做成 adhoc（原文件是 Microsoft Developer ID + 75,264 B CMS，重签后是 10,800 B adhoc），因此文件 sha256 必然不同（实测回落值 `14a6e29f…`）。
   要拿回“与原始文件逐字节一致”的 dylib，只能用 `--revert --full`（整包 `ditto` 还原），或从官方 tarball 重新解出。

本次副本验证的回滚演练：`--revert --backup-dir /tmp/p1patch/backup-copy` → 见 §8.2。

---

## 8. 脚本：`scripts/lib/patch-coreclr.sh`

```bash
scripts/lib/patch-coreclr.sh --check                 # 只读检查（sha256/字节/签名/是否在跑）
scripts/lib/patch-coreclr.sh --apply                 # 备份 → 补丁 → 重签 → 校验 → manifest
scripts/lib/patch-coreclr.sh --revert --full         # 整包回滚
scripts/lib/patch-coreclr.sh --app <path> --apply    # 对副本/别的 bundle 操作
```

安全设计：
- **在跑就拒绝**：`pgrep -f "$APP/Contents/"` 命中且无 `--force` 时直接退出（本次正是靠它挡住误操作）；
- **字节不符就拒绝**：不是 `fc6fbda9` 也不是 `c0035fd6` 时报 `unexpected:<hex>` 并退出，绝不盲写；
- **幂等**：已打过补丁再 `--apply` 只做校验；
- **备份先行**：整包 + dylib + entitlements + manifest（含前后 sha256）；
- **entitlements 继承**：从现有 bundle 导出后回灌，导出失败则告警/失败，不静默丢 hypervisor；
- 只用 `python3`/`codesign`/`shasum`/`ditto`，**不需要 Xcode、不需要 clang、不编译**；
- bash 3.2 兼容（macOS 自带 `/bin/bash` 实测 `bash -n` 通过）。

### 8.2 回滚演练（副本，已实测）

```
$ ./scripts/lib/patch-coreclr.sh --revert --app /tmp/p1patch/Ryujinx-patched.app --backup-dir /tmp/p1patch/backup-copy
==> patch-coreclr.sh — action=revert app=/tmp/p1patch/Ryujinx-patched.app

[1] restore dylib
  ok  libcoreclr.dylib restored (a639c9e75bedb4b51329b15ac944504cec9a2ef9d7075aaff7b27bfac244130c)

[sign] codesign: nested dylib, then bundle
  ok  signed (adhoc)

[verify] verify
  ok  codesign --verify --deep --strict
  ok  hypervisor entitlement preserved
...
  4 bytes    : fc6fbda9 (original)
  ok  pristine (Microsoft-signed) — --apply will patch it
  bundle sig : valid
revert_exit=0

$ shasum -a 256 .../libcoreclr.dylib
14a6e29fc6a9d447fdcf7d16d42a82833f2283b29b5db688f8f597234b2ac698   # 字节已回滚，但签名重做为 adhoc → hash 与原始值不同（见 §7 第 3 条）
```

---

## 9. 对后续任务的影响

1. **t8 的 PoC 计划可以缩短**：P0（取真实故障）现在不需要——§2 的 5 行程序就是真实故障现场，且能复现 family 乙。
2. **补丁变体的判定成本降到秒级**：A/B/C 任一变体都可以先用这个 repro2 验证（挂死 / 崩溃 / 正常），再谈 Ryujinx。
3. **给 dotnet/runtime 的 issue 素材已齐**：最小复现 + 内核日志 + .ips + 补丁前后对照，这正是维护者要的东西。
4. **不要**把这个 `ret` 补丁发给用户或提交为修复；它只证明补丁点。

---

## 10. 证据清单（`reports/runtime/evidence/byte-patch/`）

| 文件 | 内容 |
|---|---|
| `hang-sample-patched-coreclr.txt` | 补丁后进程的 `sample` 全文（963 采样/2s，主线程自旋 + SEH 线程收消息） |
| `ips-stock-coreclr-isolated-repro.ips` | **原版** coreclr 上 5 行程序的 EXC_GUARD 崩溃报告（栈 = `RestoreState + 64`） |
| `apply-manifest-copy-run.txt` | 副本 `--apply` 的 manifest（前后 sha256、偏移、字节） |
| `install-apply-manifest.txt` | `/tmp/t10/Applications` 安装目录上 `--apply` 的 manifest |
| `entitlements-exported.plist` | 重签用的 8 项 entitlements（含 hypervisor） |
| `hang-run.log` | 补丁运行的程序输出（只有启动 banner，之后静默） |
| `launch-log-patched-bundle.txt` | **补丁 bundle 启动**时的 Ryujinx 日志（splash / 系统信息 / 应用库 / 更新检查，54 行） |
| `launch-stdout.log` | 启动时的控制台输出（配置加载 + 更新检查） |

---

## 11. 复现步骤（任何人可重跑）

```bash
# 0) 拷贝运行时到 /tmp（不碰 /Applications）
ditto /Applications/Ryujinx.app/Contents/Resources/dotnet /tmp/rt

# 1) 原版：应被 EXC_GUARD 杀死（exit 137）
DOTNET_ROOT=/tmp/rt DOTNET_MULTILEVEL_LOOKUP=0 /tmp/rt/dotnet repro2.dll

# 2) 补丁
cp /tmp/rt/shared/Microsoft.NETCore.App/11.0.0/libcoreclr.dylib /tmp/rt/libcoreclr.orig
printf '\xc0\x03\x5f\xd6' | dd of=/tmp/rt/shared/Microsoft.NETCore.App/11.0.0/libcoreclr.dylib bs=1 seek=$((0x371f9c)) conv=notrunc
codesign --force --sign - /tmp/rt/shared/Microsoft.NETCore.App/11.0.0/libcoreclr.dylib

# 3) 补丁版：应挂死（无 EXC_GUARD，进程一直 R 状态）
DOTNET_ROOT=/tmp/rt DOTNET_MULTILEVEL_LOOKUP=0 /tmp/rt/dotnet repro2.dll &
sleep 3; sample $! 1 -file /tmp/hang.txt; kill -9 $!
grep -E 'PAL_DispatchException|cthread_yield' /tmp/hang.txt
```

> 注意：`dd` 是 GNU coreutils（`seek=$((0x371f9c))` 十进制展开）；用 BSD `dd` 时 `seek` 也接受十进制，写法不变。
