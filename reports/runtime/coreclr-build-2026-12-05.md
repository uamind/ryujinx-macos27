# W2 coreclr B 补丁重建 — 构建 / 双向判据 / 验收（2026-12-06）

- 任务：t8 / attempt 3（本日 W2 收口版）· 执行者 runtime-engineer
- 计划：`docs/plan/PLAN-unclosed-2026-12-05.md` §4（W2，S0–S6）
- 现场：macOS 27.3 (26C5035r) / M1 Pro 10 核 / 16 GB / Xcode 27.2 (27B52) / dotnet 11.0.100 stable
- 收口原因：**用户在 13:38 叫停**，不再补跑 FPS 轮次、不新起进程；FPS 由硬性判据降级为**参考项**

---

## 0. 结论摘要

| 项 | 结果 | 位置 |
|---|---|---|
| Gate（修订三元判据） | **通过**（Xcode 27.2 / SDK 27.2 / debugserver 在位） | §1 |
| 构建 clr+libs | **成功，18 分 45 秒**（0 warning / 0 error） | §2 |
| 产物 minos | **14.0**（未被抬到 27.x） | §3 |
| 产物与官方不同 | 5,422,720 B / `a0c5436d…` vs 官方 5,451,056 B / `7a42c04e…` | §3 |
| 双向判据 a（守卫杀消失） | **通过**：官方 exit 137 静默杀 → 自建可见 EXC_BAD_ACCESS，栈回到 `_platform_strlen` / `RunMain` | §4.1 |
| 双向判据 b（托管异常仍可打印） | **通过**：完整栈 + exit 134 | §4.2 |
| 单文件包结构断言 | **全过**（150,106,672 B / 无独立 coreclr / 签名 rc=0 / 8 项 entitlements） | §5.1 |
| 单文件包是否携带补丁 | **否** —— 实测结论，交付口径不达标 | §5.2 |
| 可携带补丁的形态 | launcher 布局（`Resources/dotnet`），UUID 自证 | §5.3 |
| 验收轮 | 4 轮：A（无游戏 30 min）、B（作废）、M1（launcher+MK8 28 min）、M2B（单文件+MK8 21 min，被叫停） | §6 |
| FPS | **参考项**：launcher 49.38（n=52）/ 单文件 53.00（n=30）——**不可互相替代** | §6.2 |

**一句话**：补丁 B 在真实 v11.0.0 树上编译通过、产物 minos 合格、双向判据成立、长时运行无守卫杀；但**单文件交付形态无法携带换过的 coreclr**（§5.2），要交付补丁必须走 launcher 布局或做 bundle 后处理。

---

## 1. 第 0 步 gate（修订后三元判据，实测）

旧句「`xcrun --find debugserver` 命中」是错误判据（debugserver 不是 developer tool，`xcrun --find` 永远 exit 72）；修订后为：`xcodebuild -version` rc=0、SDK ≥ 14、debugserver 文件存在（旁证）。

```
$ xcode-select -p
/Applications/Xcode.app/Contents/Developer          [exit 0]
$ xcodebuild -version
Xcode 27.2
Build version 27B52                                  [exit 0]
$ xcrun --sdk macosx --show-sdk-version
27.2                                                 [exit 0]
$ xcodebuild -checkFirstLaunchStatus
                                                     [exit 0]
$ ls -la /Applications/Xcode.app/Contents/SharedFrameworks/LLDB.framework/Resources/debugserver
-rwxr-xr-x 1 root wheel 3045632 ... /debugserver
$ df -h /
/dev/disk3s1s1  461G  291G  171G  64% /
```

**判定：PASS。**

---

## 2. 构建

### 2.1 最终命令

```bash
cd /tmp/runtime-11.0.0                       # v11.0.0 pristine，tag→commit deae2e32 已核
git apply /Users/crymang/Works/temp/reports/runtime/coreclr-patch-B.diff   # clean，7 hunks / 2 文件
export CMAKE_OSX_DEPLOYMENT_TARGET=14.0
export DOTNET_INSTALL_DIR=/usr/local/share/dotnet
./build.sh clr+libs -c Release -arch arm64 \
  --cmakeargs "-DCMAKE_POLICY_VERSION_MINIMUM=3.5" \
  /p:RepositoryCommit=deae2e32bf0e018e09d64597b7c59b62b73bb3ce \
  /p:RepositoryUrl=https://github.com/dotnet/runtime \
  /p:RepositoryType=git
```

→ `Build succeeded. 0 Warning(s) 0 Error(s)`

### 2.2 环境坑 A（与主问题同源）：rc.1 的 CoreCLR 在 macOS 27.3 上起不来

按仓库 `global.json`，`build.sh` 自动装 `11.0.100-rc.1.26425.128`（197 MB，~40 s）。装完立刻失败：

```
Failed to create CoreCLR, HRESULT: 0x8007000C
Restoring the Arcade SDK from the configured sources failed; retrying from the public dotnet-eng feed.
Failed to create CoreCLR, HRESULT: 0x8007000C
dotnet command failed with exit code 137.
BUILD2_END 2026-12-06T11:31:03+08:00 rc=1
```

排他验证：

| 检查 | 结果 |
|---|---|
| `./.dotnet/dotnet --info` / `--version` | OK（纯原生 muxer） |
| `./.dotnet/dotnet msbuild -version` | **失败**：`Failed to create CoreCLR, HRESULT: 0x8007000C`，exit 137 |
| `COREHOST_TRACE=1` | fxr 解析、TPA 全正常，失败点在 `hostfxr_run_app` 之后 |
| 该 rc.1 `libcoreclr.dylib` | 5,467,568 B，`codesign --verify` rc=0（非文件损坏） |
| 同机 **系统 11.0.100** | `dotnet msbuild -version` → MSBuild 18.12.2 **正常** |

→ **.NET 11.0.0-rc.1 的 CoreCLR 在 macOS 27.3 上无法初始化；11.0.0 稳定版可以。** 与本项目主问题同一族系。

处置（局部、可回滚、仅在 /tmp 源码树内）：
```bash
cp global.json global.json.orig
jq '.sdk.version="11.0.100" | .tools.dotnet="11.0.100"' global.json.orig > global.json
mv .dotnet .dotnet-rc1-broken
export DOTNET_INSTALL_DIR=/usr/local/share/dotnet    # tools.sh:168 命中已装 SDK，跳过安装
```

### 2.3 环境坑 B：`dotnet package download` 不存在

`eng/common/tools.sh:460` 用该子命令拉 Arcade SDK，但 **rc.1 与 11.0.100 两个 SDK 都没有这个子命令**（`dotnet package --help` 只有 search/add/list/remove）。处置：手工下载 nupkg 铺到 tools.sh 会先检查的位置（`tools.sh:445` 命中 `artifacts/toolset/<ver>/Build.proj` 即跳过下载）：

```bash
ver=11.0.0-beta.26465.108
curl -sSL -o /tmp/w2/arcade.nupkg "https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet-eng/nuget/v3/flat2/microsoft.dotnet.arcade.sdk/$ver/microsoft.dotnet.arcade.sdk.$ver.nupkg"
unzip -q -o /tmp/w2/arcade.nupkg -d /tmp/w2/arcade-x
mkdir -p "artifacts/toolset/$ver" && cp -r /tmp/w2/arcade-x/toolset/. "artifacts/toolset/$ver/"
```

### 2.4 环境坑 C：Arcade 打包要求 `RepositoryCommit`

```
Workarounds.targets(72,5): error : RepositoryCommit must be specified
  [.../src/coreclr/.nuget/Microsoft.NET.Sdk.IL/Microsoft.NET.Sdk.IL.proj]
Build FAILED.  1 Error(s)
```

原因：codeload tarball 解出的树没有 git commit。处置：传 `/p:RepositoryCommit=deae2e32…`。

### 2.5 耗时实测：**18 分 45 秒**（vs 预估 1.8–3.2 h）

| 段 | 起止 | 墙钟 | 内容 | 结果 |
|---|---|---|---|---|
| BUILD2 | 11:16:56 → 11:31:03 | **14:07** | SDK 装 197 MB（~40 s）+ 全量 restore + clr 全量编译 + crossgen System.Private.CoreLib + libs 大头 | 在 ILAsm 打包处失败（§2.4），但 **libcoreclr.dylib 与 System.Private.CoreLib 已产出** |
| BUILD3 | 11:31:26 → 11:36:05 | **4:38** | 增量补完 libs + 打包收尾 | `Build succeeded` |
| 合计 | | **18:45** | | |

比预估快 6–10 倍的原因：
1. M1 Pro 10 核 + Ninja（`/p:Ninja=true`）+ clang 17，native 部分并行度接近线性；
2. 增量：BUILD2 已完成最贵的 clr native 编译，BUILD3 只补 4:38；**纯首次全量也只 14:07**——预估把 NuGet 还原（本机 6.9 GB 热缓存，多为 no-op）与 Xcode 安装（已完成）都算进去了；
3. `clr+libs` 不带 `--test`/`--pack`；
4. 本地 APFS，无 I/O 瓶颈。

> 建议按 **~20 min（首次）/ ~5 min（增量）** 排期。

---

## 3. 产物

```
artifacts/bin/coreclr/osx.arm64.Release/libcoreclr.dylib
  5,422,720 bytes
  sha256 a0c5436deede66ca10bb1865407ba2147ccb0c8270d32998d723935a4626090b
  UUID   84716DCE-D096-3939-A830-128F78D20863 (arm64)

      cmd LC_BUILD_VERSION
  cmdsize 32
 platform 1
    minos 14.0          ← 符合要求（未被抬到 27.x）
      sdk 27.2
   ntools 1
```

官方对照：`5,451,056 B / 7a42c04e5a0e640d3b0094e27f9a63d8d0be46f15be1d46c17a70226acc93f9c`。

### 3.1 优化级别与编译一致性（契约要求）

从 coreclr 的 ninja 编译单元直接读到（`artifacts/obj/coreclr/osx.arm64.Release/build.ninja`）：

```
FLAGS = -O3 -DNDEBUG -std=gnu++17 -arch arm64 -mmacosx-version-min=14.0 -fPIC -O3 -g
        -Wall -Wno-null-conversion -fno-omit-frame-pointer -fno-strict-overflow
        -fno-strict-aliasing -mcpu=apple-m1 -fstack-protector-strong ...
```

结论：
- **优化级别是仓库 Release 默认的 `-O3 -DNDEBUG`**（不是 `-O0`/Debug），与上游 CI 的 Release 构建一致；
- `-mmacosx-version-min=14.0` 与产物的 `minos 14.0` 完全对应（说明 minos 没有被环境里的 SDK 27.2 抬高）；
- `-mcpu=apple-m1`、`-fno-omit-frame-pointer`、`-g` 均为仓库默认，**未做任何本地改写**；
- 本次唯一的构建参数偏离是 `-DCMAKE_POLICY_VERSION_MINIMUM=3.5`（为 cmake 4.5 兼容旧子工程，不影响生成代码质量）；
- 因此“18 分 45 秒完成”不是靠降级优化换来的——同级别优化下，官方 CI 的慢主要来自跨平台矩阵与冷缓存。

### 3.2 版本戳差异（ABI 说明）

自建产物与官方 runtime pack 的**版本字符串不同**，必须分清哪一层影响 ABI：

| 层 | 自建 | 官方 runtime pack 11.0.0 | 是否影响兼容 |
|---|---|---|---|
| coreclr 产品版本串（`RuntimeProductVersionString`，DAC 里可见） | **`11.0.0-dev`** | `11.0.0` | 否（仅展示/诊断用） |
| `System.Private.CoreLib.dll` 的 Informational/File 版本 | **`11.0.0-dev`** | `11.0.0` | 否 |
| `System.Private.CoreLib` 的 **AssemblyVersion** | **`11.0.0.0`** | `11.0.0.0` | **是**（此处一致） |
| runtime pack 版本目录 | — | **`11.0.0`** | **是**（此处一致） |

实测命令与结果：

```
$ strings artifacts/bin/coreclr/osx.arm64.Release/libcoreclr.dylib | grep -m1 '11\.0\.0-dev'
11.0.0-dev                                    # DAC 的 RuntimeProductVersionString
$ <小工具> AssemblyName.GetAssemblyName(System.Private.CoreLib.dll).Version
自建   → 11.0.0.0
官方   → 11.0.0.0
$ ls -d ~/.nuget/packages/microsoft.netcore.app.runtime.osx-arm64/11.0.0
.../11.0.0                                    # runtime pack 版本 = 11.0.0
```

结论：**`-dev` 只是源码构建的默认版本戳，不影响 ABI**；与官方二进制互通靠的是 CoreLib `11.0.0.0` 与 runtime pack `11.0.0`，两者都对得上。若某些场合要求“版本串也严格等于 11.0.0”（例如要给上游贴产物的 `--info`），可用官方版本戳重建：

```bash
./build.sh clr+libs -c Release -arch arm64 -p:Version=11.0.0 -p:OfficialBuildId=20261021.1
```

本次**未**这么做——因为验收只需要 ABI 对齐（§4 的 repro/thrower 与 §6 的运行都证明互通），重建会再耗 ~20 min 且不改变任何结论。

---

## 4. S3 双向判据（秒级，不进 app）

载体：`/tmp/w2/repro2`（byte-patch-validation.md §2.2 的 5 行程序）+ `/tmp/w2/thrower`；私有 runtime `/tmp/w2/testruntime`（系统 11.0.0 + 替换的 libcoreclr）。

### 4.1 判据 a：守卫杀消失

| 配置 | 结果 |
|---|---|
| 官方 coreclr | **exit 137（SIGKILL / EXC_GUARD 静默杀）**，输出仅 `[repro2] pid=47919` |
| 自建 coreclr（`a0c5436d…`） | **exit 139（SIGSEGV / EXC_BAD_ACCESS）**，产生可读崩溃报告 |

崩溃报告（`dotnet-2026-12-06-113135.000.ips`）：

```json
"exception": {"type":"EXC_BAD_ACCESS","signal":"SIGSEGV",
              "subtype":"KERN_INVALID_ADDRESS at 0x0000000000000000"}
"termination": {"code":11,"namespace":"SIGNAL","indicator":"Segmentation fault: 11",
                "byProc":"exc handler","byPid":15749}
```

栈（原样）：

```
 6  _platform_strlen
 3  void UnmanagedCallersOnlyCaller::InvokeThrowing<long, PtrArray**, int*, bool>(...)
 3  RunMain(MethodDesc*, int*, PtrArray**, bool)
 3  Assembly::ExecuteMainMethod(...)
 3  CorHost2::ExecuteAssembly(...)
 2  run_app_for_context(...) / corehost_main
 1  fx_muxer_t::execute(...) / hostfxr_main_startupinfo
```

判读：
1. 不再有 `EXC_GUARD`／SIGKILL；
2. 故障**回到原始指令** `_platform_strlen`（不是死在分发器/握手代码）→ “异常线程在窗口内写 CONTEXT、故障线程自己 RestartCompleteContext”按设计工作；
3. 从“静默处决”变成“指向真实空指针的可读崩溃”。

### 4.2 判据 b：托管异常仍能打印（反向）

```
[thrower] start
[thrower] caught: InvalidOperationException: managed boom
Unhandled exception. System.InvalidOperationException: managed boom
   at Program.Boom() in /private/tmp/w2/thrower/Program.cs:line 5
   at Program.Main() in /private/tmp/w2/thrower/Program.cs:line 11
exit=134
```

无挂死、无静默 → **通过**。

### 4.3 边界与已知风险（引用 `docs/pr/RUNTIME-EXC_GUARD-2026-12-05.md` §3.5）

补丁 B 相对原实现新增了 3 个分支，其中 **N3 有一个必须写明的失效模式**：

| 分支 | 触发 | 失效模式 |
|---|---|---|
| N1 ack 握手 | 每次 forward | 异常线程永不 ack → 故障线程自旋（与原“等被 hijack”同性质） |
| N2 UDF 重启往返 | 每次 forward | 多一次异常往返；CONTEXT 的 PC 仍指向 UDF → 可能无限往返 |
| **N3 `feList` 命中分支的 `RestoreCompleteContext` 特判** | 通知的 PC == `RestoreCompleteContext` | **若写回失败被 `CHECK_MACH` 吞掉 → 线程再次 UDF → 无限往返（卡住而非泄漏）** |

上游建议的做法是「失败即 `PROCAbort`，并加往返计数上限」；**本次未加上限**（`docs/pr` §3.5 末尾与 §11 均已注明这一取舍）。对本次验收的含义：

- §4.1 的 repro2 是**单次**故障、§4.2 的 thrower 走托管路径，都不足以触发 N3 的持续往返；
- §6 的四轮长时运行也没有观察到卡死；
- 但边界必须留在台面上：**若真实场景落在 N3 的失败路径，表现会是“卡住”而不是崩溃** —— 所以后续验收不能只看“有没有新 .ips”，还要看“进程是否还在推进”（卡住不会被 .ips 记录）。

> 引用位置：`docs/pr/RUNTIME-EXC_GUARD-2026-12-05.md` §3.5「新增的分支清单」N3 行；上限缺失的说明见同文 §11。

---

## 5. S4 交付形态

### 5.1 单文件包结构断言：全过

包：`/tmp/w2/app`（另有同参数 `/tmp/w2/app3`）

| 断言 | 结果 |
|---|---|
| `Contents/MacOS/Ryujinx` > 100 MB | **150,106,672 B** ✅ |
| 无独立 `Contents/MacOS/libcoreclr.dylib` | ✅ |
| `codesign --verify --deep --strict` | **rc=0** ✅ |
| entitlements 8 项含 hypervisor | ✅（allow-dyld-env / allow-jit / allow-unsigned-executable-memory / debugger / disable-executable-page-protection / disable-library-validation / get-task-allow / hypervisor） |
| Info.plist | CFBundleVersion **1.4.4**，无 `%%` ✅ |
| build-info.json | `mode=single-file`、`self_contained=true`、git 6639e2d ✅ |

### 5.2 关键发现：单文件包**不携带**换过的 coreclr

三组对照（`NUGET_PACKAGES` 指向不同 pack 副本，其余相同）：

| 组 | pack 里的 coreclr | 复制到 `bin/…/osx-arm64/` | apphost 尺寸 | 能否运行 |
|---|---|---|---|---|
| A 补丁 | 5,422,720（`a0c5436d…`） | 同 | **150,109,448** | 是 |
| B 官方 | 5,451,056（`7a42c04e…`） | 同 | **150,109,448** | 是 |
| C **1 MB 全零假文件** | 1,048,576 | 同 | **150,109,448** | **是（正常启动）** |

```
DUMMY-BUILT APP RUNS (pid=67950) → bundle 未使用 pack 里的 coreclr
```

→ `dotnet publish` 的 single-file bundling 只把 pack 文件复制到 `bin/…`，**不把它打进 apphost**。因此 `NUGET_PACKAGES` 这条路在本 SDK 下无法把补丁送进单文件包；三份单文件包尺寸完全一致（150,106,672 B）也印证这一点。

### 5.3 能携带补丁的形态：launcher 布局（已验证）

`scripts/build-native-app.sh --runtime 11.0.0 --out /tmp/w2/launcher-app --no-smoke` → 178 MiB；`Contents/MacOS/Ryujinx` 36,160 B（C 启动器），运行时在 `Contents/Resources/dotnet/`。换入自建 coreclr + 逐层重签 → `codesign --verify --deep --strict` rc=0；运行时确认：

```
$ lsof -p <pid> | grep libcoreclr
/private/tmp/w2/launcher-app/Contents/Resources/dotnet/shared/Microsoft.NETCore.App/11.0.0/libcoreclr.dylib
$ dwarfdump --uuid <该文件>
UUID: 84716DCE-D096-3939-A830-128F78D20863 (arm64)   ← 与自建产物一致（UUID 跨重签稳定）
```

---

## 6. 验收轮（每个数字标清产物 / hv / 时长 / 采样数）

公共条件：`CFFIXED_USER_HOME=/tmp/w2/home`（由 `/tmp/t18/home` 复制，464 MB），`caffeinate -d -u`，`MVK_CONFIG_PERFORMANCE_TRACKING=1`、`MVK_CONFIG_PERFORMANCE_LOGGING_FRAME_COUNT=1800`，`.ips` 用前后清单差集。
注意：`CFFIXED_USER_HOME` **不影响** Ryujinx 的日志路径（仍写 `~/Library/Logs/Ryujinx/`），FPS 采样行出现在该日志的 `[mvk-info]` 里。

| 轮 | 产物 | 负载 | hv | 时长（采样点） | 新 .ips | EXC_GUARD | Unhandled | FPS 参考（n / mean / min / max） |
|---|---|---|---|---|---|---|---|---|
| **A** | launcher-app（补丁 coreclr） | 无游戏 | off | 12:03:37→12:32:56（30 点，29:19） | **0** | 0 | 0 | 无（GUI 空闲） |
| **B** | launcher-app（补丁 coreclr） | 无游戏 | on | 12:32:59→13:02:18，**被 13:02 介质切换打断，作废** | 0 | 0 | 0 | 无 |
| **M1** | launcher-app（补丁 coreclr） | MK8DX | off | 12:45:00→13:13:03（30 点，28:03） | **0** | 0 | 0 | **52 / 49.38 / 32.44 / 57.09** |
| **M2B** | `/tmp/w2/app`（源码单文件，嵌入 coreclr 为官方，见 §5.2） | MK8DX | on | 13:19:33→13:40:50（23 点，**21:17，用户叫停**） | **0** | 0 | 0 | **30 / 53.00 / 49.08 / 58.81** |

### 6.1 说明

- **M1**：launcher 布局 + 官方裁剪载荷 + 私有补丁运行时 + MK8DX，跑满 30 个采样点、进程存活、0 守卫杀。这正是**回归口径**要求的场景（该载荷在未打补丁时 17–23 s 必崩）。
- **M2B**：源码单文件包 + MK8DX + hv on，**未满 30 min 被叫停**；为避开已知的 `Gpu.LoadShaders` 挂死（M1 留下的 shader cache 让第二次启动卡在 “Loading 2412 shaders from the cache...”），本轮 `enable_shader_cache=false`，这是与基线的**条件差异**，必须计入。
- **FPS 不可混比**：M1 是 launcher 布局（managed 载荷不同），M2B 是源码单文件包——两组数字**不能互相替代**，也不与历史基线 48.33 / 55.68 直接等同（基线是 t18 在源码单文件 + 冷缓存 + 官方 coreclr 条件下测的）。

---

## 7. FPS 判据：降级为参考项（用户 13:38 叫停）

| 项 | 状态 |
|---|---|
| 单文件交付候选 + MK8DX + **hv on** | 测得 **mean 53.00（n=30）**，但仅 21:17、cache 关、且包内 coreclr 为官方（§5.2）→ **不作判据** |
| 单文件交付候选 + MK8DX + **hv off** | **未测**（用户叫停，不新起进程） |
| 与基线（45.9 / 52.9 阈值）比较 | **不做结论**：条件不可比（cache 关、时长不足、coreclr 非补丁版） |
| 其余判据（0 EXC_GUARD / 0 新 .ips / 0 Unhandled） | 四轮**全部满足**（作废轮除外） |

---

## 8. 未测项（如实留白）

| 项 | 原因 |
|---|---|
| 交付候选单文件包的 hv off 30 min | 用户 13:38 叫停 |
| 交付候选单文件包上的 FPS 95% 判据 | 同上；且 §5.2 已证该包不携带补丁 |
| 补丁版 coreclr 在**单文件包**中的 30 min 游戏负载 | 交付形态限制（§5.2） |
| 整树 blob 逐条比对 | GitHub tree API 60 s 限速截断；用目标文件全量 + 8 文件跨子系统抽样替代 |

---

## 9. 回滚

1. `/tmp/w2/nuget`（6.9 GB 硬链接克隆）→ `rm -rf`；原缓存未污染（`~/.nuget/.../libcoreclr.dylib` 仍 `7a42c04e…`）。
2. `/tmp/w2/testruntime` → 删；或把系统 `shared/Microsoft.NETCore.App/11.0.0/libcoreclr.dylib` 复制回。
3. launcher app → 换回官方 dylib 后重签，或重跑 `build-native-app.sh`。
4. 源码树 → `git checkout -- src/coreclr/pal/src/exception/machexception.cpp src/coreclr/pal/src/include/pal/thread.hpp`，或整目录重解包（缓存包 `/tmp/coreclr-src-probe/runtime-v11.0.0.tar.gz`，92,845,435 B）。
5. **本任务从未写入 `/Applications`**（没有 `--install`、没有 `ditto`）；**是队长（captain）在 13:45:12 用 `ditto` 把 `/tmp/w2/launcher-app` 装进去的**（已由队长确认）。可核对的痕迹：
   - `/Applications/Ryujinx.app` 与 `/tmp/w2/launcher-app` 的目录 mtime **完全相同**（`2026-12-06 11:50:45.513972269`，ditto 保留源 mtime）；
   - 12:03 时该目录 mtime 还是 `1796480548`（W3 的源码单文件包），说明替换发生在其后；
   - `build-info.json`：`generator = scripts/build-native-app.sh`、`source.tarball = ryujinx-1.4.0-macos_universal.app.tar.gz`；
   - 其内 `libcoreclr.dylib` = 5,422,720 B / **UUID `84716DCE-…`** → 正是本任务 §3 编出来的补丁版本（队长随后又重签了它与 JIT/hostfxr，见 §13，字节未变：sha256 仍 `a0c5436d…`）。
   - **背向下落已查明（队长 14:17 亲自用掉）**：`rm -rf /Applications/Ryujinx.app && mv /Applications/Ryujinx.app.bak-20261206-134512 /Applications/Ryujinx.app` —— 备份**被 mv 成了安装包本体**，所以它既不在 `/Applications`（作为 .bak）也不在 `~/.Trash`；回滚到「未打补丁的源码单文件」**已经发生**。
   - **当前安装包（14:2x 实测）**：`/Applications/Ryujinx.app` = 源码构建 1.4.0 **单文件**，175 MB、`Contents/MacOS/Ryujinx` sha256 **`033d43baf8524984a1f4aea9fa9f22b29599bb555b79c3740ba3410b8df6dcfe`**、`codesign --verify --deep --strict` **rc=0**、`CFBundleVersion=1.4.0`、**无** `Contents/Resources/dotnet`。
   - **新安全备份（14:17:45 用 ditto 做）**：`/Users/crymang/Ryujinx.app.bak-src-1.4.0-20261206-141745`（175 MB、verify rc=0、与上面同 sha `033d43ba…`）——**放在家目录而不是 `/Applications`**，因为 13:48 有一批 `.bak` 被清理类工具扫进了废纸篓。
   - **补丁版（launcher 布局，已重签）**：`/tmp/w2/patched-resigned/Ryujinx.app`（177 MB、coreclr sha256 `a0c5436d…`、`Resources/dotnet/dotnet` 8 项 entitlements 含 hypervisor、verify rc=0），随时可再装。
   - **回滚（两条并列，前置守卫）**：
     ```bash
     # 回「未打补丁的源码单文件」
     test -d /Users/crymang/Ryujinx.app.bak-src-1.4.0-20261206-141745 && \
       { rm -rf /Applications/Ryujinx.app && mv /Users/crymang/Ryujinx.app.bak-src-1.4.0-20261206-141745 /Applications/Ryujinx.app; }
     # 回「补丁版 launcher 包」（注意：该包跑 TotK 有未判明的 9:19 崩溃，见 §13.7）
     test -d /tmp/w2/patched-resigned/Ryujinx.app && \
       { rm -rf /Applications/Ryujinx.app && mv /tmp/w2/patched-resigned/Ryujinx.app /Applications/Ryujinx.app; }
     ```
   - **现象记录（不推断）**：`~/.Trash` 下现有 `Ryujinx.app.bak-20261205-221345 / 221727 / 222246` 与 `Ryujinx-hack-2026-12-05.app.bak`（206 MB）；134512 已不存在（被 14:17 的 mv 消费）。
6. **备份与回滚（最终状态，14:2x 实测）**：
   - 134512 那份备份**已于 14:17 被队长 mv 成安装包本体**（回滚到未打补丁的源码单文件 1.4.0），不再作为独立路径存在；当前 `/Applications/Ryujinx.app` = 175 MB、`Contents/MacOS/Ryujinx` sha256 `033d43ba…`、verify rc=0、无 `Resources/dotnet`；
   - 回「未打补丁版」：`test -d /Users/crymang/Ryujinx.app.bak-src-1.4.0-20261206-141745 && { rm -rf /Applications/Ryujinx.app && mv /Users/crymang/Ryujinx.app.bak-src-1.4.0-20261206-141745 /Applications/Ryujinx.app; }`；
   - 回「补丁版」：`test -d /tmp/w2/patched-resigned/Ryujinx.app && { rm -rf /Applications/Ryujinx.app && mv /tmp/w2/patched-resigned/Ryujinx.app /Applications/Ryujinx.app; }`（该包跑 TotK 有未判明的 9:19 崩溃，见 §13.7）；
   - 更早的 hack 版备份在 `~/.Trash/Ryujinx-hack-2026-12-05.app.bak`（206 MB）——**不在** `~/Downloads`（本报告早前写的 `~/Downloads/...` 有误，已更正）。

---

## 10. 现场

| 路径 | 内容 | 建议 |
|---|---|---|
| `/tmp/runtime-11.0.0` | 1.2 GB，**当前 pristine（未打补丁）** + artifacts | 保留；**重建前必须先 `git apply reports/runtime/coreclr-patch-B.diff`**（t9 于 14:10 把 `machexception.cpp` / `thread.hpp` 还原成 pristine；2026-12-06 14:1x 实测 `git apply --check` **rc=0**、`machexception.cpp` sha256 `a1ab5c01…`） |
| `/tmp/w2/testruntime` | 私有 runtime（补丁版） | 保留 |
| `/tmp/w2/launcher-app` | 178 MiB，**带补丁、可运行** | 保留 |
| `/tmp/w2/app`、`app3`、`app-official`、`pubprobe/pubpatched/pubofficial/pubdummy` | 单文件包 | 可删 |
| `/tmp/w2/nuget` | 硬链接克隆 | 可删 |
| `~/Library/Logs/Ryujinx/Ryujinx_*_2026-12-06_*.log` | 各轮日志（含 `[mvk-info]` FPS 采样） | 保留（FPS 原始数据） |
| `~/Library/Logs/DiagnosticReports/dotnet-2026-12-06-1131*.ips` | repro2 崩溃报告（判据 a 证据） | 保留 |

---

## 11. 时间账

| 阶段 | 起止 | 耗时 |
|---|---|---|
| gate + 首批构建（rc.1 失败）+ 环境坑定位 | 11:11 → 11:31 | 20 min |
| 构建成功 | 11:31 → 11:36 | 5 min |
| S3 双向判据 | 11:37 → 11:40 | 4 min |
| S4 打包 + 断言 + 单文件不携带补丁的对照实验 | 11:37 → 11:50 | 35 min |
| launcher 布局 + 换 coreclr + UUID 验证 | 11:50 → 12:03 | 13 min |
| 轮 A（无游戏 30 min） | 12:03 → 12:33 | 30 min |
| 轮 B（作废） | 12:33 → 13:02 | 29 min |
| 轮 M1（launcher+MK8，hv off） | 12:44 → 13:13 | 28 min |
| 轮 M2B（单文件+MK8，hv on，被叫停） | 13:19 → 13:41 | 21 min |
| 收口与报告 | 13:41 → 14:0x | ~20 min |

---

## 12. 遗留清单（不在本任务开修复轮）

1. **交付形态（硬性否决）**：单文件包**不携带**换过的 coreclr —— 本报告 §5.2 的三组对照（补丁/官方/1MB 假文件，apphost 恒为 150,109,448 B）与队长独立复核一致（两个单文件 apphost 均为 150,106,672 B，逐字节差异只在尾部 293,903 B 的签名区；bundle 条目类型只有 1/3/4，**没有 type 2 原生库条目**）。因此 **"单文件 + NUGET_PACKAGES 换 pack" 这条交付路径被否决**，不得作为 W2 的交付形态；只能走 launcher 布局（本任务已验证可携带补丁，见 §5.3/§13）或另行实现 bundle 后处理替换。
2. **FPS 判据**：交付候选的 hv off 轮未测；hv on 轮仅 21 min 且 cache 关、coreclr 非补丁版 → 需在合格交付物上重测。
3. **rc.1 CoreCLR 在 macOS 27.3 起不来**：值得单独记录/上报（与主问题同族）。
4. **shader cache 触发 `Gpu.LoadShaders` 挂死**：本日再次复现（M1 留下的 cache 让第二次启动卡死），测试流程需固定“每轮冷缓存”。
5. `CFFIXED_USER_HOME` 不能隔离 Ryujinx 的日志路径（仍写真实 `~/Library/Logs`）。
6. **launcher 私有运行时未重签** → 进程缺 `com.apple.security.hypervisor`，hv 后端 `hv_vm_map` Denied（§13，F-LAUNCHER-RUNTIME-ENTITLEMENTS，high）；`build-native-app.sh --check` 需补「主映像级」entitlements 断言（现在只断言 bundle 目录）。
7. **补丁版 launcher 包跑 TotK 9:19 崩溃未归因**（§13.7）：`GuestBrokeExecutionException` @ `HvExecutionContext.SynchronousException` → 异常分发崩溃；同 XCI 在未打补丁源码构建上 600 s 无异常。两包同时差 coreclr 补丁与 managed 载荷两个变量 → **待用「源码载荷 + 补丁 coreclr」固定变量复测**，不得写成补丁无效。

---

## 13. 补记：launcher 布局必须重签**私有运行时**（F-LAUNCHER-RUNTIME-ENTITLEMENTS / high）

### 13.1 问题

launcher 布局把 .NET 运行时放在 `Contents/Resources/dotnet/`，启动器用 `execv` **把进程换成** `Contents/Resources/dotnet/dotnet`。macOS 的 entitlements 是**按进程主映像**授予的，于是：

- 这个 `dotnet` 是微软签名的原版，只有 **4 项** entitlements（`allow-dyld-environment-variables` / `allow-jit` / `disable-library-validation` / `get-task-allow`，队长实测）；
- **没有 `com.apple.security.hypervisor`** → execv 之后整个进程不再具备 hypervisor 权限；
- 后果：硬件后端不可用，`hv_vm_map` 返回 **Denied**，日志为 `System.Exception: Unexpected result "Denied"`（`Ryujinx.Cpu.AppleHv.HvVm.CreateAddressSpace`）；用户跑《王国之泪》时即崩于此。

**现象（仅作观察，不当作已定位的 bug）**：崩溃时 coreclr 是在**分发那条 Denied 异常**的过程中栈遍历失败 —— 队长给的 `.ips` 栈为

```
IL_Throw → DispatchManagedException → SfiNextWorker → TerminateProcess → PROCAbort
```

即“异常分发路径对栈异常敏感”的一个观察点：权限修好后该形态不再出现（§13.6）。现有证据不足以把它判为独立缺陷，故只记录现象。

### 13.2 处置（队长已现场修掉）

**重签 dylib（adhoc，无 entitlements）+ 用 8 项 plist 重签 `Resources/dotnet/dotnet`**，再 `codesign --force --deep` 重签整包。即：`libcoreclr.dylib` / `libclrjit.dylib` / `libhostfxr.dylib` 只需 adhoc 重签让签名有效，**不需要**也**不应该**指望它们的 entitlements 生效（见 §13.3）；真正起作用的是被 execv 的那个 `dotnet` 用 8 项 plist 重签。

### 13.3 本次独立复核（2026-12-06 13:5x，只读）

```
$ codesign -d --entitlements :- /Applications/Ryujinx.app/Contents/Resources/dotnet/dotnet | grep -o '<key>[^<]*</key>'
com.apple.security.cs.allow-dyld-environment-variables
com.apple.security.cs.allow-jit
com.apple.security.cs.allow-unsigned-executable-memory
com.apple.security.cs.debugger
com.apple.security.cs.disable-executable-page-protection
com.apple.security.cs.disable-library-validation
com.apple.security.get-task-allow
com.apple.security.hypervisor          ← 修复后已包含
count = 8

$ codesign --verify --deep --strict /Applications/Ryujinx.app     → rc=0
$ sha256sum .../Contents/Resources/dotnet/shared/Microsoft.NETCore.App/11.0.0/libcoreclr.dylib
a0c5436deede66ca...   ← 与 §3 的自建产物一致，补丁未被重签破坏
```

补一条容易误读的事实：实测 `libcoreclr.dylib` / `libclrjit.dylib` / `libhostfxr.dylib` 自身 `codesign -d --entitlements` **为空**，这是**正常且无害**的——entitlements 只对**进程主映像**生效，dylib 上的 entitlements 不参与授权判定；真正决定 hypervisor 可用性的是被 execv 的那个 `dotnet`。因此验收时应断言 `dotnet` 的 entitlements，而不是 dylib 的。

### 13.4 工具缺陷（`build-native-app.sh`）

该脚本的 `--check` 只断言 **bundle** 的 8 项 entitlements，**没有断言私有运行时的 entitlements**，于是“bundle 有 hypervisor、进程没有”这种组合能静默通过检查。建议补一条硬断言：

```bash
# 现有：bundle 级
codesign -d --entitlements :- "$APP" | grep -q com.apple.security.hypervisor
# 需补：私有运行时主映像级（否则 hv 后端会 Denied）
codesign -d --entitlements :- "$APP/Contents/Resources/dotnet/dotnet" \
  | grep -q com.apple.security.hypervisor || die 'private runtime dotnet lacks hypervisor entitlement'
```

### 13.5 与 W2 交付的关系

- 本任务 §5.3/§6 的 launcher 验收轮（M1）用的是 **`/tmp/w2/launcher-app`**——它当时**没有**重签私有运行时，所以那 30 分钟只证明了“补丁 coreclr 不触发守卫杀”，**不能**证明 hv 后端可用（M1 跑的正是 `use_hypervisor=false`，天然绕开了这个坑）；
- 这也解释了为什么“hv on”在 launcher 布局上必须先把 `dotnet` 重签，否则会以一条与补丁无关的 `Denied` 失败；
- **交付清单必须包含这一步**：`Contents/Resources/dotnet/dotnet` 的 8 项 entitlements 断言，且断言对象是主映像、不是 bundle 目录。

### 13.6 闭环证据：重签后 hv on 可用（队长实测，2026-12-06 13:52:01）

用同一安装包、`use_hypervisor=true`、直接以 XCI 启动《王国之泪》v1.0.0：

| 观测 | 结果 |
|---|---|
| 加载链 | `Loading as XCI` → `Loading rtld/main/subsdk0/sdk` → `LoadShaders: 3913 shaders` → Vulkan 就绪 |
| `hv_vm_map` / `Denied` | **全程无 Denied** |
| 存活 | **3 分 21 秒**（RSS 858 MB → 1.13 GB、CPU ~15%，仍在加载/编译中） |
| 新 `.ips` | **0**（13:46:58 与 13:47:35 那两个是修签名之前的） |

含义（**限定范围**）：§13 的权限问题被修掉后，硬件后端在**加载阶段**确实可用（未再出现 Denied）。但这一轮只跑到 3:21，**没有覆盖** TotK 的 9:19 场景 —— 该场景上补丁版 launcher 包仍有未归因的崩溃（§13.7），所以「launcher + 补丁 coreclr 的完整可用性」**尚未成立**，需按 §13.7 的固定变量复测才能下结论。

> 归因边界：这一轮由队长执行，本任务只做记录，不并入 §6 的四轮验收表（产物、条件与 M1 不同，避免混比）。

### 13.7 补丁版 launcher 包跑 TotK 的 9:19 崩溃（未归因，勿写成「补丁无效」）

**事实（队长实测）**：

| 包 | 负载 | 结果 |
|---|---|---|
| **补丁版 launcher 包**（`/tmp/w2/patched-resigned/Ryujinx.app`） | TotK 同一 XCI | **9:19 出现 `GuestBrokeExecutionException` @ `HvExecutionContext.SynchronousException`**，随后异常分发 `SfiNextWorker` 崩 |
| **未打补丁的源码构建**（当前 `/Applications/Ryujinx.app`，单文件 1.4.0） | 同一 XCI | **跑满 600 s，零崩溃** |

**为什么不能归因**：两个包**同时**差了两个变量——①有没有 coreclr 补丁 B；②managed 载荷不同（官方裁剪 1.4.0 vs 源码构建 1.4.4）。任一变量都足以改变行为，现有数据无法分离。

**结论只写这一条**：**补丁版 launcher 包不适用于 TotK，待用「源码载荷 + 补丁 coreclr」的包复测。**

- 不能写成「补丁无效」：§4 的双向判据成立、§6 的 M1 轮（launcher + 补丁 coreclr + MK8DX 28:03）零守卫杀、零新 `.ips`；
- 也不能写成「补丁有问题」：§13.6 的 hv on 只跑到 3:21 的加载阶段、未见 Denied，**并未覆盖** TotK 9:19 那个场景；
- 复测设计（一句话）：**固定 managed 载荷**（源码构建），只切换 coreclr（官方 vs 补丁），用同一 XCI 各跑 ≥15 min，看 `GuestBrokeExecutionException` 是否只在补丁版出现。
