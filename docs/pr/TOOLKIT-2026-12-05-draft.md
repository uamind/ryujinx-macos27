# TOOLKIT issue 定稿草稿 — 官方 macOS 包的 CommunityToolkit.Mvvm 被裁剪成不可加载

- 日期：2026-12-05
- 目标仓库：**Ryubing / Ryujinx**（macOS 发布包问题；与 dotnet/runtime 无关）
- 状态：由 t9 `docs/pr/TOOLKIT-2026-12-05.md` 整理而来，**可直接提交**；待 t5 复核后由 t6 定稿
- 约束：不 push、不代用凭据；**不修改 t9 原文**

## 0. 提交前检查清单

| 项 | 状态 |
|---|---|
| 目标仓库/issue 模板与链接 | [[TBD: t5 结论 / 确认 git.ryujinx.app 还是 GitHub]] |
| 最新 release 是否仍是同一份 DLL（sha256 `db457d75…`） | [[TBD: 提交时复查；若已修复则改写成 regression 用例]] |
| 是否需要附 Windows/Linux 同版本对照 | [[TBD: t5 建议]] |
| 是否需要旧系统对照 | 不适用（与 OS 版本无关）；同版本 Windows/Linux 包可作裁剪差异对照 |
| 附件（可选）：最小 probe 工程 | [[TBD: 是否随 issue 一起贴]] |

---

## 1. Issue 正文（英文，可直接粘贴）

### Title

`macOS builds ship a trimmed CommunityToolkit.Mvvm whose ObservableObject cannot be loaded (TypeLoadException: add_PropertyChanging)`

### Summary

The macOS release artifacts (1.4.0 universal and 1.4.4 canary arm64) embed a **trimmed** `CommunityToolkit.Mvvm.dll`
(18 type definitions, 33,280 bytes) that still declares `INotifyPropertyChanging` on `ObservableObject` but no longer
contains the `PropertyChanging` event (no `add_PropertyChanging` / `remove_PropertyChanging`).

The trim is enabled by the project file: `src/Ryujinx/Ryujinx.csproj` line 34 hardcodes
`<PublishTrimmed>true</PublishTrimmed>` for every RID-specific publish (see "Why this happens").

The CLR rejects any type deriving from `ObservableObject` with:

```
System.TypeLoadException: Method 'add_PropertyChanging' in type
'Ryujinx.Ava.UI.ViewModels.BaseModel' from assembly 'Ryujinx, Version=1.4.0.0, ...
does not have an implementation.
```

`Ryujinx.Ava.UI.ViewModels.BaseModel : ObservableObject` is loaded during window creation
(`RyujinxApp.FormatTitle` -> `Initialize`), so the app dies before the main window appears.
`BaseModel` itself declares nothing related to the event; the error is the CLR's interface-map validation of the
trimmed base type.

### Environment

- macOS 27.3 (26C5035r), Apple Silicon (M1 Pro)
- Artifacts: `ryujinx-1.4.0-macos_universal.app.tar.gz` (1.4.0-a2b8127),
  `ryujinx-canary-1.4.4-macos_arm64.app.tar.gz` (1.4.4-6639e2d)
- Both bundles ship the same DLL: sha256 `db457d7586f216fe32819c3d08fd3b15e22e139c915ecbe4b5b71e68d567d453`
- [[TBD: 提交时补 .NET version / 触发时的运行方式]]

### Steps to reproduce

1. Extract the official `.app` from either tarball.
2. Read `CommunityToolkit.Mvvm.dll` from the single-file apphost (or run the app on a host where CoreCLR starts;
   on macOS 27 the bundled .NET 10 currently fails earlier with `Failed to create CoreCLR, HRESULT: 0x8007000C`,
   which masks this bug).
3. Inspect metadata: `ObservableObject` implements `INotifyPropertyChanging` but its only event is
   `PropertyChanged`.
4. Load any derived type, e.g. with Reflection.Emit:

```csharp
var asm = Assembly.LoadFrom("CommunityToolkit.Mvvm.dll");
var baseType = asm.GetType("CommunityToolkit.Mvvm.ComponentModel.ObservableObject", true);
var ab = AssemblyBuilder.DefineDynamicAssembly(new AssemblyName("Probe"), AssemblyBuilderAccess.Run);
var tb = ab.DefineDynamicModule("Probe")
           .DefineType("ProbeModel", TypeAttributes.Public | TypeAttributes.Class, baseType);
_ = Activator.CreateInstance(tb.CreateType());
```

### Expected

`ObservableObject` keeps the `PropertyChanging` event (or the app is compiled without
`MvvmToolkitEnableINotifyPropertyChangingSupport` and the toolkit assembly matches), so a derived type loads normally.

### Actual

`TypeLoadException: Method 'add_PropertyChanging' ... does not have an implementation.` — the main window never appears.

### Why this happens

The trim is enabled in the project file, not by the release script:
`src/Ryujinx/Ryujinx.csproj` hardcodes `<PublishTrimmed>true</PublishTrimmed>` (line 34) inside a
RID-conditional property group:

```xml
<PropertyGroup Condition="'$(RuntimeIdentifier)' != ''">
  <PublishSingleFile>true</PublishSingleFile>
  <TrimmerSingleWarn>false</TrimmerSingleWarn>
  <PublishTrimmed>true</PublishTrimmed>   <!-- line 34 -->
  <TrimMode>partial</TrimMode>
</PropertyGroup>
```

`CommunityToolkit.Mvvm` ships with `[assembly: AssemblyMetadata("IsTrimmable", "True")]`, so any RID-specific
publish trims it. ILLink removes the `PropertyChanging` event accessors but keeps the
`INotifyPropertyChanging` interface declaration on `ObservableObject`, producing a type that cannot be loaded.
The shipped assembly still reports `TargetFramework=.NETCoreApp,Version=v8.0` but its references were rewritten to
`System.Private.CoreLib 10.0.0.0` / `System.ObjectModel 10.0.0.0` — a signature of the .NET 10 trimming
pipeline.

A source build of the same commit with `-p:PublishTrimmed=false` builds and opens its window fine **without**
replacing the toolkit DLL, which confirms trimming (not packaging) is the cause.

### Evidence

| | shipped DLL | NuGet 8.4.2 `lib/net8.0` |
|---|---|---|
| size | 33,280 | 146,760 |
| sha256 | `db457d75...` | `19b2144f...` |
| type definitions | 18 | 112 |
| `PropertyChanging` event | **missing** | present |
| derived type loads | **no** | yes |

`Ryujinx.runtimeconfig.json` in the same bundle contains
`MVVMTOOLKIT_ENABLE_INOTIFYPROPERTYCHANGING_SUPPORT: true`, and `Ryujinx.deps.json` references
`CommunityToolkit.Mvvm/8.4.2`.

### Workaround

- For shipping binaries: replace the bundled assembly with the unmodified NuGet 8.4.2 `lib/net8.0` build
  (sha256 `19b2144fed9600d58a742a5a4a5fd7b10d4d0d2c2e79f5d8019307cf5657044f`) and re-sign the bundle.
  Verified: window creation succeeds and the UI runs.
- For local/source builds: publish with `-p:PublishTrimmed=false` (also required for framework-dependent
  layouts, otherwise NETSDK1102). Verified: the same commit builds and opens its window without touching the DLL.

### Suggested fix

**Option A (recommended): keep the toolkit assembly intact when trimming.**

```xml
<ItemGroup>
  <!-- ObservableObject's INotifyPropertyChanging contract must survive ILLink -->
  <TrimmerRootAssembly Include="CommunityToolkit.Mvvm" />
</ItemGroup>
```

or a descriptor that preserves the type:

```xml
<linker>
  <assembly fullname="CommunityToolkit.Mvvm">
    <type fullname="CommunityToolkit.Mvvm.ComponentModel.ObservableObject" preserve="all" />
  </assembly>
</linker>
```

If you keep `MvvmToolkitEnableINotifyPropertyChangingSupport=true`, the members must be preserved as well —
enabling the feature without rooting the event does **not** fix this.

**Option B: turn trimming off for macOS builds.**

```xml
<PropertyGroup Condition="'$(RuntimeIdentifier)' != '' and $([MSBuild]::IsOSPlatform('OSX'))">
  <PublishTrimmed>false</PublishTrimmed>
</PropertyGroup>
```

Note for framework-dependent publishes (e.g. producing a plain `Ryujinx.dll` layout): the trim property still
applies, and MSBuild fails with **NETSDK1102** ("Optimizing assemblies for size is not supported for the selected
publish configuration") unless the publish explicitly passes `-p:PublishTrimmed=false`.

**Option C: keep trimming, but fail the build when the contract breaks.** Add a post-publish metadata assertion
(`PropertyChanging` event present on `ObservableObject`) so a future regression cannot ship silently.

### Additional context

[[TBD: 可选：附上最小 probe 工程与两份 DLL 的元数据 dump]]

---

## 2. 证据附录（内部用，提交时可删）

| 项 | 值 |
|---|---|
| 裁剪版 sha256 / 大小 | `db457d75…` / 33,280 B |
| NuGet 原版 sha256 / 大小 | `19b2144f…` / 146,760 B |
| 类型数 | 18 vs 112 |
| 事件 | 仅 `PropertyChanged` vs `PropertyChanged + PropertyChanging` |
| 程序集引用 | CoreLib 10.0.0.0 vs System.Runtime 8.0.0.0 |
| 复现耗时 | window creation 阶段 0.86s 即崩 |
| 裁剪开关 | `src/Ryujinx/Ryujinx.csproj:34` `<PublishTrimmed>true</PublishTrimmed>`（RID 条件组内） |
| 源码构建对照 | 同 commit `-p:PublishTrimmed=false` 可正常建窗口，无需替换 DLL（t4） |
| 本仓库处置 | `scripts/build-native-app.sh` 固定替换 + 自检断言 |

## 3. 占位符索引

| 占位 | 回填来源 |
|---|---|
| [[TBD: t5 结论]] | t5 评审 |
| [[TBD: 目标仓库/模板]] | 定稿时确认 |
| [[TBD: 提交时复查最新 release]] | 定稿时 |
| [[TBD: Windows/Linux 对照]] | t5 建议 |
| [[TBD: 附件]] | 定稿时 |
