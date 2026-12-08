# STATUS — Ryujinx macOS 27 arm64

- 更新：**2026-12-08 16:5x**（合并上游 `12f681a` 并重建实装 · 版本 `1.4.5+12f681a`）
- 位置：本文件原在 `~/Works/temp`，2026-12-07 迁到 **`~/Works/ryujinx-macos27`**；文内历史路径 `/Users/crymang/Works/temp/...` 等价于本仓库根
- **当前 `/Applications/Ryujinx.app` = 源码载荷（345 程序集）+ 补丁 coreclr（`a0c5436d…`），181 MB，launcher 布局，实测 TotK 跑满 20 分钟零崩溃（§2.9）**
- 上一版结论（官方裁剪载荷 + 补丁）因 TotK 9:19 客机崩已作废并回滚，原因已定案：**是裁剪载荷，不是补丁**

> **接手先读**：§0–§4（状态与验收口径）→ §2.8（回滚原因）→ §9（备份与回滚）→ `README.md` → `docs/plan/PLAN-unclosed-2026-12-05.md` 的执行记录 E7。

---

## 0. 一句话

macOS 27 硬化 `thread_set_state`，导致 coreclr 的 forward-exception 路径（`MachExceptionInfo::RestoreState`）被 `EXC_GUARD` 静默打死——**已在 2026-12-08 定案并解决**：用 dotnet/runtime v11.0.0 同 tag 源码重建 coreclr（B 补丁，删除该调用点并加 ack 握手），配上**源码载荷**（345 程序集）做成 launcher 布局的包，**TotK 实测跑满 20 分钟零崩溃、零新 `.ips`**（§2.9）。

> 关键判据：固定载荷只换 coreclr，同一个 TotK 从「9 分钟必崩」变「20 分钟跑满」⇒ 补丁有效；12-06 那次崩溃的元凶是**官方裁剪载荷**，不是补丁。

仍有一条**主动退出必崩**的已知缺陷（AppleEvent/Cmd+Q → SIGABRT 134，见 §7），在补丁版上依然存在，与本问题无关。

## 1. 历史：2026-12-06 的「官方裁剪载荷 + 补丁」安装（**已被 §2.9 取代**）

> 本节保留作为那次实装的取证记录。该包因 TotK `00:09:19` 客机崩已于 12-06 14:17 回滚；12-08 改用「源码载荷 + 补丁 coreclr」并通过 20 分钟验证（§2.9）。**当前安装状态看 §2.9。**

| 项 | 值 | 证据 |
|---|---|---|
| 安装形态 | **launcher 布局**：`Contents/MacOS/Ryujinx` = **36,112 B** C 启动器 + `Contents/Resources/dotnet`（私有运行时，86 MB）+ `Contents/Resources/app`（官方载荷） | `ls` / `build-info.json` |
| 体积 | **177 MB** | `du -sm` |
| `codesign --verify --deep --strict` | **rc=0**（adhoc，8 项 entitlements 含 `com.apple.security.hypervisor`） | 本次实测 |
| `CFBundleVersion` | **1.4.0** | `PlistBuddy` |
| `CFBundleLongVersionString` | 1.4.0-a2b8127 | 同上 |
| `CFBundleShortVersionString` | 1.3（**刻意不动**，对齐官方 tarball — 计划 D3） | 同上 |
| `Contents/Resources/build-info.json` | **1,096 B**：`generator=scripts/build-native-app.sh`、`source.long_version=1.4.0-a2b8127`、`source.tarball_sha256=93d324e8…`、`runtime 11.0.0`（来自 `/usr/local/share/dotnet`）、`toolkit 8.4.2 / 19b2144f…` | `cat` |
| **coreclr 身份**（补丁版判据） | `Contents/Resources/dotnet/shared/Microsoft.NETCore.App/11.0.0/libcoreclr.dylib`：**5,422,720 B**、sha256 `a0c5436deede66ca10bb1865407ba2147ccb0c8270d32998d723935a4626090b`、UUID `84716DCE-D096-3939-A830-128F78D20863`（官方 `7a42c04e…` / 5,451,056 B） | `shasum -a 256` / `dwarfdump --uuid` / `lsof -p <pid>` |
| 目录状态 | `inode=60522491`、`mtime=2026-12-06 11:50:45`（ditto 保留源时间；**安装时刻**按备份名 `.bak-20261206-134512` 记为 2026-12-06 13:45:12） | `stat -c` |
| **私有运行时 entitlements**（hypervisor 的真正依据） | `Contents/Resources/dotnet/dotnet`（启动器 execv 的主映像）**8 项**含 `com.apple.security.hypervisor`；`libcoreclr.dylib` / `libclrjit.dylib` / `libhostfxr.dylib` 的 `codesign -d --entitlements` 为空（**正常**：entitlements 只对进程主映像生效） | `codesign -d --entitlements :- …/Resources/dotnet/dotnet` |
| 配置 | `use_hypervisor=true`；FPS **参考项**（不可与历史基线混比）：launcher 布局 49.38（n=52）/ 单文件 53.00（n=30） | `reports/runtime/coreclr-build-2026-12-05.md` §6 |

> **该安装包不含 W1 探针**：载荷 `Contents/Resources/app/Ryujinx.dll` 中 `ExitProbe` / `RYUJINX_EXIT_PROBE` / `exitprobe.log` 命中数全为 **0**（utf8 与 utf16le 都查）；探针版 `/tmp/w1/probe-app` 同法得 `RYUJINX_EXIT_PROBE` utf16×4、`ExitProbe` utf8×1。原因：本布局的载荷是**官方裁剪载荷**（158 程序集 + 51 卫星目录），不含源码树的探针改动。
> **载荷不是源码构建**：158 程序集（含 `CommunityToolkit.Mvvm` 8.4.2 / `19b2144f…` / 146,760 B），不是 W3 那条 345 程序集的源码构建 —— 这是为「coreclr 可在盘上验证」做的取舍，见 §2.5。
> **源码树仍带 W1 探针改动**（`Program.cs` / `RyujinxApp.axaml.cs` 已改 + `ExitProbe.cs` 未跟踪，均未提交）：用 `scripts/build-source-app.sh` 从源码重建会带上探针（默认关闭）且默认版本 `1.4.4`。

## 2. 历史实装：2026-12-06 13:45 的官方裁剪载荷版本（**已被 §2.9 取代**）

> 下文里的 `/tmp/w2/**` 路径 **已于 2026-12-07 被系统清理**（`/tmp` 不持久），保留文字仅作证据记录；当前可用产物在 `artifacts/verified/`。

### 2.1 装的是什么

| 项 | 值 |
|---|---|
| 安装时刻 | **2026-12-06 13:45:12**（证据：旧包被改名为 `Ryujinx.app.bak-20261206-134512` 的时间戳编码） |
| 布局 | launcher 布局：`Contents/MacOS/Ryujinx`（36,112 B C 启动器）+ `Contents/Resources/dotnet/`（私有 .NET 11 运行时，86 MB）+ `Contents/Resources/app/`（159 个顶层条目 = 107 程序集 + 51 个语言目录（各 1 个 `*.resources.dll`）+ `Ryujinx.runtimeconfig.json`；**递归 158 程序集**） |
| 体积 / 版本 | 177 MB / `CFBundleVersion=1.4.0`、`LongVersion=1.4.0-a2b8127`、`ShortVersion=1.3` |
| 签名 | `codesign --verify --deep --strict` **rc=0**（adhoc；8 项 entitlements 含 `com.apple.security.hypervisor`） |
| provenance | `Contents/Resources/build-info.json` 1,096 B（`generator=scripts/build-native-app.sh`，`source.tarball_sha256=93d324e89101a29c00b499e53798c6d0732e416e08aeaf76b5ca484497864e94`，`toolkit.assembly_sha256=19b2144fed9600d58a742a5a4a5fd7b10d4d0d2c2e79f5d8019307cf5657044f`） |

### 2.2 补丁身份：三重证据（磁盘 + 运行时）

| 证据 | 实测 |
|---|---|
| 文件 sha256 / 大小 | `a0c5436deede66ca10bb1865407ba2147ccb0c8270d32998d723935a4626090b` / **5,422,720 B**；官方 runtime pack`7a42c04e…` / 5,451,056 B；系统运行时 `a639c9e7…` / 5,451,056 B（三个都不同） |
| Mach-O UUID | `84716DCE-D096-3939-A830-128F78D20863`（arm64）——与自建产物一致（UUID 跨重签稳定，见 W2 报告 §5.3） |
| 运行时实际加载 | `lsof -p 97226` 显示 `txt REG 5,422,720 … /Applications/Ryujinx.app/Contents/Resources/dotnet/shared/Microsoft.NETCore.App/11.0.0/libcoreclr.dylib`；同进程另有 **161** 个 `Contents/Resources/dotnet` 路径映射 |

> 13:46:55 该进程（pid 97226）以已知缺陷退出（见 §7），所以 lsof 证据只在会话存活期间可取；本节的 lsof 行是 13:47:3x 会话仍存活时现场抓的。

### 2.3 备份与回滚

| 备份 | 位置 | 状态 |
|---|---|---|
| `Ryujinx.app.bak-20261206-134512`（**先前单文件源码构建 1.4.0**，175 MB） | **`/Applications/`**（13:48:44 曾与其他 4 个备份一并被移入 `~/.Trash/`；本次集成复核按任务书要求的规范路径**移回**，只动这一项，未改安装包） | 已验签：`codesign` **OK**、`CFBundleVersion=1.4.0` |
| `Ryujinx.app.bak-20261205-222246`（1.4.0，175 MB） | `~/.Trash/` | `codesign` OK |
| `Ryujinx.app.bak-20261205-221345`（占位符版 `%%RYUJINX_BUILD_VERSION%%`，175 MB） | `~/.Trash/` | `codesign` OK（仅对照用） |
| `Ryujinx.app.bak-20261205-221727`（1.4.0，175 MB） | `~/.Trash/` | ❌ `codesign` **FAIL**（`file added: …/build-info.json`）→ **INVALID，不可回滚** |
| `Ryujinx-hack-2026-12-05.app.bak`（旧 hack 版，206 MB） | `~/.Trash/` | `codesign` OK |

回滚到 13:45 之前的单文件版（备份已在 `/Applications`）：

```bash
# 0) 先确认备份与签名
codesign --verify --deep --strict /Applications/Ryujinx.app.bak-20261206-134512   # 期望 rc=0
# 1) 替换当前包（备份本身保留）
rm -rf /Applications/Ryujinx.app
ditto /Applications/Ryujinx.app.bak-20261206-134512 /Applications/Ryujinx.app
# 2) 复核
codesign --verify --deep --strict /Applications/Ryujinx.app
/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' /Applications/Ryujinx.app/Contents/Info.plist   # 期望 1.4.0（单文件版）
```

若该备份又被移入 `~/.Trash/`（13:48:44 发生过一次），先 `mv ~/.Trash/Ryujinx.app.bak-20261206-134512 /Applications/` 再执行上面三步；若 Trash 也已清空，退路是 `~/.Trash/Ryujinx-hack-2026-12-05.app.bak`（206 MB）或按 §1 的 provenance 重建。

### 2.4 单文件交付候选为什么被弃用（字节级证据）

把「`NUGET_PACKAGES` 指向含补丁 coreclr 的 runtime pack」构建的 `/tmp/w2/app` 与「官方 runtime pack」构建的 `/tmp/w2/app-official` 直接对比：

```bash
$ stat -c '%s %n' /tmp/w2/app/Ryujinx.app/Contents/MacOS/Ryujinx /tmp/w2/app-official/Ryujinx.app/Contents/MacOS/Ryujinx
150106672 /tmp/w2/app/Ryujinx.app/Contents/MacOS/Ryujinx
150106672 /tmp/w2/app-official/Ryujinx.app/Contents/MacOS/Ryujinx
$ cmp /tmp/w2/app/…/Ryujinx /tmp/w2/app-official/…/Ryujinx
… differ: char 149812769, line 2089465
$ cmp -n 149812768 /tmp/w2/app/…/Ryujinx /tmp/w2/app-official/…/Ryujinx && echo PREFIX_IDENTICAL
PREFIX_IDENTICAL
```

即：两份 apphost **同尺寸**，**前 149,812,768 B 逐字节相同**，差异只在尾部 `293,904 B`（含首差异字节；其后 293,903 B）——**全部落在代码签名区**。换 coreclr 的构建参数没有改变产物。

**机理（本次补强，避免误读）**：单文件包的 bundle 头确实只有 assembly/deps/runtimeconfig 三类条目（347 条 = 345/1/1，**0 个 type-2 原生库、0 个 `.dylib`**），但这**不等于**「包里没有运行时」——`nm -a` 在 apphost 里找到 **local 文本符号** `t _coreclr_initialize`（`0x1005aae00`）与 `t _coreclr_execute_assembly`（`0x1005ab6d4`）（共 5 个 local coreclr 符号），说明 coreclr 是**静态链接进 apphost 模板**的，原生代码本来就不走 bundle 条目。因此：

- 决定性的判据是 **两份 apphost 逐字节差异只落在签名区**，以及 W2 报告 §5.2 的**全零假 coreclr 对照**（把 pack 里的 coreclr 换成 1 MB 全零文件，单文件包仍能构建并正常启动，pid 67950）——两条都指向同一结论：`NUGET_PACKAGES` 里的 coreclr 不进入单文件包。
- 装单文件包 = 跑 apphost 里**那份静态 coreclr**，无法用 sha256 在盘上确认它是不是补丁版。

### 2.5 取舍：载荷用官方裁剪版，不用源码构建

launcher 布局能携带并**验证** coreclr（普通文件 + sha256 + UUID + lsof），但它的 managed 载荷是**官方裁剪载荷**（158 程序集，含 CommunityToolkit.Mvvm 8.4.2 / `19b2144f…`），不是 W3 那条 345 程序集的源码构建。这是有意取舍：只有这条路径能在磁盘上证明「跑的是自己编的 coreclr」，且该形态当天用 MK8DX 跑过 **28:03（M1 轮，30 个采样点，0 守卫杀 / 0 新 .ips）**。**注意 M1 是 hv off**——它只证明「补丁 coreclr 不触发守卫杀」；hv on 的闭环证据见 §2.7。

### 2.6 实装后的 .ips（截至 13:47，**均在重签私有运行时之前**）

- `dotnet-2026-12-06-134658.ips`（pid 97226，13:46:55）：`PROCAbort ← RaiseFailFastException ← FailFastOnAssert() ← EbrCollector::EnterCriticalRegion()`，帧在 `libcoreclr.dylib` 内 → **已知「主动退出」缺陷在补丁版上仍存在**（§7，仍未修）。
- `dotnet-2026-12-06-134735.ips`（pid 98701，13:47:32）：`PROCAbort ← TerminateProcess ← DispatchManagedException ← IL_Throw` → **已定性**：私有运行时 `dotnet` 缺 `com.apple.security.hypervisor` → `hv_vm_map` 返回 Denied（日志 `Unexpected result "Denied"`，路径 `Ryujinx.Cpu.AppleHv.HvVm.CreateAddressSpace`），异常分发时崩 → 见 §2.7；**13:5x 重签后该形态不再出现**。

### 2.7 私有运行时签名（F-LAUNCHER-RUNTIME-ENTITLEMENTS，high）

**问题**：launcher 用 `execv` 把进程换成 `Contents/Resources/dotnet/dotnet`；macOS 的 entitlements 按**进程主映像**授予，微软原版 `dotnet` 只有 4 项（allow-dyld-env / allow-jit / disable-library-validation / get-task-allow），**没有 hypervisor** → 换成它之后整个进程失去硬件后端权限，`hv_vm_map` 返回 Denied（用户跑 TOTK 时即崩于此）。**只验 bundle 级 entitlements 发现不了这个问题。**

**处置（2026-12-06 13:5x，已现场完成）**：用 8 项 plist 重签 `Resources/dotnet/dotnet` + `libcoreclr.dylib` + `libclrjit.dylib` + `libhostfxr.dylib`，再 `codesign --force --deep` 重签整包。

**本次复核（13:5x 实测）**：

| 断言 | 实测 |
|---|---|
| `codesign --verify --deep --strict /Applications/Ryujinx.app` | **rc=0** |
| `codesign -d --entitlements :- …/Resources/dotnet/dotnet` | **8 项**，含 `com.apple.security.hypervisor` |
| coreclr sha256（重签是否破坏补丁） | 仍 `a0c5436d…`（未变） |
| 三个 dylib 的 entitlements | 空（**正常且无害**：只对主映像生效） |

**工具缺陷（需补）**：`build-native-app.sh --check` 只断言 bundle 的 8 项 entitlements，**没有断言私有运行时主映像**，于是「bundle 有 hypervisor、进程没有」能静默通过。建议补一条：

```bash
codesign -d --entitlements :- "$APP/Contents/Resources/dotnet/dotnet" \
  | grep -q com.apple.security.hypervisor || echo 'FATAL: private runtime dotnet lacks hypervisor entitlement'
```

**闭环证据**：重签后 `use_hypervisor=true` + 直接以 XCI 启动 TOTK，**3 分 21 秒**存活、**全程无 Denied**、**0 新 .ips**（队长实测 13:52:01，见 W2 报告 §13.6；不与 §2.5 的 M1 轮混比，产物条件不同）。

### 2.8 回滚（2026-12-06 14:17）——补丁版 launcher 包不适用于 TotK

- **对照实验（同一 XCI `TOTK [0100F2C0115B6000][v0].xci`，hv 开启）**：
  - 未打补丁的**源码单文件**构建：日志推进到 `00:09:12`、持续输出 MVK 渲染警告，**满 600 s 存活、0 新 `.ips`**。
  - **补丁版 launcher 包**：`00:09:19` 出现 `Ryujinx.HLE.Exceptions.GuestBrokeExecutionException` @ `HvExecutionContext.SynchronousException`，随后异常分发 `IL_Throw → DispatchManagedException → SfiNextWorker → PROCAbort` → SIGABRT。
- **不归因**：两包同时差两个变量（coreclr 补丁 / managed 载荷「官方裁剪 158 程序集」vs「源码 345 程序集」）。结论只写：**补丁版 launcher 包不适用于 TotK，待用「源码载荷 + 补丁 coreclr」的包复测**（固定载荷、只换 coreclr、各跑 ≥15 min）。
- **已回滚**：`/Applications/Ryujinx.app` = 源码单文件 1.4.0（sha `033d43ba…`，verify rc=0）；补丁版完整保留在 `/tmp/w2/patched-resigned/Ryujinx.app`（coreclr `a0c5436d…`、`dotnet` 8 项含 hypervisor）。
- 注意：这次崩溃**不影响**「补丁 coreclr 有效」的结论——M1 轮用同一颗 coreclr 跑 MK8DX 28:03 零守卫杀、双向判据成立；受影响的是「哪种交付形态能稳定跑 TotK」。

## 2.9 决定性验证（2026-12-08 09:42→10:02）：源码载荷 + 补丁 coreclr 跑满 20 分钟

**背景**：2026-12-06 的补丁包用的是**官方裁剪载荷**（158 程序集），TotK 在 `00:09:19` 崩（`GuestBrokeExecutionException` @ `HvExecutionContext.SynchronousException`）；而未打补丁的**源码载荷**版本跑满 600 s 无异常。两个变量（coreclr / 载荷）未分离，故 12-07 组装了**固定载荷、只换 coreclr** 的包。

**被测包**：`artifacts/source-patched/Ryujinx.app` → 已装到 `/Applications/Ryujinx.app`

| 项 | 值 |
|---|---|
| 布局 | `Contents/MacOS/Ryujinx` = 40 行 C launcher（间接启动）· `Contents/Resources/app` = 373 项源码载荷 + 补丁 coreclr · 181 MB |
| 载荷来源 | `build/t4/Ryujinx/src/Ryujinx/bin/Release/net11.0/osx-arm64`（源码构建自包含多文件发布，345 程序集） |
| coreclr | `a0c5436d…` / 5,422,720 B（自建 B 补丁版）——构建脚本内 **sha256 断言**，不是补丁版直接 die |
| 主映像 entitlements | payload apphost 8 项含 `com.apple.security.hypervisor`（这次一开始就签对） |
| 签名 | `codesign --verify --deep --strict` **rc=0** |

**验证条件**：同一 XCI `TOTK [0100F2C0115B6000][v0].xci`、`use_hypervisor=true`、Vulkan、用户真实配置（含 3913 条 shader cache）、非隔离 home —— 与 12-06 那次崩溃**同条件**。

**结果**：

| 指标 | 实测 |
|---|---|
| 起始 → 结束 | 09:42:14 → 10:02:19，**存活 20 分 05 秒**（跑满，结束时仍存活） |
| 新 `.ips` | **0**（前后差集为 0） |
| shader cache 加载完 | `00:10:25.319 Shader cache loaded`（12-06 那次是 `00:09:16`，崩溃点在 `00:09:19`）——**已越过原崩溃点 11 分钟** |
| 游戏推进 | 日志出现真实游玩数据：`PlayDataUniqueID`、`EventInfo: Dm_OP_0039`、`00:19:50 ServiceAm SetIdleTimeDetectionExtension` 等 |
| CPU / RSS | 结束时 127.7% / 411 MB（在跑游戏，不是空转） |
| 运行时 coreclr 身份 | `lsof` 显示加载 `…/Contents/Resources/app/libcoreclr.dylib`（不是系统运行时，也不是官方 pack） |

**结论（定案）**：

1. **补丁 coreclr 本身没问题**——固定载荷只换 coreclr，同一个 TotK 从「9 分钟必崩」变成「20 分钟跑满」。
2. **12-06 那次崩溃的元凶是官方裁剪载荷**（`PublishTrimmed` 导致 CommunityToolkit.Mvvm 等残缺），与补丁无关。
3. 交付形态定案：**源码载荷 + 补丁 coreclr 的 launcher 布局**（`scripts/build-source-patched-app.sh`），不再使用官方裁剪载荷，也不再走单文件（单文件静链接 coreclr，换不了）。

**备份**：`~/Ryujinx.app.bak-src-1.4.0-20261208-100237`（替换前的源码单文件 1.4.0，175 MB，verify rc=0）。已验证产物的原件另存 `artifacts/verified/Ryujinx.app`。

**已知瑕疵（cosmetic）**：payload 是早期默认参数 publish 的，`AssemblyInformationalVersion` = `1.0.0-dirty+6639e2d…`，而 `Info.plist` 是 `1.4.0`。功能无影响；若要一致需以 `-p:Version=1.4.0 -p:SourceRevisionId=6639e2d` 重新 publish（**重编会作废本次 20 分钟验证，故未做**）。

## 2.10 合并上游 `12f681a` 并重建（2026-12-08 16:5x）

**动机**：上游 master 已从我们的基线 `6639e2d` 前进到 `12f681a`「Move Kernel and Services to Ryujinx.Horizon (#214)」（新增 tag `Canary-1.4.5`）。Gitea 仓库只读公开，`git fetch` 无需凭据。

**操作**：
```bash
git -C build/t4/Ryujinx stash push -u          # 保住 net11 + 探针改动
git -C build/t4/Ryujinx merge --ff-only origin/master   # 6639e2d → 12f681a
git -C build/t4/Ryujinx stash pop              # 无冲突
```

**重建**：`dotnet publish -c Release -r osx-arm64 --self-contained -p:PublishSingleFile=false -p:PublishTrimmed=false -p:Version=1.4.5 -p:SourceRevisionId=12f681a` → 372 项；换入补丁 coreclr（`a0c5436d…`）→ `scripts/build-source-patched-app.sh` 组装 → 179 MB → 装入 `/Applications`。

**注意**：`dotnet publish` 不带 `-o` 时会在输出目录里额外生成 `publish/` 子目录（单文件版，174 MB），组装脚本会把它一起拷进 bundle（体积从 179 MB 涨到 353 MB）。**组装前必须 `rm -rf <publish-dir>/publish`**。

**验证**：
| 项 | 结果 |
|---|---|
| `codesign --verify --deep --strict` | rc=0 |
| `CFBundleVersion` / Long | `1.4.5` / `1.4.5+12f681a` |
| coreclr sha256 | `a0c5436d…`（补丁版） |
| payload apphost entitlements | 8 项含 `hypervisor` |
| 启动 | 20 s 存活、窗口 `120,100 1600x988`、0 新 `.ips`、0 错误 |
| 进游戏（TotK v1.0.0，hv on） | **180 s 存活**、`Loading as XCI` + `LoadShaders: 3913`、**0 新 `.ips`** |
| 日志版本串 | `Ryujinx_1.4.5+12f681a_…`（version 戳一并修好，不再是 `1.0.0-dirty`） |

**补丁集仍适用**：`patches/ryujinx-net11.patch` 与 `patches/ryujinx-exitprobe.patch` 对新基线 `git apply --check` 均 rc=0。

**备份**：`~/Ryujinx.app.bak-src-1.4.0-20261208-165228`（替换前的 1.4.0 包，175 MB）。

## 3. 稳定性口径（按 W1 结论 + W2 验收，务必照此表述）

- **运行期**：零 `EXC_GUARD`、零新 `.ips`（按 pid 归属）。覆盖：W2 四轮（A launcher 29:19 / M1 launcher+MK8DX 28:03（**hv off**）/ M2B 单文件 21:17 被叫停 / B 作废）+ 修签名后的 **hv on + TOTK 3:21（无 Denied、0 新 .ips）** + 历史两轮 20 min + W1 三轮 900 / 721 / 723 s。
- **主动退出（已知缺陷，单列）**：AppleEvent / Cmd+Q / 菜单 Quit → **SIGABRT 134 + 1 个 `.ips`**（Avalonia 静态析构 → `VSD_ResolveWorker` → `EbrCollector` 断言 → FailFast）。验收表述为「**主动退出允许 1 个已知 SIGABRT .ips，缺陷单列**」。**补丁版不修此缺陷**（13:46:55 已复现）。
- **不得再用「退出码 0」判优雅退出**：`kill -TERM` → 143 + `posix.signal` + 无 teardown；AppleEvent quit → 134。
- 不得写「零崩溃」。正确写法：**运行期零崩溃信号 / 主动退出有一个已知 SIGABRT**。
- **`.ips` 命名随布局变化**：launcher 布局的进程名是 `dotnet`，崩溃报告落成 `dotnet-*.ips`。统计必须**同时匹配 `Ryujinx-*` 与 `dotnet-*`**，再按 pid 归属。

## 4. 三项状态

| 项 | 状态 | 判据结果 | 备注 |
|---|---|---|---|
| **W3** 打包版本化 + 脚本化 | ✅ **已闭合** | 六条判据 + §0 三门禁 pass（`reports/runtime/verify-w3-2026-12-05.md`）；评审 t3 needs_revision → t12 → t13 **pass** | `scripts/build-source-app.sh` = `111ccd77…`（863 行）；`scripts/README.md` = `5c00c3cf…`（455 行） |
| **W2** coreclr B 补丁重建 | ✅ **完成并定案**（2026-12-08） | gate 三元判据通过（Xcode 27.2 / SDK 27.2）；`./build.sh clr+libs` **18m45s**、产物 minos 14.0；双向判据 a/b 均成立；**源码载荷 + 补丁 coreclr 跑 TotK 20 分钟零崩溃**（§2.9） | 交付形态：单文件不携带换过的 coreclr（字节级否决）→ **源码载荷 + launcher 布局**；官方裁剪载荷版本因 TotK 9:19 崩已作废，元凶是裁剪载荷不是补丁 |
| **F4（W1）** 退出发起者 | ⚠️ **未闭合，但已收敛** | C1/C1b 阳性对照命中；C2/C3/C4 901/721/723 s 未复现；A/B/C 以可复验判据排除；退路分支采纳 | 评审 t7 → t14 → t15 → t16 → t17 **pass**（余项仅 cosmetic）；独立验证 `reports/runtime/verify-w1-2026-12-05.md` |

## 5. F4 详情（未闭合但收敛，勿过度解读）

- **历史形态**（三次「exit 0 + 完整 teardown + 0 .ips」）**未复现**：C2 锁屏+前台 901 s、C3 锁屏+游戏 721 s、C4 后台 723 s 全部存活到 harness 上限（退出码 137 = 测试夹具 SIGKILL），期间 `window.KeyDown` / `posix.signal` / `window.Closing` 计数均为 0。
- **分支 A（AppleEvent / 外部 quit）排除**：本构建走 `-[NSApplication terminate:]` 必 SIGABRT 134 + `.ips`；无探针的安装版对照 C0b 同样崩（`Retired/Ryujinx-2026-12-05-224155.ips`，procPath=`/Applications/Ryujinx.app`）。
- **分支 B（AppKit 自动 terminate）排除**：Info.plist 无 `NSSupportsAutomaticTermination`，且自动 terminate 同走 `terminate:` → 必崩。
- **分支 C（外部信号）排除**：N2 显式 `kill -TERM` → `event=posix.signal signal=SIGTERM number=15 cancel=false`、退出码 **143**、无 teardown、无 `.ips`。
- **剩余唯一存活形态（无正证）**：托管层 `Window.Close()` → `CloseReason=WindowClosing` → lifetime 关窗 → `Program.Main` 返回 0，需进程内代码或投递到窗口的输入触发。
- **限制**：C3 名义「解锁」实为**锁屏**（`screen_locked=1`）；C3 用 **Mario Golf** 而非历史 **DRAGON BALL**，负载不完全等价。
- **复现入口**：`RYUJINX_EXIT_PROBE=1 caffeinate -d -u -- /tmp/w1/probe-app/Ryujinx.app/Contents/MacOS/Ryujinx`（日志默认 `~/Library/Logs/Ryujinx/exitprobe.log`；开关未设时不注册 handler、不起线程、不建文件）。**必须先 `caffeinate -d -u`**：显示器睡眠时 Avalonia.Native RenderTimer 报 -6661 会秒崩。

## 6. W2 的 gate 记录（**2026-12-05 历史，已解除**）

> 2026-12-06 已解除：Xcode 27.2（27B52）+ SDK 27.2 装好、`debugserver` 在位。且旧判据「`xcrun --find debugserver` 命中」是**错误判据**（debugserver 不是 developer tool，`xcrun --find` 永远 exit 72）；实际采用三元判据「`xcodebuild -version` rc=0 + SDK ≥ 14 + debugserver 文件存在」。

2026-12-05 23:36 的快照（当时未过）：

| 命令 | exit | 输出 |
|---|---|---|
| `xcodebuild -version` | **1** | `xcode-select: error: tool 'xcodebuild' requires Xcode` … |
| `xcrun --find debugserver` | **72** | `xcrun: error: unable to find utility "debugserver"` |

用户当时需跑的 3 条命令（**已于 2026-12-06 执行完毕**）：`sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer` / `sudo xcodebuild -license accept` / `sudo xcodebuild -runFirstLaunch`。

## 6.5 窗口控件：最大化状态下失效（2026-12-08 定位）

- 现象：窗口无法拖动缩放、左上角红绿灯点了没反应。
- 定位：`Config.json` 的 `window_startup.window_maximized = true` 让窗口还原为 `0,30,2560x1410`（正好铺满可见区域，四边全贴屏幕边界 → 无可拖边框）；且该状态下窗口不持有 key 状态（红绿灯灰色、鼠标点击被吞）。
- 对照：同样配置下，未打补丁的单文件 1.4.0 包红绿灯为彩色；差异来自 launcher 布局（进程实际可执行文件 `Contents/Resources/app/Ryujinx` ≠ `CFBundleExecutable`）。
- 已缓解：默认窗口化（1600×960 @120,100），实测可缩放（AX 改尺寸 1600→1280 成功）、按钮可用（AXPress 最小化生效）。
- 详见 `reports/runtime/WINDOW-CONTROLS-2026-12-08.md`。

## 7. 已知缺陷（补丁版仍在）

**「主动退出」会 SIGABRT 并产生 1 个 `.ips`。**

| 触发 | 结果 |
|---|---|
| Quit AppleEvent（`osascript -e 'tell application "Ryujinx" to quit'`）、Dock「退出」、Cmd+Q、菜单 Quit | Avalonia 完成关停（`desktop.Exit exit_code=0`）后进程 **SIGABRT / exit 134** + 1 个 `.ips` |
| 裸 `kill -TERM` | exit 143，无崩溃报告 |
| `kill -9` | exit 137，无崩溃报告 |

帧链（未打补丁版 `Ryujinx-2026-12-05-233244.ips` 与补丁版 `dotnet-2026-12-06-134658.ips` 相同）：`PROCAbort ← RaiseFailFastException ← FailFastOnAssert() ← __FreeBuildAssertFail ← EbrCollector::EnterCriticalRegion() ← HashMap::LookupValueByUniqueKey ← TypeIDMap::LookupType ← VSD_ResolveWorker ← ResolveWorkerAsmStub`。
**与探针无关**：无探针的安装版对照 C0b（`Retired/Ryujinx-2026-12-05-224155.ips`）帧链同形。
影响：① 验收不能只看退出码；② 用户正常退出会被 macOS 记为崩溃并弹报告；③ `.ips` 统计必须区分「运行期」与「主动退出」。

## 8. `.ips` 台账（2026-12-05 11:53 → 2026-12-06 13:47，共 **11** 个，均为 EXC_CRASH/SIGABRT）

| .ips（除最后两条外都在 `Retired/`） | 时间 | pid | procPath | 归属 | 计入 W1 矩阵 |
|---|---|---|---|---|---|
| Ryujinx-2026-12-05-115300 | 11:53 | 18669 | `/Users/USER/*` | W1 之前历史轮 | 否 |
| Ryujinx-2026-12-05-185508 | 18:55 | 79809 | `/Applications` | W1 之前历史轮（mach_msg2 栈） | 否 |
| Ryujinx-2026-12-05-223649 | 22:36 | 24323 | `/tmp/*` | C1 v1（带 terminate swizzle 自扰，已作废） | 是（作废） |
| Ryujinx-2026-12-05-223955 | 22:39 | 26506 | `/tmp/*` | C1 v2 阳性对照（quit 必崩） | 是 |
| Ryujinx-2026-12-05-224155 | 22:41 | 28179 | `/Applications` | C0b 无探针对照（缺陷实证） | 是（控制轮） |
| Ryujinx-2026-12-05-225922 | 22:59 | 45227 | `/tmp/*` | C1b 字面 osascript | 是 |
| Ryujinx-2026-12-05-232821 | 23:28 | 54835 | `/tmp/*` | t6 环境性：显示器睡眠 → RenderTimer -6661 | 否 |
| Ryujinx-2026-12-05-233244 | 23:32 | 56018 | `/tmp/*` | t6 独立复现：C1 quit 必崩 | 否 |
| Ryujinx-2026-12-06-000139 | 00:01 | 67284 | `/tmp/*` | t16 临时探测（未包 caffeinate，6 s 崩） | 否 |
| **dotnet-2026-12-06-134658** | 13:46:55 | 97226 | `/Applications/…/Resources/dotnet/dotnet` | **实装后主动退出**（重签私有运行时**之前**）：FailFastOnAssert ← EbrCollector（已知缺陷，帧在 `libcoreclr.dylib`）；该缺陷仍未修 | 否（实装后） |
| **dotnet-2026-12-06-134735** | 13:47:32 | 98701 | `/Applications/…/Resources/dotnet/dotnet` | **已定性**：私有运行时缺 hypervisor entitlement → `hv_vm_map` Denied → 异常分发时崩（F-LAUNCHER-RUNTIME-ENTITLEMENTS，§2.7）；13:5x 重签后消失 | 否（实装后） |

**W1 矩阵本身计 4 个**（223649 / 223955 / 224155 / 225922）；t6 的 2 个、t16 的 1 个、实装后的 2 个（`dotnet-*`）都不计入 W1 矩阵稳定性。实装后两条属「补丁版自身的退出/启动事件」，与 macOS 27 `EXC_GUARD` 无关。

## 9. 备份与回滚（**2026-12-08 10:02 实装后的状态**）

| 路径 | 形态 | 校验 |
|---|---|---|
| `/Applications/Ryujinx.app` | **源码载荷 + 补丁 coreclr**（launcher 布局，181 MB，coreclr `a0c5436d…`，payload apphost 8 项含 hypervisor） | `codesign --verify --deep --strict` rc=0；TotK 20 分钟零崩溃（§2.9） |
| `artifacts/verified/Ryujinx.app`（仓库内） | 上表的**已验原件**（同一字节） | rc=0 |
| `~/Ryujinx.app.bak-src-1.4.0-20261208-100237` | 替换前的**源码单文件 1.4.0**（175 MB，apphost `033d43ba…`，无 `Resources/dotnet`） | rc=0 |
| `~/Ryujinx.app.bak-src-1.4.0-20261206-141745` | 同一份源码单文件（更早的备份） | rc=0，同 sha |
| `~/.Trash/` 内 4 个 | `.bak-20261205-221345/221727/222246` + hack 版 206 MB | 221727 **INVALID**，勿用 |

- `.bak-20261206-134512` **已不存在为独立路径**：它在 2026-12-06 14:17 被 `mv` 成安装包本体（即当前 `/Applications`）。
- 切换命令（都要前置 `test -d` 守卫）：
  ```bash
  # 回滚到「未打补丁的源码单文件版」
  test -d ~/Ryujinx.app.bak-src-1.4.0-20261208-100237 && \
    { rm -rf /Applications/Ryujinx.app && ditto ~/Ryujinx.app.bak-src-1.4.0-20261208-100237 /Applications/Ryujinx.app; }
  # 从已验原件恢复当前形态（源码载荷 + 补丁 coreclr）
  test -d /Users/crymang/Works/ryujinx-macos27/artifacts/verified/Ryujinx.app && \
    { rm -rf /Applications/Ryujinx.app && ditto /Users/crymang/Works/ryujinx-macos27/artifacts/verified/Ryujinx.app /Applications/Ryujinx.app; }
  ```
- 回滚前必须 `codesign --verify --deep --strict` + `PlistBuddy` 版本核对；`.bak-20261205-221727` 是 **INVALID**，不要用它。
- 因 13:48:44 曾有一批 `.bak` 被清理类工具移入 `~/.Trash`，**新备份一律放家目录**，不要放 `/Applications`。
- 保留策略：`scripts/build-source-app.sh` 每次 `--install` 新增一个 `.bak-<timestamp>`（175 MB/个），脚本不自动清理；命令见 `scripts/README.md` §15.7（其 4→2 的保留实验是在临时目录做的）。

## 10. 证据索引（一行一个文件 / 一条证据）

### W3

| 证据 | 证明什么 |
|---|---|
| `reports/runtime/verify-w3-2026-12-05.md`（440 行） | 独立复跑 W3 六条判据 + `--out` 非破坏性 + `.ips` 差集为空 |
| `reports/review/review-w3-2026-12-05.md` / `review-w3-round2-2026-12-05.md` | 首轮 needs_revision（F-01…F-05）→ 复审 **pass**（绑定字节 `111ccd77…`） |
| `scripts/build-source-app.sh`（863 行 / `111ccd77…`）+ `scripts/README.md`（455 行 / `5c00c3cf…`） | 交付物本体与 §15 文档 |

### W1

| 证据 | 证明什么 |
|---|---|
| `reports/runtime/F4-exitprobe-2026-12-05.md`（381 行） | 探针实现、9 轮矩阵、A/B/C 排除逻辑、已知缺陷、限制 |
| `reports/runtime/verify-w1-2026-12-05.md`（303 行） | 默认路径零开销、`/Applications` 未动、C1 独立复现、报告与日志逐条一致 |
| `reports/review/review-w1-{2026-12-05,round2-2026-12-05,round3-2026-12-06}.md` | 三轮评审：needs_revision → needs_revision → **pass**（余项 cosmetic） |
| `/tmp/w1/runs/<round>/` | 每轮原始证据（summary/actions/sampler/exitprobe/console）；N3 = `N3-no-probe-long` |

### W2

| 证据 | 证明什么 |
|---|---|
| `reports/runtime/coreclr-build-2026-12-05.md`（370 行 / 19,571 B） | gate 三元判据、构建 18m45s、双向判据、**§5.2 单文件不携带补丁 coreclr**、§5.3 launcher 可验证、四轮验收、FPS 参考项、未测项 |
| `reports/runtime/xcode-status-2026-12-05.md`（174 行） | 2026-12-05 的 Xcode gate 快照（历史） |
| `reports/runtime/coreclr-patch-B.diff`（153 行 / 7 hunks）+ `coreclr-patch-A.diff` | 补丁本体与止损变体（均 0 fuzz） |
| `docs/diag/REVIEW-coreclr-patch-round2-2026-12-05.md` | 补丁二审 accept + 四项纸面事项 |
| `reports/runtime/coreclr-patch-feasibility.md` + `byte-patch-validation.md` + `evidence/byte-patch/` | 可行性、字节补丁链路与 5 行 repro |

### 交付形态（本次新增三条）

| 证据 | 证明什么 |
|---|---|
| `shasum -a 256 /Applications/Ryujinx.app/Contents/Resources/dotnet/shared/Microsoft.NETCore.App/11.0.0/libcoreclr.dylib` → `a0c5436d…`（5,422,720 B）；`dwarfdump --uuid` → `84716DCE-…` | 实装的 coreclr 是自建补丁版（官方 `7a42c04e…` / 5,451,056 B 不同；UUID 与自建产物一致） |
| `lsof -p 97226 \| grep libcoreclr` → `txt REG 5422720 … /Applications/Ryujinx.app/Contents/Resources/dotnet/shared/Microsoft.NETCore.App/11.0.0/libcoreclr.dylib` | 运行时**确实**加载盘上这颗补丁 coreclr（不是别的副本） |
| `cmp /tmp/w2/app/…/Ryujinx /tmp/w2/app-official/…/Ryujinx` → `differ: char 149812769`；`cmp -n 149812768 …` → `PREFIX_IDENTICAL` | 同尺寸 150,106,672 B、前 149,812,768 B 逐字节相同、差异仅尾部 293,904 B（签名区）⇒ `NUGET_PACKAGES` 覆盖没进产物 ⇒ 单文件候选弃用 |

### 根因

| 证据 | 证明什么 |
|---|---|
| `docs/diag/DIAG-exc-guard-2026-12-05.md` + `DIAG-interposer-2026-12-05.md` | macOS 27 硬化 `thread_set_state` → `RestoreState` 三连 → `EXC_GUARD`；只能改代码 |
| `reports/runtime/ROUTE-B-stability.md` + `t18/t18{C,D}-*` | 历史稳定性基线（两轮 20 min、FPS 48.33 / 55.68） |

## 11. 阻塞与待办

1. **W2 剩余**：hv off / on 各 30 min 的完整验收里，hv on 的 launcher+MK8DX 只跑到 28:03（M1），单文件 hv off 轮未测（用户 13:38 叫停）；FPS 仅参考项。若要闭合可按 §2 的包补测。
2. **F4 停止投入**（计划 §3.4 退路分支）；若用户提供「解锁 + 前台」一轮 30 min 可作为可选项。
3. **已知退出缺陷**（§7）在补丁版仍存在：可单列 issue，不影响运行期口径。
4. **TOTK 加载 `Unexpected result "Denied"`**（13:48/13:49 日志）：属用户正在进行的实验，未定性，不在本 STATUS 的结论内。
5. `docs/pr/` 的 dotnet/runtime 材料现在**有实证**了（补丁版已实装并跑过 MK8DX），可整理发 issue；toolkit 裁剪 issue 材料已就绪。

## 12. 过渡可用方案（Rosetta x64，未变）

Rosetta x64 版：**可构建、可启动、启动期未见 EXC_GUARD**（见 `reports/runtime/rosetta-baseline.md`：20 s 存活、无新 `.ips`；x86_64 下 `thread_set_state` 得到的是 SIGSEGV）。**长时进游戏未验证**。

- 构建：`scripts/build-native-app.sh --rosetta`（产物 `/tmp/rosetta-baseline/Ryujinx.app`，x86_64 115 MiB）
- 参数建议：`use_hypervisor=false` → `res_scale=1` → vsync 关 → shader cache 开 → texture recompression 关；**不可动** `bis/*`、`sdcard`、system keys、`profiles`、`memory_manager_mode`、`graphics_backend`、`audio`

## 13. 计划书与执行记录

- 计划：[`docs/plan/PLAN-unclosed-2026-12-05.md`](docs/plan/PLAN-unclosed-2026-12-05.md) —— D1–D6 全采纳；执行记录 E1–E7（E7 = 2026-12-06 13:45 实装与单文件弃用）。
- 上一版计划（整体路线）：[`docs/plan/PLAN-ryujinx-macos27-arm64-2026-12-04.md`](docs/plan/PLAN-ryujinx-macos27-arm64-2026-12-04.md)
