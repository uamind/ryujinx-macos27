# Ryujinx 原生 arm64 打包脚本

一条命令把**官方** `ryujinx-1.4.0-macos_universal.app.tar.gz` 重建成能在 macOS 27 / Apple Silicon 上真正运行的 `Ryujinx.app`。

- 实测环境：macOS 27.3 (26C5035r) · M1 Pro · SIP disabled · .NET 11.0.0
- 产物：内置 .NET 11 私有运行时 + 自写 C 启动器 + 官方托管载荷，adhoc 签名，arm64 原生
- 参考计划：`docs/plan/PLAN-ryujinx-macos27-arm64-2026-12-04.md`

---

## 1. 为什么需要重建

官方 macOS 包不是「一个 .app 目录 + 一堆 DLL」：

| 事实 | 证据 |
|---|---|
| 官方 tar.gz 只有 22 个文件，没有独立 DLL 目录 | `tar tzf` |
| `Contents/MacOS/Ryujinx` 是 .NET **单文件 bundle**（v6，245 个 entry，243 个托管程序集） | `COREHOST_TRACE=1` 输出 `Detected Single-File app bundle` |
| 官方包内嵌 .NET 10 运行时，在这台机器上无法创建 CoreCLR | `Failed to create CoreCLR, HRESULT: 0x8007000C` |
| 本机只有 .NET 11 能创建 CoreCLR | 计划文档 §1 |

所以流水线必须做三件事：**把托管载荷从单文件宿主里取出来**、**换成 .NET 11 私有运行时**、**用启动器补齐 LaunchServices 下拿不到的环境**（`DOTNET_ROOT`、dyld 回退路径、Mach 异常端口、日志）。

## 2. 环境要求

- macOS / Apple Silicon（脚本会拒绝 x86_64 与非 Darwin）
- Xcode Command Line Tools：`clang` `codesign` `lipo` `plutil` `ditto`
- `python3`（系统自带即可，用于 JSON 与 bundle 解析）
- .NET 11 运行时，默认从以下位置自动发现：
  `$DOTNET_ROOT` → `/usr/local/share/dotnet` → `~/.dotnet` → `PATH` 里的 dotnet
- 官方安装包，默认 `~/Downloads/ryujinx-1.4.0-macos_universal.app.tar.gz`
- 首次构建需要网络：要下载 CommunityToolkit.Mvvm 8.4.2（缓存在 `~/Library/Caches/ryujinx-build/`）。
  离线构建可预置该缓存，或用 `--toolkit PATH` 指定本地的 net8.0 程序集。

## 3. 快速开始

```bash
# 重建到 ./Ryujinx.app，跑完整自检 + 启动冒烟
scripts/build-native-app.sh

# 重建并替换 /Applications/Ryujinx.app（旧包先备份为 .bak-<时间戳>）
scripts/build-native-app.sh --install

# 回滚到最近一次备份
scripts/build-native-app.sh --rollback

# 验证可复现：再构建一次，与现有 --out 逐文件比对
scripts/build-native-app.sh --check --out ./Ryujinx.app
```

常用参数：

| 参数 | 说明 |
|---|---|
| `--tarball PATH` | 指定官方 tar.gz（也支持 canary 的纯 arm64 包） |
| `--out PATH` | 产物路径，默认 `./Ryujinx.app` |
| `--dotnet-root PATH` | 提供 .NET 11 的 dotnet 安装目录 |
| `--runtime VERSION` | 指定 `Microsoft.NETCore.App` 版本，默认最新 11.x |
| `--toolkit PATH` | 指定 CommunityToolkit.Mvvm.dll（8.x net8.0）替代官方载荷里的裁剪版；默认用缓存或从 nuget.org 下载 8.4.2（sha256 固定） |
| `--install` / `--dest PATH` | 安装到 `/Applications/Ryujinx.app`（可改）；检测到 Ryujinx 正在运行会拒绝 |
| `--force` | 即使有实例在跑也强制安装（会打断该实例） |
| `--rollback` | 恢复 `<dest>.bak-*` 中最新的一份 |
| `--check` | 只构建并比对，不写 --out |
| `--no-smoke` | 跳过启动冒烟（已有实例在跑、或 CI 里不需要 GUI 时用） |
| `--isolate-config` | 冒烟时用 CFFIXED_USER_HOME + sandbox-exec deny-write 隔离 Config.json 并保护真实数据目录（见 §7.1） |
| `--rosetta` | 构建 Rosetta x86_64 过渡基线（官方 universal 裁 x86_64 + 重签，不注入 .NET 11；见 §14） |
| `--smoke-timeout SEC` | 冒烟存活时长，默认 15s |
| `--keep-work` / `-v` | 保留临时目录 / 打开 bash -x |

## 4. 流水线

1. **解包 + 校验**：解压 tar.gz，确认 `CFBundleIdentifier = org.ryujinx.Ryujinx`。
2. **提取托管载荷**（`scripts/lib/extract-apphost-payload.py`）
   - 解析 fat header，选 arm64 slice（薄包则整文件就是一个 slice）；
   - 扫描 v6 bundle header 并做结构校验：条目名、范围、deps/runtimeconfig 必须是可解析 JSON；
     不依赖文件尾 marker —— codesign 的签名 blob 会追加在后面，marker 不在 EOF；
   - 条目偏移是**相对 slice 起点**的，脚本按 slice 基址还原；
   - 导出 245 个文件（243 个程序集 + `Ryujinx.deps.json` + `Ryujinx.runtimeconfig.json`）。
3. **组装**：
   - 158 个应用/第三方程序集进 `Contents/Resources/app`；
   - 85 个框架程序集（`System.*` / `Microsoft.*` …）**丢弃**，交给 .NET 11 运行时：
     判定规则是「文件名在 `shared/Microsoft.NETCore.App/11.0.0` 里存在」；
     把 net10 的 `System.*` 放进 app 目录会遮蔽 11.0 的同名程序集；
   - `Frameworks/` 从官方包原样复制 8 个 dylib（MoltenVK / SDL3 / SkiaSharp / AvaloniaNative /
     HarfBuzz / avcodec / avutil / armeilleure-jitsupport）；
   - **替换 CommunityToolkit.Mvvm.dll**：官方载荷里是裁剪版（18 个类型，缺 `PropertyChanging` 事件），
     而 Ryujinx 的 `BaseModel` 覆写了 `add_PropertyChanging`，窗口创建时会抛 `TypeLoadException`；
     脚本换成 NuGet 8.4.2 的 net8.0 程序集（sha256 `19b2144f…`），详见 §12。
4. **改写 runtimeconfig.json**：官方那份描述自包含 net10.0，脚本改成
   `tfm=net11.0`、`framework=Microsoft.NETCore.App 11.0.0`、`rollForward=latestPatch`，
   `configProperties` 原样保留。
   **不复制 `Ryujinx.deps.json`**：它描述的是 net10 自包含运行时包，留着会让宿主按错误依赖图解析。
5. **内置私有运行时**：`dotnet` 宿主 + `host/fxr/11.0.0` + `shared/Microsoft.NETCore.App/11.0.0`（约 86 MiB）。
6. **启动器**（`scripts/lib/launcher.c`，`clang -arch arm64` 编译）设置：
   `DOTNET_ROOT`、`DOTNET_MULTILEVEL_LOOKUP=0`、
   `DYLD_FALLBACK_LIBRARY_PATH=<Contents>/Frameworks:<Contents>/Resources/app`、
   （旧的 `DOTNET_/COMPlus_EnableMachExceptions` 已移除：.NET 11 不消费该变量，也阻止不了 EXC_GUARD；
   取证开关见 §13）、
   把 stdout/stderr 重定向到 `~/Library/Logs/Ryujinx/console.log`（可用 `RYUJINX_CONSOLE_LOG` 覆盖）。
7. **签名**：完整 8 项 entitlements（allow-jit、unsigned exec mem、dyld env、disable-library-validation、
   disable-executable-page-protection、debugger、get-task-allow、hypervisor）+ `codesign --sign -`。
8. **自检**：launcher 仅 arm64；Frameworks 全部含 arm64；`codesign --verify --deep --strict`；
   hypervisor entitlement；runtimeconfig 指向 11.x；app 目录没有重复 MoltenVK；没有 `updater.sh`。
9. **启动冒烟**：临时 `HOME` + `CFFIXED_USER_HOME` 下启动（需要强隔离时加 `--isolate-config`），
   必须出现 Ryujinx splash 和 `.NET Runtime: .NET 11`，且没有 CoreCLR / 程序集加载错误。
10. **发布 / 安装**：`ditto` 到 `--out`；`--install` 先备份再替换。

## 5. 产物结构

```
Ryujinx.app/
└── Contents/
    ├── Info.plist                     # 来自官方包（含 LSEnvironment DOTNET_DefaultStackSize）
    ├── MacOS/Ryujinx                  # 本脚本编译的 arm64 启动器
    ├── Frameworks/                    # 8 个原生 dylib（官方原样）
    └── Resources/
        ├── Assets.car / Ryujinx.icns / THIRDPARTY.md
        ├── build-info.json            # 溯源记录（tarball sha256、bundle 头偏移、运行时版本…）
        ├── app/                       # 158 个托管程序集 + 改写后的 runtimeconfig.json
        └── dotnet/                    # 私有 .NET 11：dotnet + host/fxr + shared/Microsoft.NETCore.App
```

**私有运行时的签名要求**：`Contents/Resources/dotnet/dotnet` **必须**带 `com.apple.security.hypervisor`。entitlements 只对进程主映像生效——launcher `execv` 之后主映像就是这个 muxer，所以 `libcoreclr.dylib` / `libclrjit.dylib` / `libhostfxr.dylib` 上的签名不参与授权判定，断言对象只能是它。微软原版 muxer 只有 4 项（无 hypervisor），而 `codesign --deep` 不下探 `Contents/Resources`，所以脚本在**整包签名前**用同一份 8 项 entitlements 重签它，并在 step 5 self-check 里断言（缺失直接 `die`，并把两条补救命令打在报错里）。缺这一项的表现是 `hv_vm_map()` 返回 Denied，之后在 coreclr 异常路径里 SIGABRT，看上去像运行时崩，其实是打包签名缺口。`scripts/build-source-app.sh` 走单文件布局、不带私有运行时，因此没有这一步；它的头部注释写明了将来若支持 launcher 布局必须补的两件事。

## 6. 可复现与幂等

- 每次都在新建的临时目录里组装，最后整体替换输出，重复执行结果一致；
- `--check` 会重建并与现有 `--out` 逐文件比对（实测包含签名在内字节一致）；
- `--check` 还会校验 `--out` 里 launcher 二进制的环境变量契约与取证开关（见 §13）：
  若「源码已改进、装的还是旧 launcher」，会直接失败并列出缺失的变量名；
- `Contents/Resources/build-info.json` 不含时间戳/随机值，只记录输入指纹：
  tarball sha256、bundle 格式/文件数/头偏移、切片偏移、运行时版本、launcher 源码 sha256。

## 7. 冒烟测试的边界

macOS 同一时间只允许一个前台全屏应用持有显示链路。若**已有 Ryujinx 实例在跑**（尤其是全屏游戏）或屏幕锁定，
第二个实例会在 Avalonia 初始化时报：

```
Avalonia.Native was not able to start the RenderTimer. Native error code is: -6661
```

这是环境限制，不是打包缺陷。脚本此时会：

- **仍然硬性要求**出现 Ryujinx 启动横幅与 `.NET Runtime: .NET 11`（证明 launcher、私有运行时、
  runtimeconfig、托管载荷都工作）；
- 把窗口创建失败降级为 **warning**，提示从 Finder 启动以完成 GUI 验证；
- 其它原因退出（缺 banner、CoreCLR 失败、程序集加载失败）仍然 **fail**。

### 7.1 Config.json 不会被临时 HOME 隔离（t10 实测）

Ryujinx 通过 `NSHomeDirectory()` 解析配置目录，临时 `HOME` 对它无效。2026-12-05 的 A/B 实测：

- 只设 `HOME`：console.log 里是
  `Loading configuration from: /Users/<you>/Library/Application Support/Ryujinx/Config.json`（读写真实配置）；
- 同时设 `CFFIXED_USER_HOME`：变成
  `No configuration file found. Saving default configuration to: <临时目录>/Ryujinx/Config.json`（真正隔离）。

因此冒烟默认同时设置 `HOME`、`CFFIXED_USER_HOME`、`XDG_*`；加 `--isolate-config` 时再套一层
`sandbox-exec` deny-write，禁止对以下真实目录写入：

- `~/Library/Application Support/Ryujinx`
- `~/Library/Logs/Ryujinx`
- `~/Ryujinx`

局限：

- `sandbox-exec` 是已弃用接口，未来 macOS 可能移除；它不可用时 `--isolate-config` 会直接失败；
- 该配置只保证「不写真实目录」，**不保证不读**；要连读取都隔离，需要临时改名真实目录并用 trap 还原，或换测试用户；
- 数据目录布局若变化（新增路径），需要同步 `write_sandbox_profile()` 的列表。

## 8. 回滚

- 安装前请退出正在运行的 Ryujinx；脚本检测到实例会拒绝 `--install`（确实要覆盖时用 `--force`）。
- `scripts/build-native-app.sh --rollback --dest /Applications/Ryujinx.app`
  恢复最新 `/Applications/Ryujinx.app.bak-<YYYYmmdd-HHMMSS>`，当前包改名为
  `Ryujinx.app.replaced-<YYYYmmdd-HHMMSS>` 保留（不会静默删除）。
- 回滚到旧备份会同时恢复旧 launcher（其中仍含已删除的 `DOTNET_/COMPlus_EnableMachExceptions` 空操作，
  也没有 `RYUJINX_MACH_EXCEPTIONS=pal7` 开关）；要继续用取证开关，请用当前脚本重建后再安装。
- 完全手工：
  ```bash
  mv /Applications/Ryujinx.app /Applications/Ryujinx.app.broken
  mv /Applications/Ryujinx.app.bak-20261205-100058 /Applications/Ryujinx.app
  ```

## 9. 边界：不碰用户数据

- 不读写 `~/Library/Application Support/Ryujinx`、`~/Library/Logs/Ryujinx`；
  `--out` / `--dest` 指向这些路径会被直接拒绝。
- 冒烟测试用临时 `HOME` + `CFFIXED_USER_HOME` + `RYUJINX_CONSOLE_LOG`：日志与 `Config.json` 都落在临时目录（§7.1）；
  加 `--isolate-config` 时再用 `sandbox-exec` deny-write 兜底，禁止写真实数据目录。
- 不复制官方 `updater.sh`：应用内更新会覆盖启动器并丢掉 macOS 27 兼容层。
- `Resources/app` 下不保留原生 dylib 副本：MoltenVK 若同时存在于 Frameworks 与 app 目录，
  裸名 dlopen 可能加载两份，重复注册 ObjC 类导致崩溃。

## 10. 故障排查

| 现象 | 处理 |
|---|---|
| `Failed to create CoreCLR, HRESULT: 0x8007000C` | 私有运行时不是 11.x，或 runtimeconfig 指向错误版本；检查 `Resources/dotnet/shared/Microsoft.NETCore.App` |
| `Avalonia.Native ... RenderTimer ... -6661` | 显示链路被占用 / 屏幕锁定，换到前台会话从 Finder 启动 |
| `no valid single-file bundle header found` | 输入不是自包含单文件包，或 .NET 改了 bundle 版本（当前只支持 v6） |
| 首次启动被 Gatekeeper 拦 | `xattr -dr com.apple.quarantine Ryujinx.app`，或右键 → 打开 |
| 窗口创建时 `TypeLoadException: Method 'add_PropertyChanging' in type '...BaseModel' ... does not have an implementation` | 打包时没替换裁剪版 CommunityToolkit.Mvvm；检查 `Resources/app/CommunityToolkit.Mvvm.dll` 的 sha256 应为 `19b2144f…` |
| toolkit 下载失败 / 无网络 | 预置 `~/Library/Caches/ryujinx-build/CommunityToolkit.Mvvm.8.4.2.net8.0.dll`，或 `--toolkit PATH` |
| `--isolate-config` 报 `sandbox-exec: command not found` | 该选项依赖系统自带 `sandbox-exec`；不可用时去掉该选项（默认仍用 CFFIXED_USER_HOME 隔离） |
| 冒烟后真实 `Config.json` 被改动 | 用 `--isolate-config`；并确认没有其他 Ryujinx 实例/游戏在同一用户下运行 |
| `--check` 报 stale launcher / missing env vars | `--out` 里的 launcher 不是当前脚本构建的；重建并用 `--install` 覆盖 |
| 想换运行时版本 | `--dotnet-root ~/.dotnet --runtime 11.0.x` |
| 想确认签名/权限 | `codesign -dv --entitlements - Ryujinx.app` |

提取器也可以单独用于取证：

```bash
python3 scripts/lib/extract-apphost-payload.py \
    --app /Applications/Ryujinx.app \
    --out /tmp/payload \
    --manifest /tmp/payload.json
```

它支持 fat（universal）与 thin（纯 arm64）两种宿主，输出每个条目的 sha256，可用于和官方包比对。

## 11. 文件

| 文件 | 作用 |
|---|---|
| `scripts/build-native-app.sh` | 主编排：解包、提取、组装、签名、自检、冒烟、安装/回滚 |
| `scripts/lib/extract-apphost-payload.py` | .NET 单文件 bundle（v6）解析与导出 |
| `scripts/lib/launcher.c` | arm64 C 启动器（环境注入 + 日志重定向） |
| `scripts/build-source-app.sh` | 源码重建编排：publish、组装、补版本号、重签、校验、provenance、安装（§15） |
| `scripts/README.md` | 本文档 |

## 12. 已知差异

- **官方 macOS 载荷的 `CommunityToolkit.Mvvm.dll` 是裁剪版（18 个类型），缺 `PropertyChanging` 事件。**
  实测窗口创建阶段会抛：
  `TypeLoadException: Method 'add_PropertyChanging' in type 'Ryujinx.Ava.UI.ViewModels.BaseModel'
  from assembly 'Ryujinx, Version=1.4.0.0, Culture=neutral, PublicKeyToken=null' does not have an implementation.`
  Ryujinx 的 `BaseModel` 由 source generator 生成了 `add_PropertyChanging` 覆写，基类必须提供该事件。
  本机历史手工包正是用 NuGet 8.4.2 的 net8.0 程序集替换后才可用的（sha256 与 NuGet 包完全一致）。
  脚本因此固定替换为 `CommunityToolkit.Mvvm 8.4.2 lib/net8.0`（sha256 `19b2144f…`），并在自检里断言事件存在。
  这是可以回馈上游的问题：macOS 发布包与 Windows/Linux 发布包的 toolkit 程序集不一致。
- 与本机历史手工包相比，脚本不保留 `Resources/app/` 下重复的原生 dylib（历史包残留 5 个）。
  启动器把 `Frameworks` 放在 `DYLD_FALLBACK_LIBRARY_PATH` 首位，裸名 dlopen 仍解析到同一份，
  同时避免 MoltenVK/ObjC 类被重复注册。
- 启动冒烟要求 `.NET Runtime: .NET 11`，是为了防止「私有运行时没生效、偷偷回退到系统运行时」。

## 13. 环境变量与取证开关

launcher 支持的环境变量（`--check` 会断言二进制里确实包含这些名字，防止「源码改了、装的还是旧 launcher」）：

| 变量 | 作用 |
|---|---|
| `RYUJINX_CONSOLE_LOG=/path` | 覆盖 stdout/stderr 重定向目标 |
| `RYUJINX_CRASH_DUMPS=1` | 启用 .NET minidump（默认写到日志目录，可用 `DOTNET_DbgMiniDumpName` 覆盖） |
| `RYUJINX_DOTNET_ROOT=/path` | 覆盖私有运行时目录 |
| `RYUJINX_MACH_EXCEPTIONS=pal7` | **仅取证**：设置 `PAL_MachExceptionMode=7`，关闭 mach 异常翻译。表现为 exit 139、无托管异常文本；不要用于日常运行 |

已删除（2026-12-05）：`DOTNET_EnableMachExceptions` / `COMPlus_EnableMachExceptions`。
它们是空操作——.NET 11 没有这个配置项，且从未阻止 macOS 27 的 EXC_GUARD（依据见
`reports/runtime/byte-patch-validation.md`、`reports/runtime/coreclr-patch-feasibility.md`）。

取证用法示例：

```bash
RYUJINX_MACH_EXCEPTIONS=pal7 RYUJINX_CONSOLE_LOG=/tmp/ryu-pal7.log \
  /Applications/Ryujinx.app/Contents/MacOS/Ryujinx
# 预期（仅在会触发 forward 的故障场景下）：进程以 SIGSEGV（139）退出，
# 日志/ips 里带真实 fault 地址与线程栈，没有托管异常文本；正常启动不会自己崩
```

## 14. Rosetta x86_64 过渡基线

```bash
scripts/build-native-app.sh --rosetta --out /tmp/rosetta-baseline/Ryujinx.app
```

- 与原生构建的差别：不提取托管载荷、不注入 .NET 11；只把官方 apphost `lipo -thin x86_64` 后整包重签。
- 自检：apphost 为 x86_64、codesign、entitlements，并要求 Rosetta 下日志出现 `.NET Runtime: .NET 10`。
- 仅支持 `--out`（不支持 `--install`）；基线保留官方 `updater.sh`，正式发布前应移除。
- 长时稳定性与调参依据见 `reports/runtime/rosetta-baseline.md`（当前只验证了启动期，5 分钟进游戏未完成）。

## 15. 源码重建：`build-source-app.sh`

与 §1–§13 的「官方载荷重打包」不同，这条路径从**源码**出发：`build/t4/Ryujinx`（HEAD `6639e2d`）→ `dotnet publish -r osx-arm64 --self-contained` → 官方 `create_app_bundle.sh` 组装 → 补 `Info.plist` 的版本占位符 → 重签 → 校验 → 写 provenance。

它存在的直接原因：`create_app_bundle.sh:25` 只 `cp Info.plist`，`%%RYUJINX_BUILD_VERSION%%` / `%%RYUJINX_BUILD_GIT_HASH%%` 会原样进 `/Applications`（实际发生过）。上游只在 CI 包装脚本 `create_macos_build_ava.sh:70-72` 里 `sed` 这两个占位符，并在 `:89` **再签一次**；本脚本按同样顺序复现，只是用 GNU `sed -i`（不产生 `.bck`）。

### 15.1 快速开始

```bash
# 只做 preflight（dotnet SDK 11 / clang / create_app_bundle.sh），不构建
scripts/build-source-app.sh --check

# 构建到 /tmp，完全不碰 /Applications
scripts/build-source-app.sh --out /tmp/w3-out

# 构建并替换 /Applications/Ryujinx.app（旧包先备份成 .bak-<时间戳>）
scripts/build-source-app.sh --version 1.4.0 --git-hash 6639e2d --install

# W2：多文件自包含 + 换成打过补丁的 libcoreclr
scripts/build-source-app.sh --multifile --coreclr /path/to/libcoreclr.dylib --out /tmp/coreclr
```

### 15.2 参数

| 参数 | 说明 |
|---|---|
| `--check` | 只跑 preflight 并退出（dotnet SDK 11 / clang / `create_app_bundle.sh` / entitlements 8 项 / GNU sed） |
| `--out DIR` | 组装到 `DIR/Ryujinx.app`；路径以 `.app` 结尾时按 bundle 本身处理。**不碰 `/Applications`** |
| `--install` / `--dest PATH` | 安装到 `/Applications/Ryujinx.app`（可改）；检测到**该 bundle 里的程序**正在运行会拒绝（路径锚定，见下），除非 `--force` |
| `--version V` / `--git-hash H` | 覆盖版本与短哈希（默认见 §15.4） |
| `--multifile` | `-p:PublishSingleFile=false`：`libcoreclr.dylib` 与托管载荷留在 `Contents/MacOS/` 的普通文件形态（W2 预留；签名限制见 §15.6） |
| `--coreclr PATH` | 仅 `--multifile`：签名前替换 bundle 里的 `libcoreclr.dylib` |
| `--no-smoke` | 跳过启动冒烟 |
| `--smoke-timeout SEC` | 冒烟存活时长，默认 15 s |
| `--force` | 安装时忽略「Ryujinx 正在运行」 |
| `--keep-work` | 保留临时工作目录 |
| `-v`, `--verbose` | `bash -x` 打开命令回显 |
| `-h`, `--help` | 打印用法；长选项同时支持 `--opt value` 与 `--opt=value`，除 `--help` 自身外没有未列出的选项 |

安装保护的复现自测（**路径锚定**，只回答「`--dest` 这个 bundle 里的程序是否正在运行」）：

```bash
# 1) 造一个名字不是 Ryujinx 的假 bundle：CFBundleExecutable=rt99
mkdir -p /tmp/f01/dest/Ryujinx.app/Contents/MacOS
cat > /tmp/f01/dest/Ryujinx.app/Contents/Info.plist <<'PL'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>rt99</string></dict></plist>
PL
cp /bin/sleep /tmp/f01/dest/Ryujinx.app/Contents/MacOS/rt99
/tmp/f01/dest/Ryujinx.app/Contents/MacOS/rt99 600 &

# 2) 必须拒绝，且不产生 .bak、不改 dest
scripts/build-source-app.sh --install --dest /tmp/f01/dest/Ryujinx.app --no-smoke
# error Ryujinx is running (pid …); quit it before --install, or pass --force

# 3) 同一 fixture 存活时 --force 放行（只跳过守卫，备份与安装后校验照旧）
scripts/build-source-app.sh --install --dest /tmp/f01/dest/Ryujinx.app --no-smoke --force

# 4) 同名但不在这个 bundle 里的进程不得误拒
cp /bin/sleep /tmp/Ryujinx && /tmp/Ryujinx 600 &
scripts/build-source-app.sh --install --dest /tmp/f01/other/Ryujinx.app --no-smoke
# rc=0；只有一条 warn：a process named 'Ryujinx' runs outside … ; the path-anchored guard ignores it
```

判定口径：读 `<dest>/Contents/Info.plist` 的 `CFBundleExecutable` → 取 `<dest>/Contents/MacOS` 的真实路径 → 用 `ps -Ao pid=,comm=`（macOS 上 `comm` 是**完整可执行路径**）逐个 `realpath` 归一化后比对，只有落在 `<dest>/Contents/MacOS/<exe>` 里的进程才算「这个 bundle 在跑」。裸名字（`ucomm` / `pgrep -x`）只用于 warn、不阻断，否则同名进程会误伤。

### 15.3 流水线

| 步 | 动作 | 判据 |
|---|---|---|
| 0 | preflight | `dotnet --list-sdks` 有 11.x；`clang --version` 有输出；`create_app_bundle.sh` 存在且可执行；entitlements 8 项；`sed --version` 是 GNU |
| 1 | 版本解析 | `git describe --tags --always` + `git rev-parse --short HEAD`；dirty 与 `git diff HEAD --stat` 一起进 provenance |
| 2 | `dotnet publish -c Release -r osx-arm64 --self-contained` | 产物 `publish/Ryujinx` 存在；`--multifile` 时追加 `-p:PublishSingleFile=false` |
| 3 | `create_app_bundle.sh`（cwd = `distribution/macos`） | 生成 `Ryujinx.app`（Info.plist/icns/Assets.car/THIRDPARTY + `Frameworks/*.dylib`） |
| 4 | `sed -i` 两个占位符 | `CFBundleVersion=1.4.0`、`CFBundleLongVersionString=1.4.0-6639e2d`、`CFBundleShortVersionString` 不变、全文件 `%%` 计数 0 |
| 5 | （可选）`--coreclr` 替换 | `Contents/MacOS/libcoreclr.dylib`（及 `Frameworks/` 里的同名文件）被替换 |
| 6 | provenance | `Contents/Resources/build-info.json`（见 §15.5）。**必须在签名前写**：签名 seal 住 `Contents/Resources`，签完再往里加文件会让 `codesign --verify` 报 `file added: .../build-info.json` |
| 7 | 重签 | 先 `Frameworks`/`MacOS` 下的 `*.dylib`，再整包 `--entitlements entitlements.xml`（顺序对齐上游 70-72 → 89） |
| 8 | 校验 | `plutil -lint` OK；`codesign --verify --deep --strict` exit 0；签名里 8 项 entitlements 齐全且含 `com.apple.security.hypervisor` |
| 9 | 启动冒烟 | 隔离 `CFFIXED_USER_HOME` 启动 15 s 存活、无新 `.ips`、日志有 `Ryujinx Version:`（缺失只告警） |
| 10 | `--out` | `ditto` 出包，读回 plist 值，并对副本再跑一次 `codesign --verify`（`ditto` 不许破坏 seal） |
| 11 | `--install` | 旧包 `mv` 成 `.bak-<时间戳>`，再 `ditto` 新包；安装后重新读 plist + `codesign --verify` |

`PublishTrimmed=false` 是硬要求：`src/Ryujinx/Ryujinx.csproj` 对所有 RID 发布都开裁剪，裁过的 `CommunityToolkit.Mvvm` 没有 `PropertyChanging`，建窗口时抛 `TypeLoadException`（见 §12）。

### 15.4 版本号怎么来的

`--version` 默认取 `git -C build/t4/Ryujinx describe --tags --always`。这棵树上的实测值是 **`Canary-1.4.4`**（tag 只有 `Canary-1.4.4`，HEAD 是 `6639e2d`），并不是 `1.4.0`；因此脚本会剥掉 `Canary-` / `v` 前缀再写进 `CFBundleVersion`（Apple 侧要求点分数字），原始值另存在 `build-info.json` 的 `git_describe`。

要复现官方 tarball 的 `1.4.0` 必须显式给值：上游 CI 也是从第 5 个参数传 `VERSION`，不靠 git（`create_macos_build_ava.sh:5`）。`CFBundleShortVersionString` 保持上游 `1.3`，脚本会在 `sed` 前后比对，被改动就直接失败。

注意 `mdls -name kMDItemVersion` 读的是 `CFBundleShortVersionString`，所以它仍显示 `1.3`（计划 §2.2 S5 期望 1.4.0 与该 API 的语义不符）。要看本脚本写的版本，用 `PlistBuddy -c 'Print :CFBundleVersion'` 或读 `build-info.json`。

### 15.5 provenance

`Contents/Resources/build-info.json`（`schema: 1`，只由脚本写）：

| 字段 | 例 | 说明 |
|---|---|---|
| `generator` | `scripts/build-source-app.sh` | 谁写的 |
| `mode` | `single-file` / `multifile` | 发布形态 |
| `version` | `1.4.0` | `CFBundleVersion` 的值 |
| `long_version` | `1.4.0-6639e2d` | `CFBundleLongVersionString` 的值 |
| `git_hash` | `6639e2d` | `CFBundleLongVersionString` 的后半段 |
| `git_dirty` | `true` | 构建时工作树是否脏（本轮为 `true`：4 个 TFM/SDK 改动） |
| `git_describe` | `Canary-1.4.4` | 原始 `git describe` 输出 |
| `build_time` | `2026-12-05T22:xx:xx+08:00` | ISO8601，本地时区 |
| `source_diff` | `4 files changed, 4 insertions(+), 4 deletions(-)` | `git diff HEAD --stat` 摘要 |
| `runtime` | `11.0.0` | 自包含发布用的 `Microsoft.NETCore.App` 版本 |
| `arch` | `arm64` | 目标架构 |

另有 `sdk`（11.0.100）、`publish`（self_contained / publish_single_file / publish_trimmed / configuration / rid）、`info_plist`（三个版本字段的读回值）、`source`（源码树与 assembler 路径）；`--coreclr` 时再加 `coreclr:{replaced,source,sha256}`。

### 15.6 `--multifile` 与上游脚本的一处不兼容

`create_app_bundle.sh` 会调 `bundle_fix_up.py`，后者无条件解包 `.net core bundle` 头：

```python
(bundle_base_offset, bundle_header_offset, bundle) = get_dotnet_bundle_data(file_data)
```

多文件 apphost 没有可解包的 bundle，但二进制里仍带着 `.net core bundle` 的标记常量，于是解析器会走到 `file_entry = files[0]` 抛 `IndexError: list index out of range`（脚本 `set -e` 直接失败）。本脚本不改上游文件，而是在 `$WORK` 里复制一份 `distribution/macos`，把这段换成 `try/except` + `None` 分支的版本（其余逻辑不变）后再组装；同时把 publish 输出的其余文件（`Ryujinx.dll`、`deps.json`、`runtimeconfig.json`、hostfxr 等）放到 `Contents/MacOS/`，否则 apphost 找不到托管载荷。

**第二个坑（W2 必须先知道）：多文件形态的 .app 在 macOS 27 上签不出来。** 托管载荷（`*.dll`、`deps.json`、`runtimeconfig.json`）只能放在 apphost 旁边（`Contents/MacOS/`），而 codesign 把 `Contents/MacOS` 里除主可执行文件外的一切都当作嵌套代码：

```
Ryujinx.app: code object is not signed at all
In subcomponent: .../Ryujinx.app/Contents/MacOS/Ryujinx.deps.json
```

先把 316 个 Mach-O/PE 载荷文件逐个 `codesign --force --sign -` 一遍后**仍然是同一个错**，只是换成了 `.deps.json`——所以这不是"签名顺序"问题，是布局问题。结论：`--multifile` 能组装出 bundle，但整包签名过不了；W2 若要把 `libcoreclr.dylib` 当普通文件替换，可行路径是 t3 的 launcher bundle（`Contents/Resources/dotnet/shared/Microsoft.NETCore.App/<ver>/libcoreclr.dylib` 本来就是普通文件，`scripts/lib/patch-coreclr.sh` 可直接打），而不是这个 flag。

本机 `#!/usr/bin/env bash` 解析到 **bash 3.2.57**，两种退出码形态都实测过，别按印象写：

```bash
# A) 中止路径：set -u 展开失败 + 读 $? 的 EXIT trap → trap 里 $? 已经是 0
bash -c 'set -Eeuo pipefail; cleanup(){ local rc=$?; echo "trap rc=$rc"; exit "$rc"; }; trap cleanup EXIT; X="$UNSET"'
# 输出 trap rc=0，进程退出码 0（同样的脚本没有 EXIT trap 时退出码是 1）

# B) 吞错路径：错误被 local / 字符串里的 $() 吃掉，脚本照常跑到最后一行
bash -c 'set -Eeuo pipefail; f(){ local x=$(false); echo "after local x=[$x]"; }; f; echo end'; echo "status=$?"
# 输出 after local x=[] / end / status=0
```

脚本的 `SCRIPT_COMPLETED` 兜底只覆盖 **A**：没走到最后一行就按 1 返回（同一段探针加上兜底后实测变 1）。**B 它管不了**——脚本确实跑到了最后一行，那是「错误被吞」而不是「提前中止」，要防只能不写 `local x=$(...)` 这种形态（本脚本里的命令替换要么带 `|| true`，要么紧跟一条断言/`die`）。

### 15.7 回滚与备份

`--install` 不做原地覆盖：先把现有的 `$DEST` 整体 `mv` 成备份，再 `ditto` 新包到位，所以每一步都可逆。

| 项 | 规则 |
|---|---|
| 命名 | `<dest>.bak-<YYYYmmdd-HHMMSS>`，与 dest 同目录（默认 `/Applications/Ryujinx.app.bak-20261205-221345`） |
| 追加 | 每次安装**新增**一个备份，从不复用名字；同一秒内重复安装自动加 `-1`、`-2` 后缀，不会互相覆盖 |
| 回滚前校验 | `codesign --verify --deep --strict <备份>` 必须 rc=0，且 `PlistBuddy -c 'Print :CFBundleVersion' <备份>/Contents/Info.plist` 是预期版本 |
| 回滚 | 见下方两条 `mv`（本脚本没有 `--rollback`：备份是整包，回滚就是挪回来） |
| 保留策略 | 只留最近 2 个：`ls -1d /Applications/Ryujinx.app.bak-* \| sort \| head -n -2 \| xargs -r rm -rf`（实测：4 个备份 → 删掉最早 2 个，留最新 2 个） |

```bash
# 回滚（先校验，再交换）
codesign --verify --deep --strict /Applications/Ryujinx.app.bak-<时间戳>
mv /Applications/Ryujinx.app "/tmp/Ryujinx.replaced-$(date +%Y%m%d-%H%M%S)"
mv /Applications/Ryujinx.app.bak-<时间戳> /Applications/Ryujinx.app
```

**失效备份示例（本机实测）**：`/Applications/Ryujinx.app.bak-20261205-221727` 的 `codesign --verify --deep --strict` 报 `a sealed resource is missing or invalid`——那轮构建把 `build-info.json` 写在了签名之后（见 §15.3 第 6 步）。这类备份**不可用于回滚**；同机上可回滚的是 `.bak-20261205-221345`（原始占位符版）与 `.bak-20261205-222246`（已验证的 1.4.0 包）。回滚前那条 `codesign --verify` 就是为了挡掉这种情况。

排序说明：时间戳定长，`sort` 的字典序等于时间序；`head -n -2` 是 GNU 的「除最后 2 个之外」，配合 `xargs -r` 在无匹配时不执行 `rm`。
### 15.8 边界

- 只有 `--install` 会写 `/Applications`；`--out` 只写目标目录和 `$TMPDIR` 下的工作目录。
- 不写 `~/Library/Application Support/Ryujinx` / `~/Library/Logs/Ryujinx`：冒烟用 `CFFIXED_USER_HOME`，脚本前后各拍一次这两个目录的 mtime，变了会告警。
- 不改 `build/t4/Ryujinx/src/` 里的任何源文件（`obj/`、`bin/` 是 publish 的正常副产物）。
- 版本号只在 `Info.plist` 与 `build-info.json` 里落地；`ReleaseInformation` 的四个 `%%RYUJINX_*%%` 常量不通过 IL 改写修（`IsValid` 为假时回落 `AssemblyInformationalVersion`，关于页本来就正确）。

