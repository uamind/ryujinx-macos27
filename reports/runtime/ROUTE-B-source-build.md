# 路线B · 用 .NET 11 源码构建原生 arm64（t4）

- 任务：t4（attempt d23f330b-c269-4f7d-8b33-f8b9ce736902）· 负责人 runtime-engineer
- 日期：2026-12-05
- 机器：M1 Pro / 16 GiB / macOS 27.3（26C5035r）/ SIP disabled · SDK 11.0.100 · CommandLineTools(clang 17)

## TL;DR

**路线B 可行。** 源码（commit `6639e2de`）改 net11.0 后 `dotnet publish -r osx-arm64 --self-contained -p:PublishSingleFile=true` **0 warning / 0 error** 通过；用仓库自带 `distribution/macos/create_app_bundle.sh` 组装 .app、8 项 entitlements、adhoc 签名，`codesign --verify --deep --strict` 通过；启动横幅为 `Ryujinx Version: 1.4.0+6639e2d` / `.NET Runtime: .NET 11.0.0`；进入 Mario Kart 8 Deluxe 实测 **52–55 FPS**、CPU ~110%、无新 .ips。

三个必须知道的坑（都已在本次踩掉并给出解法）：

| # | 坑 | 现象 | 解法 |
|---|---|---|---|
| 1 | `global.json` 钉死 SDK 10.0.301（rollForward=latestFeature） | SDK 11.0.100 被拒绝，dotnet 命令报找不到 SDK | 把 global.json 改成 11.0.100 |
| 2 | 现有 30 MB shader cache（官方 1.4.0 生成）与源码构建不兼容 | **卡死在 Gpu.LoadShaders**：没有 "Shader cache loaded."，CPU ~1%，不崩不退，看起来像死机 | 把 `games/<titleid>/cache/shader` 挪走（会重建）；这是上游缺陷：版本不匹配应当重建而是挂死 |
| 3 | 显示器休眠时 Avalonia.Native RenderTimer 起不来 | `System.InvalidOperationException: Avalonia.Native was not able to start the RenderTimer. Native error code is: -6661` → 未捕获异常退出 | 跑前 `caffeinate -d -u` 保持显示唤醒 |

另：本构建**仍受 EXC_GUARD 影响**（.NET 11 运行时的 macOS 27 thread_set_state 硬化，见 t1）。本次跑通用的是 `PAL_MachExceptionMode=7`；受坑 2 干扰，**没有在该构建上单独复现"无 knob 的 EXC_GUARD"**（先卡在缓存），这一点列在待办。

## 1. 版本与环境

| 项 | 值 |
|---|---|
| 仓库 | https://git.ryujinx.app/Ryubing/Ryujinx.git（302 到 /projects/Ryubing/Ryujinx） |
| commit | `6639e2de53d2fbd4666ce26fb086723a34d2f702` · 2026-12-01 03:56 · "infra: Stop double-building Mac" |
| SDK | 11.0.100（`/usr/local/share/dotnet`），运行库 Microsoft.NETCore.App 11.0.0 |
| 目标框架 | net11.0（原 net10.0） |
| 依赖还原 | nuget.org 正常，全部项目 restore 成功（含 source generator 的 netstandard2.0） |

## 2. 可复现步骤

```bash
cd build/t4
git clone https://git.ryujinx.app/Ryubing/Ryujinx.git
cd Ryujinx

# (1) SDK 门禁：11.0.100
cat > global.json <<'JSON'
{ "sdk": { "version": "11.0.100", "rollForward": "latestFeature" } }
JSON

# (2) TFM：net10.0 -> net11.0（1 个 props + 2 个 csproj，共 4 行 diff）
sed -i 's|<TargetFramework>net10.0</TargetFramework>|<TargetFramework>net11.0</TargetFramework>|' \
  Directory.Build.props \
  src/Ryujinx.Audio.Backends.Apple/Ryujinx.Audio.Backends.Apple.csproj \
  src/Ryujinx.Graphics.RenderDocApi/Ryujinx.Graphics.RenderDocApi.csproj

# (3) 还原 + 单文件自包含发布（关裁剪，见 §5）
dotnet restore src/Ryujinx/Ryujinx.csproj -r osx-arm64
REV=$(git rev-parse --short HEAD)
dotnet publish src/Ryujinx/Ryujinx.csproj -c Release -r osx-arm64 --self-contained true \
  -p:PublishSingleFile=true -p:PublishTrimmed=false -p:DebugType=embedded \
  -p:UseSharedCompilation=false -p:Version=1.4.0 -p:SourceRevisionId=$REV \
  -o ../publish

# (4) 组装 + 签名（仓库自带脚本，用仓库 entitlements.xml）
cd distribution/macos
./create_app_bundle.sh ../../../publish ../../../app "entitlements.xml"

# (5) 启动（显示保持唤醒；关键 knob 见 t1/t8）
caffeinate -d -u -t 600 &
PAL_MachExceptionMode=7 ../../../app/Ryujinx.app/Contents/MacOS/Ryujinx \
  "/Volumes/Ventoy/Games/[XCI][Mario Kart 8 Deluxe][3.0.1][1G+1U+1D][11.24 GB].xci"
```

## 3. 实测结果

| 环节 | 结果 | 证据 |
|---|---|---|
| restore | 全部项目成功 | build/t4/evidence/restore.log |
| publish（single-file, self-contained） | **RC=0，0 warning / 0 error**；产物 Ryujinx 150,093,016 B，Mach-O 64-bit arm64 | build/t4/evidence/publish.log |
| 组装 | app 175 MB；Frameworks 9 个 dylib（含 libMoltenVK/libSDL3/libSkiaSharp/libarmeilleure-jitsupport） | build/t4/app/Ryujinx.app |
| 签名 | `codesign --verify --deep --strict` rc=0；entitlements 8 项（allow-jit/unsigned-exec-mem/dyld-env/disable-library-validation/disable-exec-page-protection/debugger/get-task-allow/hypervisor） | 命令输出 |
| 启动横幅 | `Ryujinx Version: 1.4.0+6639e2d` · `.NET Runtime: .NET 11.0.0` · macOS 27.3.0 (Arm64) | evidence/run-gui-only.log |
| GUI 冒烟 | 45 s 存活，CPU 1.1–2.0%，RSS ~250 MB，无异常 | evidence/run-gui-only.log |
| 进游戏（清空 shader cache 后） | 3.7 s 缓存加载完成 → 5.0 s SurfaceFlinger 建层 → 9.6 s StartSixAxisSensor；**实测 52–55 FPS**（MoltenVK 统计，n=13，min 28.02 为启动瞬间，稳态 52→54.8），CPU ~110%，RSS 1.2–1.5 GB | evidence/run-gameplay-fps.log（含 `Performance statistics` 行） |
| 崩溃 | 该次运行**无新 .ips、无 Unhandled exception** | 同上 |

补充 .ips 记账：本轮所有 t4 运行只产生 **1 份** @@B@@.ips@@B@@ —— @@B@@Ryujinx-2026-12-05-115300.ips@@B@@（pid 18669，EXC_CRASH），来自坑 3 的 RenderTimer -6661 未捕获异常；进游戏那次没有。11:40 之后目录里其余 .ips 属其它成员的实验（private/var 临时 Ryujinx 拷贝、probe_x86、defaults、gtimeout）。

## 4. 三个坑的定位过程（含反证）

1. **缓存挂死**
   - 现象：两次不同打包形态（单文件自包含 / 框架依赖 `Ryujinx.dll`）都停在 `Loading 1570/1675 shaders from the cache...`，此后无 "Shader cache loaded."，CPU 掉到 0.5–13%，主线程在 NSApplication 事件循环空转，GPU.MainThread 在 cond_wait，guest 线程已建但不动。
   - 反证：把 `games/0100152000022000/cache/shader`（30 MB）挪走后同一二进制立刻 3.7 s 加载完成并进游戏；随后把缓存原样还原。
   - 结论：不是超时/硬件问题，是**旧缓存（官方 1.4.0 生成）与本构建的 shader cache 版本握手失败后挂死**，属上游缺陷（应识别版本不匹配并重建）。
2. **RenderTimer -6661**：第一次无 caffeinate 的启动在 0.7 s 抛 `InvalidOperationException: Avalonia.Native was not able to start the RenderTimer. Native error code is: -6661`（栈顶 Avalonia.AppBuilder.SetupUnsafe → Program.Main line 195），进程退出。显示唤醒后不再出现。
3. **global.json**：仓库钉 10.0.301，`rollForward=latestFeature` 不跨大版本，11.0.100 不被接受；改版本号即可，无其它副作用。

## 5. 附带发现：PublishTrimmed 是官方 macOS 包 toolkit 残缺的开关

- `src/Ryujinx/Ryujinx.csproj:34` 硬编码 `<PublishTrimmed>true</PublishTrimmed>`，所以：
  - 框架依赖发布会直接报 `NETSDK1102: Optimizing assemblies for size is not supported for the selected publish configuration`（必须显式 `-p:PublishTrimmed=false` 才能出 `Ryujinx.dll` 形态）；
  - 官方 macOS 载荷里 CommunityToolkit.Mvvm 被裁掉 `PropertyChanging`（t9 的缺陷）就来自这里——**根因是仓库自己开了裁剪**，与打包脚本无关。
- 本次发布的单文件版**显式关掉裁剪**（`-p:PublishTrimmed=false`），因此不需要像 t3 那样替换 toolkit DLL 也能正常建窗口；代价是个头略大（150 MB 主程序）。

## 6. 与 t3（官方载荷重打包）对比

| 维度 | t3 重打包 | t4 源码构建 |
|---|---|---|
| 输入 | 官方 tar.gz 载荷 + 内置 .NET 11 | 源码 commit 6639e2d + SDK 11.0.100 |
| 主要工作量 | bundle 解包/程序集分流/runtimeconfig/裁剪 DLL 替换 | 改 4 行 TFM/SDK + 标准 publish |
| 运行时 | .NET 11.0.0 | .NET 11.0.0（自包含） |
| 进游戏帧率 | 50–53 FPS（t2 run3，含同机负载） | 52–55 FPS（本次，同机负载） |
| 独立坑 | toolkit 裁剪 DLL 需替换 | global.json、旧 shader cache 挂死、RenderTimer -6661 |
| 可维护性 | 依赖官方二进制 | 可改代码、可打补丁（对接 t8/t10 的 coreclr 路线） |

## 7. 待办

1. 用源码构建 + 空 cache 跑 20–30 分钟，确认稳定性与 1% low 帧率。
2. 补测**无 `PAL_MachExceptionMode`** 时源码构建的崩溃签名（本次被缓存挂死挡住）。
3. 测 `use_hypervisor=true` 在源码构建下的表现（t2 期间外部采样未看到 AppleHv 帧，需确认开关是否真生效）。
4. 上游 issue：shader cache 版本不匹配导致 LoadShaders 挂死（应重建而非阻塞）。
5. Info.plist 的 `%%RYUJINX_BUILD_VERSION%%` / `%%RYUJINX_BUILD_GIT_HASH%%` 占位符未替换（create_app_bundle.sh 不替换），cosmetic，但影响"关于"显示。

## 8. 证据清单

| 路径 | 内容 |
|---|---|
| build/t4/Ryujinx/ | 源码 clone（4 行改动，见 evidence/source-diff.patch） |
| build/t4/evidence/source-diff.patch | global.json + 3 个 csproj/props 的完整 diff |
| build/t4/evidence/restore.log · publish.log · publish-fd.log | 还原与两种发布日志 |
| build/t4/evidence/run-gui-only.log | 启动横幅 + GUI 冒烟 |
| build/t4/evidence/run-gameplay-fps.log | 进游戏 + MoltenVK FPS 统计（52–55） |
| build/t4/evidence/run-stall-old-cache.log | 旧缓存挂死现场 |
| build/t4/evidence/run-fresh-cache.log | 清空缓存后正常 boot 的对照 |
| build/t4/evidence/run-rendertimer-6661.log | 显示休眠导致 RenderTimer -6661 |
| build/t4/app/Ryujinx.app | 组装+签名后的产物（175 MB，arm64，adhoc） |
| build/t4/publish/ · publish-fd/ | 单文件自包含 / 框架依赖 两种发布输出 |
