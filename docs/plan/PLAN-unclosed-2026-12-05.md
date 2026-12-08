# 计划书 — 三项未闭合（F4 / coreclr 补丁 / CFBundleVersion）

- 出稿：2026-12-05 · 状态 **D1–D6 已全采纳，2026-12-05 22:00 起执行** → W3 闭合 / W1 阶段性收敛 / W2 停在 Xcode gate（详见文末 **## 执行记录**）
- 对象：`/Applications/Ryujinx.app`（源码重建版 arm64 / .NET 11 / `1.4.0+6639e2d`）
- 依据：[`STATUS.md`](../STATUS.md)、[`ROUTE-B-stability.md`](../reports/runtime/ROUTE-B-stability.md)、[`coreclr-patch-feasibility.md`](../reports/runtime/coreclr-patch-feasibility.md)、[`DIAG-interposer`](../docs/diag/DIAG-interposer-2026-12-05.md)、[`REVIEW round2`](../docs/diag/REVIEW-coreclr-patch-round2-2026-12-05.md)
- 判定口径：每条都有**可执行判据**（命令 + 期望输出），不写“预计会好”。

---

## 0. 一页摘要

| 工作流 | 目标 | 判据（可验） | 机时 | 需你人工介入 | 失败退路 |
|---|---|---|---|---|---|
| **W3** 打包版本化 | 消灭 `CFBundleVersion` 占位符，并把“源码重建”变成一条可重复命令 | `plutil -p` 无 `%%`；`PlistBuddy` 读回 `1.4.0`；`codesign --verify --deep --strict` exit 0 | ~1.5 h | 无 | 只改 Info.plist + 重签（10 min 手工路径） |
| **W1** F4 退出源定位 | 查清 25 s / 53 s / 913 s 三次“干净退出”是谁发起的 | 探针日志出现唯一发起者（signal / CloseReason / ObjC 栈）；阳性对照必须命中 | ~2.5 h | 屏幕解锁或允许前台一次 | 停止投入，改 harness watchdog，不再阻塞 W2 |
| **W2** coreclr B 补丁 | 用同 tag 重建的 `libcoreclr.dylib` 真正消除 `EXC_GUARD` | 5 行 repro 不再产生守卫杀；托管异常仍可打印；30 min ×2 零新 `.ips`，帧率 ≥ 48.33 / 55.68 FPS | ~5 h（含 1 h Xcode） | 装 Xcode + `sudo` 密码 | 连续 3 次失败 → A 变体 → 仍失败则停在“现状 + 文档” |

合计 ≈ **9 h 墙钟 / 2–3 个时段**。三项互相独立可单独叫停，**W2 之外的投入全部 ≤ 2.5 h 且可回滚**。

## 1. 排序与依赖

```
W3 ──┬──► W1        （W1 要重建一次带探针的 app；W3 把重建变成一条命令）
     └──► W2 (S4)  （W2 的打包、重签、验收复用同一脚本）
Xcode（你装） ──► W2
屏幕解锁/前台（你） ──► W1
```

理由：先把**最便宜且被后两项复用**的 W3 做掉；W1 只碰托管层、零系统权限、失败不损失；W2 最贵且依赖外部下载，放最后。

---

## 2. W3 — `CFBundleVersion` 占位符（顺带把源码重建脚本化）

### 2.1 事实（已核对，不是推测）

| 项 | 值 |
|---|---|
| 占位符位置 | `build/t4/Ryujinx/distribution/macos/Info.plist:39`（`CFBundleLongVersionString`）、`:49`（`CFBundleVersion`） |
| 谁负责替换 | 只有 CI 包装脚本 `create_macos_build_ava.sh:70-72`（`sed` 两个占位符后**再**签名一次） |
| 谁不替换 | `create_app_bundle.sh:25`（只 `cp Info.plist`）；我们的源码重建就是走这条，所以占位符进了 `/Applications` |
| 官方 tarball | `CFBundleVersion=1.4.0`、`CFBundleShortVersionString=1.3`（已用 `tar -xzOf` 核对）→ 说明上游发布链确实替换过，属**我们的路径缺陷**，不是上游 bug |
| 当前 `/Applications` | `CFBundleVersion = %%RYUJINX_BUILD_VERSION%%`，`CFBundleShortVersionString = 1.3` |
| 附带缺口 | 该 app **没有** `Contents/Resources/build-info.json`（`build-native-app.sh` 那条路会写 provenance，源码路径不会）→ 重建不可追溯 |

### 2.2 步骤

| # | 动作 | 文件 | 判据 |
|---|---|---|---|
| S1 | 新增 `scripts/build-source-app.sh`：preflight（dotnet SDK 11 / clang / `create_app_bundle.sh` 存在）→ `dotnet publish -c Release -r osx-arm64 --self-contained -p:Version=… -p:SourceRevisionId=…` → 调 `create_app_bundle.sh` → `sed` 两个占位符（GNU `sed -i`，**不要** `.bck`）→ **再签一次**（顺序对齐上游 70-72 → 89）→ `plutil -lint` + `codesign --verify --deep --strict` + entitlement 断言 → 可选 `--install`（`ditto` 前做时间戳备份）→ 写 `Contents/Resources/build-info.json` | `scripts/build-source-app.sh`（新） | `--check` 模式 exit 0；`--help` 有 6 个开关 |
| S2 | 版本来源：默认 `git -C build/t4/Ryujinx describe --tags --always` → `1.4.0` / `6639e2d`；可用 `--version` / `--git-hash` 覆盖 | 同上 | `build-info.json` 里同时出现两个值 |
| S3 | 用 S1 重建并安装 | 同上 | `PlistBuddy -c 'Print :CFBundleVersion'` → `1.4.0` |
| S4 | 文档：`scripts/README.md` 增一节（与现有 13 节同格式） | `scripts/README.md` | 目录行同步 |
| S5 | 回归：启动 app → 关于页 banner 与 `AssemblyInformationalVersion` 一致；Finder 显示简介读的是 `CFBundleShortVersionString`（=1.3，D3 刻意不动） | — | `PlistBuddy :CFBundleVersion` → `1.4.0`；`mdls -name kMDItemVersion` → `1.3`（**该 API 读 ShortVersionString，不能用来判 CFBundleVersion** — 执行记录 D-01） |
| S6 | 更新 `STATUS.md` 瑕疵行 | `STATUS.md` | 该项从“未闭合”移出 |

### 2.3 明确不做

- `ReleaseInformation.cs:12-15` 的四个常量（`%%RYUJINX_*`）**不通过 IL 改写修**：`IsValid` 为假时回落到 `AssemblyInformationalVersion`，关于页已经正确；改它要 IL 编辑，收益为零。
- `CFBundleShortVersionString` 建议**保持上游的 `1.3`**（D3 见 §6）。

---

## 3. W1 — F4：三次“干净退出”到底谁干的

### 3.1 已知事实与已排除项

| 事实 | 来源 |
|---|---|
| 三次退出：25 s / 53 s / 913 s，**exit code 0**，`0` 新 `.ips`，日志无异常 | `ROUTE-B-stability.md` §4 |
| 形态是“窗口线程先结束 → guest 线程 `TerminationRequested` → 停音频 → 关 `ServiceNv` → 销毁 Vulkan → exit 0” | 同上 |
| 排除：显示休眠（`caffeinate` 全程）、shader cache（隔离 home）、`pkill -f Ryujinx`（进程已改名 `rt18`）、SIGTERM（那会是 143 且无 teardown） | 同上 |
| 线索：第二轮死前 10–20 s，unified log 有 WindowServer 把**键盘事件**投给 `rt18` 的窗口 | 同上 §4 补充 |
| 两轮 20 min 跑满时**没有**退出（跑前 6 s 把 Finder 抢到前台） | 同上 §3.1 |

结论：原计划“需要 UI 自动化权限（TCC 辅助功能）”这条前提**不必成立**——我们有自己的源码，可以在进程内自证。

### 3.2 方法：进程内探针（零 sudo、零 TCC、零 Xcode）

| # | 动作 | 插入点 |
|---|---|---|
| S1 | `PosixSignalRegistration`（SIGTERM/SIGINT/SIGHUP/SIGQUIT）→ 打印信号号 + 时间 | `src/Ryujinx/Program.cs:195`（`StartWithClassicDesktopLifetime` 之前） |
| S2 | `desktop.ShutdownRequested` → 打印 `IsRequested` + `Environment.StackTrace` | `src/Ryujinx/UI/RyujinxApp.axaml.cs:85`（`OnFrameworkInitializationCompleted`） |
| S3 | `MainWindow.Closing` → 打印 **`CloseReason`**（Avalonia 12 有该字段）+ 栈 | 同上（已有 `desktop.MainWindow = new MainWindow()`） |
| S4 | `ProcessExit` → 打印时间戳（该钩子已存在，只加日志） | `src/Ryujinx/Program.cs:255` |
| S5 | 输出：`~/Library/Logs/Ryujinx/exitprobe.log`，每行 `Flush()`；全部用 `RYUJINX_EXIT_PROBE=1` 门控，默认路径零开销 | 新文件 `src/Ryujinx/UI/Helpers/ExitProbe.cs` |
| S6（备选，仅当 S1–S4 无信息，+30 min） | ObjC `NSApplicationWillTerminateNotification` 观察者 + `+[NSThread callStackSymbols]` → 判定是否 AppKit / AppleEvent 发起 | 同上 |

### 3.3 场景矩阵（4 轮，每轮 ≤ 15 min）

| 轮 | 条件 | 期望 |
|---|---|---|
| C1 阳性对照 | 进程跑起来后 `osascript -e 'tell application "rt18" to quit'` | 探针**必须**命中（否则探针无效，先修探针） |
| C2 | 锁屏 + 前台 | 复现历史退出 → 抓发起者 |
| C3 | 解锁 + 前台，不碰键鼠 | 观察是否仍退出 |
| C4 | 后台（Finder 前台）+ 无干扰 15 min | 预期不退出（对比 C2） |

### 3.4 判据与结案分支

- **判据**：`exitprobe.log` 能给出唯一发起者（`signal=…` / `CloseReason=…` / ObjC 栈首帧）。
- 分支 A（AppleEvent / 外部 quit，阳性对照同形）：F4 结案为**外部干扰**，更正 `ROUTE-B-stability.md` §4，稳定性验收口径改为“无外部干扰 30 min ×2”（现有两轮 20 min 已满足 80%，再补 1 轮 30 min 即可）。
- 分支 B（AppKit 自动 terminate，如 app-nap / 显示器重配置）：加缓解（`NSProcessInfo.beginActivity` 或关自动终止），再跑 30 min。
- 分支 C（信号来自 `launchd` / 外部 `kill`）：记录 sender，同分支 A 处理。
- **退路**：两轮仍无线索 → 停止投入，测试 harness 加 watchdog（记录 + 自动重启），文档标注“环境相关、不阻塞”，W2 照常进行。

---

## 4. W2 — coreclr B 补丁（唯一能真正消除 `EXC_GUARD` 的路）

### 4.1 前置已就绪 / 仍缺

| 项 | 状态 |
|---|---|
| 根因 + 机制 | ✅ 已闭合（`DIAG-exc-guard` + `DIAG-interposer` §6.2） |
| 补丁 B | ✅ 153 行 / 7 hunk，round2 **accept**（`REVIEW-coreclr-patch-round2`） |
| 守卫条件 | ✅ 实证：**异常投递挂起态**可写；用户 `thread_suspend` 仍 137（`DIAG-interposer` :99）→ 只能改代码，不能靠 interposer |
| 目标二进制 | ✅ `~/.nuget/packages/microsoft.netcore.app.runtime.osx-arm64/11.0.0/…/libcoreclr.dylib`，**5,451,056 B**（与 t8 测的同一颗） |
| 源码锚点 | ✅ tag `v11.0.0` = `deae2e32bf0e018e09d64597b7c59b62b73bb3ce`（89 MB / 14 s 实测）→ **复测不成立**：2026-12-05 codeload 实测 25.8–28.4 KB/s、89 MB ≈ 57 min，见执行记录 **D-05**；缓存 tarball 已就位，无需重下 |
| **Xcode** | ❌ 缺（只有 CLT 17.0.0；`debugserver` 不存在；`/Applications/Xcode.app` 不存在）→ **唯一 P0 阻塞** |
| 磁盘 | ✅ 181 G 可用（Xcode ~10 G + 构建峰值 ~15 G） |
| 本机 `sudo` | ⚠️ 需密码（`sudo -n` 失败）→ 3 条命令必须你亲手跑 |

### 4.2 步骤

| # | 动作 | 命令/产物 | 判据 |
|---|---|---|---|
| S0（人工） | 装 Xcode 并切换 | App Store / `xcodes` 任选；`sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer`；`sudo xcodebuild -license accept`；`sudo xcodebuild -runFirstLaunch` | `xcodebuild -version` 有输出；`xcrun --find debugserver` 命中 |
| S1 | 取源码 + 打补丁 | `curl -L codeload.github.com/dotnet/runtime/tar.gz/refs/tags/v11.0.0`；`git apply --check reports/runtime/coreclr-patch-B.diff` | `--check` 0 fuzz；顺带闭合 §7.1 四项纸面项（成员名 / 头文件行号 / `LPCONTEXT` 形参 / `ARM_DEBUG_STATE64_COUNT`） |
| S2 | 构建 | `./build.sh clr+libs -c Release -arch arm64`（`CMAKE_OSX_DEPLOYMENT_TARGET=14.0`） | 产出 `libcoreclr.dylib`；`otool -l` 的 `minos` 仍为 14.0（不是 27.x） |
| S3 | **秒级验证（不进 app）** | multifile publish 后替换 dylib；跑 `byte-patch-validation.md` §2.2 的 5 行 repro（`repro2`） | ① 原 `EXC_GUARD` 不再出现；② **反向判据**：故意触发一个托管异常仍能打印堆栈（不能变成挂死/静默） |
| S4 | 打包 | `scripts/build-source-app.sh --multifile --coreclr <patched>` | `libcoreclr.dylib` 位于 `Contents/MacOS/`（可直接替换），整包 `codesign --verify --deep --strict` exit 0，entitlements 仍含 `hypervisor` |
| S5 | 验收 | `use_hypervisor` = false / true 各 **30 min**，隔离 home（避开 30 MB shader cache 挂死） | 0 `EXC_GUARD`、0 新 `.ips`、0 `Unhandled exception`；帧率 ≥ 48.33 / 55.68 FPS |
| S6 | 回滚 | `scripts/lib/patch-coreclr.sh --revert --full`，或 `~/Downloads/Ryujinx-hack-2026-12-05.app.bak` | `codesign --verify` exit 0，游戏可跑 |

### 4.3 为什么交付形态建议“多文件”（D5）

现在的 app 是**单文件自包含**：`Contents/MacOS/Ryujinx` = 150,094,384 B，`libcoreclr.dylib` 被嵌在 bundle 里（`Contents/Resources/dotnet` 不存在）。要换 coreclr 就必须重打包 apphost；而 `publish` 时 `PublishSingleFile=true` 硬编码在 `src/Ryujinx/Ryujinx.csproj:32`。

> ⚠️ **本节结论在执行中作废（D-03 / F-D5-MULTIFILE）**：macOS 27 上 `--multifile` 产物**不可签名**——`Contents/MacOS` 下除主可执行文件外一切被 codesign 当嵌套代码，先签 316 个载荷文件仍报同一错（`Ryujinx.deps.json`）。实际采用**单文件 + runtime pack 副本**（`NUGET_PACKAGES` 指向含补丁版 coreclr 的副本）；回归口径可用 t3 launcher bundle 的 `Contents/Resources/dotnet/…/libcoreclr.dylib`（本就是普通文件）。见执行记录 D-03。

- 选 **多文件 self-contained**（`-p:PublishSingleFile=false`）：`libcoreclr.dylib` 成为普通文件 → 可替换、可 `otool`、可回滚，**成本 0**。
- 选单文件：需重写 bundle 头（同 tag 重嵌），成本约 **+2 h**，只换来“一个文件”的体面，无功能收益。

### 4.4 止损

`git apply` 或首建**连续 3 次**失败 → 转 A 变体（+15 行 abort，review 已判为“止损/对照，不是修复”）→ 仍失败则**暂停该路线**，保留现状（能玩、软 JIT 可跑、概率性崩溃）+ 完整文档；不无限投入。

---

## 5. 时间线与人工介入点

| 时段 | 内容 | 需要你做什么 |
|---|---|---|
| 时段 1（~1.5 h） | W3：脚本 + 重建 + 安装 + 验证 | 无（装完 app 后我会做一次启动冒烟） |
| 时段 2（~2.5 h） | W1：探针 + 4 轮场景 | ① 至少有一轮让机器**解锁且前台**；② 阳性对照时别关终端 |
| 时段 3（~5 h） | W2：Xcode → 构建 → 验证 → 打包 → 30 min×2 | ① 下载/装 Xcode（Apple ID）；② 3 条 `sudo` 命令；③ 验收时 60 min 内不要切前台/锁屏 |

Xcode 下载可与时段 1/2 **并行**（后台下载不影响 W3/W1）。

## 6. 请审核的决策项

| # | 决策 | 我的推荐 | 备选 |
|---|---|---|---|
| D1 | 顺序 W3 → W1 → W2 | **采纳** | 先 W2（省掉两次小投入，但 Xcode 没到位就干等） |
| D2 | W3 是否顺带把源码重建封成 `scripts/build-source-app.sh` + provenance | **采纳**（否则 W1/W2 每次手工 4 条命令，且 app 至今无 `build-info.json`） | 只改 Info.plist（10 min，但不可追溯） |
| D3 | `CFBundleShortVersionString` | **保持 `1.3`**（与官方 tarball 一致，diff 最小） | 改 `1.4.0` |
| D4 | W1 若证实是外部 quit，是否直接结案 | **采纳**，验收改为“无外部干扰 30 min ×2” | 继续钻到 AppKit 内部（+2 h，收益低） |
| D5 | W2 交付形态 | **多文件 self-contained** | 单文件重打包（+2 h） |
| D6 | 总预算 | **9 h 上限，超时即停在“现状 + 文档”** | 不限 |

## 7. 风险与对策

| 风险 | 概率 | 对策 |
|---|---|---|
| Xcode 与 macOS 27 SDK 不匹配，`build.sh` 版本检查失败 | 中 | 用最新 Xcode；必要时 `-p:` 覆盖版本检查；先跑 `./build.sh -h` 看要求 |
| `cmake 4.5.1` 对 repo 旧子工程报策略错误 | ~0.3 | `-DCMAKE_POLICY_VERSION_MINIMUM=3.5` |
| 补丁方向错（挂死 / 丢崩溃报告） | 中 | S3 的**双向判据**（守卫杀消失 **且** 托管异常仍可打印），秒级发现，不浪费 30 min |
| 重签破坏 `hypervisor` entitlement | 低 | 脚本内断言 `codesign -d --entitlements` 含 8 项（已知去掉它会 `hv_vm_map` Denied） |
| 探针引入 Heisenbug | 低 | env 门控，默认零开销；C2/C4 对照 |
| 30 MB shader cache 导致 `Gpu.LoadShaders` 挂死 | 高（已知） | 测试统一用隔离 home，不带缓存 |
| 锁屏导致 W1 无法注入事件 | 中 | 场景矩阵显式包含解锁轮；探针不依赖事件注入 |

## 8. 本次范围外（不做）

1. 单文件重打包（除 D5 选它）
2. `ReleaseInformation` 四个常量的 IL 改写（cosmetic）
3. Rosetta 路线长时验证（t15 已结，本次不动）
4. 向 `dotnet/runtime` 提 issue/PR（材料在 `docs/pr/`，**等 W2 有实证再发**才有分量）
5. 向 Ryujinx 提 toolkit 裁剪 issue（材料就绪，独立小任务，可随时插队）
6. GUI 功能/性能调优、shader cache 迁移、手柄/音频问题

## 9. 附录：开工后可直接复制的命令

```bash
# W3
scripts/build-source-app.sh --check
scripts/build-source-app.sh --version 1.4.0 --git-hash 6639e2d --install
/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' /Applications/Ryujinx.app/Contents/Info.plist
plutil -p /Applications/Ryujinx.app/Contents/Info.plist | grep -c '%%'   # 期望 0
mdls -name kMDItemVersion /Applications/Ryujinx.app

# W1
RYUJINX_EXIT_PROBE=1 caffeinate -d -u -- /Applications/Ryujinx.app/Contents/MacOS/Ryujinx >/tmp/probe.log 2>&1 &
osascript -e 'tell application "Ryujinx" to quit'   # C1 阳性对照
rg 'exitprobe' ~/Library/Logs/Ryujinx/exitprobe.log

# W2
curl -L -o /tmp/runtime-11.0.0.tar.gz \
  https://codeload.github.com/dotnet/runtime/tar.gz/refs/tags/v11.0.0
cd /tmp/runtime-11.0.0 && git init -q . && git apply --check \
  /Users/crymang/Works/temp/reports/runtime/coreclr-patch-B.diff && echo APPLY_OK
./build.sh clr+libs -c Release -arch arm64
otool -l artifacts/bin/coreclr/osx.arm64.Release/libcoreclr.dylib | grep -A3 LC_BUILD_VERSION
```

---

**审核请求**：只需回 §6 的 D1–D6（同意就写“全采纳”）。确认后我按 W3 → W1 → W2 顺序开工，每完成一项更新 `STATUS.md` 并向你报判据结果。

---

## 执行记录（2026-12-05 22:00 → 2026-12-06 00:2x）

- 触发：D1–D6 全采纳，执行顺序 W3 → W1 → W2。
- 本文只写**已发生的事实**；未执行项在 §E6 单列，勿当已做。
- 记录者：verifier（t11 集成）。事实来源为各流产物 + 本轮实测复核；**本轮未改** `scripts/`、`build/t4/Ryujinx/src/`、`reports/`，未动 `/Applications`（未重装），未 `git commit`、未提 PR。

### E0 三项状态

| 项 | 状态 | 依据 |
|---|---|---|
| **W3** 打包版本化 + 脚本化 | ✅ **闭合** | 六条判据 + §0 三门禁全部 pass（`reports/runtime/verify-w3-2026-12-05.md`）；评审 t3 needs_revision → t12 修复 → t13 **pass**（绑定字节 `111ccd77…`） |
| **W1** F4 退出发起者 | ⚠️ **未闭合，但已收敛** | C1/C1b 阳性对照命中；C2/C3/C4 901/721/723 s 未复现历史退出；A/B/C 以可复验判据排除；评审 t7 → t14 → t15 → t16 → t17 **pass** |
| **W2** coreclr B 补丁重建 | ✅ **已完成并实装**（2026-12-06，见 **E7**） | gate 修订为三元判据后通过（Xcode 27.2 / SDK 27.2 / debugserver 在位）；`build.sh clr+libs` **18m45s**；双向判据 a/b 成立；**单文件包不携带换过的 coreclr** → 改 launcher 布局实装 |

**最终安装形态（2026-12-06 00:0x 快照，已被 E7 取代）**：`/Applications/Ryujinx.app` = 单文件自包含、`CFBundleVersion=1.4.0`、`CFBundleLongVersionString=1.4.0-6639e2d`、`CFBundleShortVersionString=1.3`、`Contents/Resources/build-info.json` 824 B（`git_hash=6639e2d` / `git_describe=Canary-1.4.4` / `mode=single-file`）、`codesign --verify --deep --strict` **rc=0**；目录 `inode=59685265`、`mtime=1796480548` 未变。
该包**不含 W1 探针**（抽出 `Ryujinx.dll` 的 `ExitProbe` / `RYUJINX_EXIT_PROBE` 命中数 0；探针版同法抽得 `RYUJINX_EXIT_PROBE` utf16×4）。

### E1 每流实际耗时（墙钟；起点取任务创建时间，终点取最后一次复审完成）

| 流 | 墙钟 | 关键时间点（本地时钟） | 计划预算 | 结果 |
|---|---|---|---|---|
| **W3** | **≈57 min** | 任务创建 22:00:27 → 三次安装 22:13:45 / 22:17:27 / **22:22:46（最终）** → 独立验证 22:25–22:31 → 评审 r1 22:42（needs_revision）→ 修复 22:43–22:49（脚本 22:47:13、README 22:49:12）→ 复审 r2 22:57（pass） | 1.5 h | 闭合 |
| **W1** | **≈2 h 06 min** | 任务创建 22:01:06 → 矩阵 N1 22:33:19 / D1 22:34:18 / C1 22:39:03 / C2 22:42:18–22:57:19 / N2 22:58:17 / C1b 22:58:53 / C3 22:59:37–23:11:38 / C4 23:11:47–23:23:50 → N3 23:44:49–23:56:51 → 报告 23:25 → 独立验证 23:26–23:36 → 评审 r1 23:42 → 修复 23:44（含 F-04 重建）→ 复审 r2 00:00（needs_revision）→ 修复 00:04 → 复审 r3 00:07（pass） | 2.5 h | 收敛未闭合 |
| **W2** | **≈36 min** | t4 gate 22:01→22:08（≈6 min）→ t8 gate 复核 23:36–23:37 → S1 离线核验 23:38–00:05（≈30 min）→ **无 S2** | 5 h | 停在 gate |
| 合计 | **≈3 h 40 min** | — | 9 h | 余量充足（W2 的大头未消耗） |

> 时间点取自备份目录名、`build-info` 的 `build_time`、各轮 `summary.txt`、报告与评审文件 mtime；其中「任务创建 → 首个产物」之间含模型推理时间，属**推断**（无法从产物反推）。

### E2 判据结果

**W3（计划 §2.2 S1–S6 + §0 门禁）**

| 判据 | 结果 |
|---|---|
| S1 `--check` exit 0；`--help` ≥6 开关 | pass（`--check` rc=0；`--help` 实测 **14** 个开关） |
| S2 `build-info.json` 同时含 version + git_hash | pass（安装包 1.4.0 / 6639e2d） |
| S3 `PlistBuddy :CFBundleVersion` → 1.4.0 | pass |
| S4 `scripts/README.md` 目录行同步 | pass（§15 + §15.1–15.7；§11 文件表已加行） |
| S5 关于页 `1.4.0+6639e2d`；mdls 读 ShortVersionString | pass（apphost 内 `1.4.0+6639e2d` ×31、`1.4.4+6639e2d` ×0；mdls = 1.3，见 D-01） |
| S6 `STATUS.md` 该项从「未闭合」移出 | pass |
| §0 门禁：`plutil` 无 `%%` / PlistBuddy 1.4.0 / `codesign` exit 0 | pass（`%%` 命中 0；codesign rc=0；entitlements 8 项含 hypervisor） |
| 额外：`--out` 非破坏性、`.ips` 差集为空 | pass（inode/mtime/sha256 全一致；递归 326 条差集空） |

**W1（计划 §3.4 判据）**

- 阳性对照 C1/C1b **命中**：`desktop.ShutdownRequested` + `window.Closing close_reason=ApplicationShutdown` + `desktop.Exit exit_code=0` + ObjC 栈 `-[NSApplication(NSAppleEventHandling) _handleAEQuit]`；t6 独立复现（9/9 行格式完整）。
- 历史形态 **未复现**：C2 901 s / C3 721 s / C4 723 s 全部存活到 harness 上限（137 = 夹具 SIGKILL），期间 `window.KeyDown` / `posix.signal` / `window.Closing` 计数 0。
- 分支 A/B/C **排除**（A：`terminate:` 必 SIGABRT 134 + `.ips`，无探针 C0b 同形；B：无 `NSSupportsAutomaticTermination` 且同走 `terminate:`；C：`kill -TERM` → 143 + `signal=SIGTERM number=15` + 无 teardown）。
- 退路分支**采纳** + 形态收敛：历史三次「exit 0 + 完整 teardown + 0 `.ips`」只能是「托管层 `Window.Close()` → lifetime 关窗 → `Main` 返回 0」（无正证）。
- 无探针长时对照 N3（开关不设，722 s）：未退出、`.ips` 差集 0、未建日志文件 ⇒ 排除「探针抑制退出」。

**W2（gate 二值判据）**

- `xcodebuild -version` 必须 exit 0：**不成立（exit 1）**。
- `xcrun --find debugserver` 必须返回路径：**不成立（exit 72）**。
- S1 离线前置**已完成**：缓存 tarball 92,845,435 B / sha256 `71fd13a6…`；tag `v11.0.0` → commit `deae2e32`… → tree `af6662e8…`；补丁 B（153 行 / 7 hunks）与 A 均 `git apply --check` **0 fuzz**；四项纸面事项 3 命中 + 1 纠正（`CONTEXT_SetThreadContextOnPort(mach_port_t Port, IN CONST CONTEXT *lpContext)`，不是 `LPCONTEXT`）。

### E3 偏离登记（计划假设 vs 实际）

| 编号 | 计划原文 / 假设 | 实际 | 处置 |
|---|---|---|---|
| **D-01** | §2.2 S5：`mdls -name kMDItemVersion` → `1.4.0` | 实测 **1.3**：`mdls` / Finder「版本」读的是 `CFBundleShortVersionString`，而 D3 要求它保持 1.3 —— 两条要求互斥 | 已回写 §2.2 S5（判据改为 `PlistBuddy :CFBundleVersion → 1.4.0` + `mdls → 1.3`）；实质目标（无 `%%`、`CFBundleVersion=1.4.0`、关于页 `1.4.0+6639e2d`）成立 |
| **D-02** | §2.2 S2：`git describe --tags --always` → `1.4.0` | 实测 tag 为 **`Canary-1.4.4`** ⇒ 默认构建 stamp **1.4.4**（banner `1.4.4+6639e2d`） | 复现安装包必须显式 `--version 1.4.0 --git-hash 6639e2d`（README §15.1 已写）；`build-info.json` 同时保留 `version` 与 `git_describe`，可追溯 |
| **D-03** | §4.3 / D5：推荐「多文件 self-contained」以便替换 `libcoreclr.dylib` | macOS 27 上 `--multifile` 产物**不可签名**：`Contents/MacOS` 下除主可执行文件外一切被当嵌套代码，先签 316 个载荷仍报 `Ryujinx.deps.json` 错 | **F-D5-MULTIFILE**：改「单文件 + runtime pack 副本（`NUGET_PACKAGES`）」；回归口径用 t3 launcher bundle 的 `Resources/dotnet/…/libcoreclr.dylib`；§4.3 已加作废注记 |
| **D-04** | W3 守卫（F-01 修复要求）：检测「Ryujinx 正在运行」 | 原裸名匹配会误伤同名无关进程 → 改为**路径锚定**（读 `CFBundleExecutable` + `ps comm` + `realpath`，只阻断落在 `<dest>/Contents/MacOS/<exe>` 的进程；裸名仅 warn） | 已实现并用 fixture（`rt99`）实测：dest 内运行 → rc=1 + 无 `.bak` + 哈希不变；`--force` → rc=0；dest 外同名 → rc=0 + warn |
| **D-05** | §4.1 / §9：源码 89 MB，「14 s 实测」 | `codeload` 实测 **25.8–28.4 KB/s**（20 s 采样 516,096 B；118 s 采样 3,346,432 B）→ 89 MB ≈ **57 min**；且不支持 Range 续传（`curl: (56)`） | **F-NET-CODELOAD**：复用缓存 tarball（92,845,435 B / sha256 `71fd13a6…`）；§4.1 已加注记 |
| **D-06** | §3.4：F4 期望「定位唯一发起者」 | 历史退出**未复现**（901/721/723 s 存活），发起者无法取得；A/B/C 全部以可复验判据排除；形态收敛到「托管层 `Window.Close()` → Main 返回 0」 | 采纳 §3.4 **退路分支**（harness watchdog + 文档标注「环境相关、不阻塞」）；限制如实记录：C3 名义解锁**实为锁屏**（`screen_locked=1`），且用 **Mario Golf** 而非历史 **DRAGON BALL**，负载不完全等价 |

### E4 遗留项（不影响结论）

**W3（cosmetic，4 条）**

1. `--help` 措辞仍写「Refuses while Ryujinx is running」——现在是路径锚定语义（同名但不在 dest 内只 warn），文案宜更新。
2. `realpath` 未列入脚本的 `require_cmd` 预检清单（失败时只会报命令不存在）。
3. README §15.7「保留命令实测 4→2」未注明是在**临时目录**做的（直接照抄到 `/Applications` 前需自行确认路径）。
4. 守卫的报错文案固定称「Ryujinx is running」，fixture（`CFBundleExecutable=rt99`）下也报同一句。

另：**N-02**（评审提示，非 finding）——`build-info.json` 只存 `source_diff` 摘要（`4 files changed…`），不存 diff 内容；源码树现已被 W1 探针改动，事后无法仅凭 provenance 复现安装包对应的源码状态。建议后续加 `source_diff_sha256` 或落一份 diff 副本。

**W1（cosmetic，4 条，来自 t17）**

1. §4.7 结论句「同一二进制」与同段「只差注释」不自洽（应为「同一源码、仅注释差异重建」）。
2. §10 第 5 条仍写「t14 修复轮（F-01..F-04）」，未提 t16。
3. §7「`ps -E` 在 macOS 不返回环境变量」与实测不符（本机 `ps -E` 会打印环境）；该探针本就未按矩阵条件执行，不作为证据。
4. §9 只列 `Retired/` 的 4 个 `.ips`，未含 t6 的 `232821/233244` 与 t16 的 `000139`（`000139` 已在 §7 披露）。

**未闭合（不是 cosmetic）**

- F4 根因**未结案**：仅形态收敛，无正证；再开实验需「解锁 + 前台」条件或历史现场等价负载。
- W2 **未构建**：S2–S6 全部空白。

### E5 证据索引（一行一个文件，标注证明什么）

**W3**

| 文件 | 证明什么 |
|---|---|
| `reports/runtime/verify-w3-2026-12-05.md`（440 行） | 独立复跑 W3 六条判据；`--out` 非破坏性（inode/mtime/sha256 全一致）；`.ips` 递归差集为空 |
| `reports/review/review-w3-2026-12-05.md`（26 KB） | 首轮评审 needs_revision：F-01 守卫裸名匹配、F-02 §15.6 bash 3.2 解释、F-03 缺回滚段、F-04 `--help` 缺 -h/--opt=value、F-05 参数校验晚于 publish；N-02 provenance 不存 diff |
| `reports/review/review-w3-round2-2026-12-05.md`（8 KB） | 复审 **pass** 并绑定字节 `111ccd77…`：F-01 路径锚定 fixture 实测、§15.6 两条探针复跑、三种非法调用 0.00–0.07 s 失败 |
| `scripts/build-source-app.sh`（863 行 / sha256 `111ccd77…`） | 交付物本体：publish → 组装 → 补版本 → 签名前写 provenance → 重签 → 校验 → 可选安装/冒烟 |
| `scripts/README.md`（455 行 / sha256 `5c00c3cf…`） | §15 全节：参数、流水线、版本来源、provenance、§15.6 multifile 不可签名、§15.7 回滚与保留 |
| `/Applications/Ryujinx.app`（inode 59685265 / mtime 1796480548） | 最终安装形态：单文件、1.4.0、build-info 824 B、codesign rc=0 |

**W1**

| 文件 | 证明什么 |
|---|---|
| `reports/runtime/F4-exitprobe-2026-12-05.md`（381 行 / 34,866 B） | 主报告：探针实现与门控、9 轮矩阵（N1/D1/C1/C1b/C2/C3/C4/N3/N2）、A/B/C 排除逻辑、已知退出缺陷 §5、限制 §10 |
| `reports/runtime/verify-w1-2026-12-05.md`（303 行） | 独立验证：默认路径零开销（31 s 运行 + 三处零产物）、`/Applications` 未动、C1 独立复现（9/9 行格式 + `_handleAEQuit`）、报告与日志逐条一致 |
| `reports/review/review-w1-2026-12-05.md`（12 KB） | 首轮评审 needs_revision：F-01 C0 归因错（`quit ok=0`、143 来自 reviewer SIGTERM）、F-02 成本数字、F-03 缺无探针长时对照、F-04 注释精度 |
| `reports/review/review-w1-round2-2026-12-05.md`（7.3 KB） | 二轮评审 needs_revision：F-05 N3 条件写反、F-02r 旧成本数字残留、F-06 时间线不一致 |
| `reports/review/review-w1-round3-2026-12-06.md`（6.6 KB） | 三轮评审 **pass** + 自洽扫描 + 9 个 `.ips` 台账 |
| `/tmp/w1/runs/<round>/{summary.txt,actions.log,sampler.log,exitprobe.log,console.log}` | 每轮原始证据：存活时长、退出码、动作时间线、5 s 采样、探针日志（N3 = `/tmp/w1/runs/N3-no-probe-long`；t16 临时探测 = `/tmp/w1/runs/ENVPROBE`） |
| `/tmp/w1/probe-app/Ryujinx.app`（1.4.4 / build_time 23:44:20） | 探针版产物（未安装）；`codesign` rc=0 |
| `~/Library/Logs/DiagnosticReports/{Retired/,}Ryujinx-*.ips`（9 个） | 4 个矩阵内（223649/223955/224155/225922）+ 2 个 W1 前历史（115300/185508）+ t6 的 2 个（232821/233244）+ t16 的 1 个（000139） |

**W2**

| 文件 | 证明什么 |
|---|---|
| `reports/runtime/xcode-status-2026-12-05.md`（174 行） | Xcode 缺失 gate：`xcodebuild -version` exit 1 / `debugserver` exit 72 / `Xcode.app` 不存在 / SDK 26.2；3 条 sudo 命令 + 5 条验收 |
| `reports/runtime/coreclr-build-2026-12-05.md`（302 行） | t8 gate 复核（23:36）+ S1 离线核验（tarball sha256、tag→commit→tree、A/B 零 fuzz、四项纸面 + 形参纠正）+ F-D5-MULTIFILE / F-NET-CODELOAD + S2 起跑命令 + 未执行项清单 |
| `reports/runtime/coreclr-patch-B.diff`（7.7 KB / 153 行 / 7 hunks） | 待编译的 B 补丁本体（round2 二审 accept） |
| `reports/runtime/coreclr-patch-A.diff`（3.4 KB） | 止损用 A 变体（同样零 fuzz） |
| `docs/diag/REVIEW-coreclr-patch-round2-2026-12-05.md` | B 补丁二审结论（accept）与 §2 Q② 四项待源码确认事项 |
| `reports/runtime/coreclr-patch-feasibility.md`（29 KB） | 可行性、构建耗时、字节补丁链路、止损原则 |
| `reports/runtime/byte-patch-validation.md` + `reports/runtime/evidence/byte-patch/` | t10 字节补丁链路与 5 行 repro 证据（W2 的 S3 将复用） |

**根因与通用**

| 文件 | 证明什么 |
|---|---|
| `docs/diag/DIAG-exc-guard-2026-12-05.md`（18 KB） | 根因：macOS 27 硬化 `thread_set_state` → `MachExceptionInfo::RestoreState` 三连 → `EXC_GUARD` SIGKILL |
| `docs/diag/DIAG-interposer-2026-12-05.md`（15 KB） | 守卫条件实证（异常投递挂起态可写、用户 `thread_suspend` 仍 137）→ 只能改代码 |
| `reports/runtime/ROUTE-B-stability.md` | 稳定性历史实测（2×20 min、FPS 55.68 / 48.33）与 F4 三次退出记录 |
| `reports/runtime/t18/t18{C,D}-*` | 两轮 20 min（hv off / on）存活、`.ips` 差集 0 |
| `~/Downloads/Ryujinx-hack-2026-12-05.app.bak`（206 MB） | 最后回滚退路（CFBundleVersion 1.4.0） |

### E6 未执行 / 空白（勿当已做）

1. **W2 全部构建步骤**：S0 人工装 Xcode（3 条 sudo 未跑）、S2 `./build.sh clr+libs`、S3 双向判据、S4 打包/签名断言、S5 hv off/on 各 30 min 验收、S6 回滚演练 —— **一律未执行**。
2. 单文件 bundle 头重嵌（计划 §4.3 的「+2 h」路径）未做。
3. `ReleaseInformation.cs:12-15` 四个常量的 IL 改写未做（计划 §2.3 明确不做）。
4. Rosetta x64 的长时进游戏验证未做（缺固件 + 机器占用）。
5. 向 `dotnet/runtime` 提 issue/PR 未做（等 W2 实证）；toolkit 裁剪 issue 未提。
6. 本轮**未重跑** 30 min 稳定性验收（沿用历史两轮 20 min + W1 三轮 900/721/723 s）。


---

### E7 补丁版实装 + 单文件交付弃用（2026-12-06 13:45）

- 触发：W2 收口后，要求把补丁版实装结果与「单文件交付候选被弃用」写入 STATUS 与本执行记录（t18 增量集成）。
- **一句话**：补丁 coreclr 已实装（**launcher 布局**，盘上可验 sha256/UUID、运行时可用 lsof 验），**单文件交付路线以字节级证据否决**。

#### E7.1 装了什么

| 项 | 值 |
|---|---|
| 安装时刻 | **2026-12-06 13:45:12**（证据：旧包被改名为 `Ryujinx.app.bak-20261206-134512` 的时间戳编码） |
| 布局 | launcher：`Contents/MacOS/Ryujinx` = **36,112 B** C 启动器；`Contents/Resources/dotnet/` = 私有 .NET 11 运行时（86 MB）；`Contents/Resources/app/` = 官方载荷（159 个顶层条目 = 107 程序集 + 51 个语言目录（各 1 个 `*.resources.dll`）+ `Ryujinx.runtimeconfig.json`；**递归 158 程序集**） |
| 体积 | **177 MB** |
| 版本 | `CFBundleVersion=1.4.0` / `CFBundleLongVersionString=1.4.0-a2b8127` / `CFBundleShortVersionString=1.3` |
| 签名 | `codesign --verify --deep --strict` **rc=0**；8 项 entitlements 含 `com.apple.security.hypervisor` |
| provenance | `Contents/Resources/build-info.json` = **1,096 B**（`generator=scripts/build-native-app.sh`、`source.tarball_sha256=93d324e89101a29c00b499e53798c6d0732e416e08aeaf76b5ca484497864e94`、`toolkit.assembly_sha256=19b2144fed9600d58a742a5a4a5fd7b10d4d0d2c2e79f5d8019307cf5657044f`） |

#### E7.2 补丁身份：三重证据（磁盘 + 运行时）

| 证据 | 实测 |
|---|---|
| sha256 / 大小 | `a0c5436deede66ca10bb1865407ba2147ccb0c8270d32998d723935a4626090b` / **5,422,720 B**（官方 runtime pack `7a42c04e…` / 5,451,056 B；系统运行时 `a639c9e7…` / 5,451,056 B —— 三者互不相同） |
| Mach-O UUID | `84716DCE-D096-3939-A830-128F78D20863`（arm64），与自建产物一致（W2 报告 §5.3） |
| 运行时实际加载 | `lsof -p 97226` → `txt REG 5,422,720 … /Applications/Ryujinx.app/Contents/Resources/dotnet/shared/Microsoft.NETCore.App/11.0.0/libcoreclr.dylib`；该进程另有 **161** 个 `Contents/Resources/dotnet` 路径映射 |

> 说明：pid 97226 于 13:46:55 以已知「主动退出」缺陷结束（见 E7.6），lsof 证据是会话仍存活时（13:47:3x）现场抓取的。


#### E7.3 单文件为什么被弃用：字节级证据

同参数、只换 runtime pack 的两份单文件包（`/tmp/w2/app` = NUGET_PACKAGES 指向补丁 pack；`/tmp/w2/app-official` = 官方 pack）：

```bash
$ stat -c '%s %n' /tmp/w2/app/Ryujinx.app/Contents/MacOS/Ryujinx /tmp/w2/app-official/Ryujinx.app/Contents/MacOS/Ryujinx
150106672 /tmp/w2/app/Ryujinx.app/Contents/MacOS/Ryujinx
150106672 /tmp/w2/app-official/Ryujinx.app/Contents/MacOS/Ryujinx
$ cmp /tmp/w2/app/…/Ryujinx /tmp/w2/app-official/…/Ryujinx
… differ: char 149812769, line 2089465
$ cmp -n 149812768 /tmp/w2/app/…/Ryujinx /tmp/w2/app-official/…/Ryujinx && echo PREFIX_IDENTICAL
PREFIX_IDENTICAL
```

**同尺寸 150,106,672 B；前 149,812,768 B 逐字节相同；差异只有尾部 293,904 B（含首差异字节；其后 293,903 B），全部落在代码签名区。** 换 coreclr 的构建参数没有改变产物。

**机理（本次补强，防止误读）**：单文件包的 bundle 头确实只有 assembly / deps / runtimeconfig 三类（347 条 = 345 / 1 / 1，**0 个 type-2 原生库、0 个 `.dylib` 条目**），但这**不等于**包里没有运行时——`nm -a` 在 apphost 里找到 **local 文本符号** `t _coreclr_initialize`（`0x1005aae00`）、`t _coreclr_execute_assembly`（`0x1005ab6d4`）（共 5 个 local coreclr 符号）：coreclr 是**静态链接进 apphost 模板**的，原生代码本来就不走 bundle 条目。

所以真正能判死的证据是这两条：

1. **对照包逐字节 diff**（上面那条命令）：换 pack 前后产物只差签名；
2. **全零假 coreclr 对照**（W2 报告 §5.2）：把 pack 里的 coreclr 换成 **1 MB 全零文件**，单文件包仍能构建并正常启动（pid 67950）——直接说明 pack 的 coreclr 不进入产物。

结论：装单文件包 = 跑 apphost 里那份**静态**coreclr，**无法用 sha256 在盘上确认它是不是补丁版**。


#### E7.4 教训（写进流程）

1. **补丁身份必须两侧验证**：磁盘（sha256 + UUID）+ 运行时（lsof 看实际映射路径与大小）。构建参数（`NUGET_PACKAGES` / `--coreclr`）不是证据——本次正是参数对了、产物没变。
2. **「bundle 里没有 type-2 条目」不能单独当证据**：本 SDK 的单文件 apphost 把 coreclr 静态链接进模板，原生代码不出现在 bundle 条目里。要用「对照包逐字节 diff」或「全零假 coreclr 仍能启动」这类**能证伪**的实验。
3. **交付形态在开工前就用最小对照实验定死**：同参数、只换 runtime pack，构建 2 份包比 apphost 字节（本次成本约 2 次 publish），比建完 3 h 才发现产物不可用便宜得多。

#### E7.5 取舍与代价

- 换来：coreclr 是**普通文件**，可 sha256 / UUID / lsof 三向验证；该形态当天用 MK8DX 跑过 **28:03（M1 轮，30 个采样点，0 守卫杀 / 0 新 .ips）**。
- 代价：载荷是**官方裁剪载荷**（158 程序集，含 CommunityToolkit.Mvvm 8.4.2 / `19b2144f…`），不是 W3 那条 **345 程序集**的源码构建；源码树的 W1 探针等改动不在其中。
- 若要「源码载荷 + 可验证 coreclr」同时成立，需要 bundle 后处理或 launcher + 源码载荷的组合——**本次未做**（见 E7.9）。


#### E7.6 同日新增的 `.ips` 台账（详见 STATUS §8）

| .ips | 时间 | pid | 帧链 | 归属 |
|---|---|---|---|---|
| `dotnet-2026-12-06-134658.ips` | 13:46:55 | 97226 | `PROCAbort ← RaiseFailFastException ← FailFastOnAssert() ← EbrCollector::EnterCriticalRegion()`（帧在 `libcoreclr.dylib` 内） | **已知「主动退出」缺陷在补丁版上仍存在** |
| `dotnet-2026-12-06-134735.ips` | 13:47:32 | 98701 | `PROCAbort ← TerminateProcess ← DispatchManagedException ← IL_Throw` | 启动后 11 s 未处理托管异常 → FailFast；**已定性** = 私有运行时缺 hypervisor entitlement → Denied（见 **E7.10**）；13:5x 重签后消失 |

**命名教训**：launcher 布局的进程名是 `dotnet`，崩溃报告落成 `dotnet-*.ips`；统计 `.ips` 时必须**同时匹配 `Ryujinx-*` 与 `dotnet-*`**，再按 pid 归属。

#### E7.7 备份迁移（外部动作，如实记录）

- 13:45:12 安装时旧包被改名为 `/Applications/Ryujinx.app.bak-20261206-134512`（175 MB，单文件源码构建 1.4.0，签名有效）；**该目录现已在 `/Applications`（本次集成复核时从 Trash 移回，只动这一项）**。
- **13:48:44 起，`/Applications` 下 5 个备份（4 个 `Ryujinx.app.bak-*` + hack 版）曾全部被移入 `~/.Trash/`**（现状：134512 已移回，其余 4 个仍在 Trash）（逐个验签：除 `.bak-20261205-221727` 为 INVALID 外均 OK）。本次集成**没有**移动或删除它们，只按现状记录。
- 回滚命令（含「备份仍在 Trash」的形态）见 STATUS §2.3；若 Trash 也被清空，退路是 hack 版或按 provenance 重建。


#### E7.8 时间账（W2 收口段）

| 阶段 | 结果 |
|---|---|
| gate（修订为三元判据） | 通过：`xcodebuild -version` → Xcode 27.2 / Build 27B52；SDK 27.2；`debugserver` 在位。旧判据「`xcrun --find debugserver` 命中」是**错误判据**（该命令永远 exit 72） |
| 构建 `./build.sh clr+libs -c Release -arch arm64` | **18 分 45 秒**，0 warning / 0 error；产物 minos 14.0 |
| 双向判据 | a（守卫杀消失）通过；b（托管异常仍能打印）通过 |
| 验收轮 | A launcher 无游戏 29:19；M1 launcher + MK8DX **28:03**（0 守卫杀 / 0 新 .ips）；M2B 单文件 + MK8DX 21:17（用户 13:38 叫停）；B 轮作废 |
| FPS | **参考项**：launcher 49.38（n=52）/ 单文件 53.00（n=30）；与历史基线 48.33 / 55.68 条件不同，不互比 |
| 实装 | 13:45:12（launcher 布局，177 MB，codesign rc=0） |

#### E7.9 本次未做 / 留白

1. **hv on 的 launcher + MK8DX 完整 30 min**：只跑到 28:03（M1），未补满。
2. **单文件候选的 hv off 轮**：未测（用户叫停，不新起进程）。
3. **FPS 硬判据**：用户 13:38 叫停，已降级为参考项，本轮不做结论。
4. **W2 的独立验证 t9 / 评审 t10**：未走（W2 以自己的 8 项验收收口）。
5. **源码载荷 + 可验证 coreclr** 的组合：需要 bundle 后处理，未做。
6. TOTK 加载 `Unexpected result "Denied"`：属用户正在进行的实验，未定性、未纳入本执行记录结论。


#### E7.10 交付后发现的 high 级问题：launcher 必须重签私有运行时（F-LAUNCHER-RUNTIME-ENTITLEMENTS，补记）

- 事实来源：W2 报告的补记 §13（runtime-engineer，2026-12-06 13:56）与队长 13:5x 的现场修复；本节只做**复核与文档收口**，未改任何代码/包。

**问题**：launcher 用 `execv` 把进程换成 `Contents/Resources/dotnet/dotnet`，而 macOS 的 entitlements 按**进程主映像**授予。微软原版 `dotnet` 只有 4 项（allow-dyld-env / allow-jit / disable-library-validation / get-task-allow），**没有 `com.apple.security.hypervisor`** → execv 之后整个进程失去硬件后端权限，`hv_vm_map` 返回 **Denied**（日志 `System.Exception: Unexpected result "Denied"`，路径 `Ryujinx.Cpu.AppleHv.HvVm.CreateAddressSpace`）。13:47:32 那条 `dotnet-*.ips`（pid 98701，`IL_Throw → DispatchManagedException → TerminateProcess → PROCAbort`）就是**分发这条 Denied 异常时**崩掉的形态。

**为什么之前没发现**：`build-native-app.sh --check` 只断言 **bundle** 的 8 项 entitlements，没有断言私有运行时主映像；「bundle 有 hypervisor、进程没有」这种组合能静默通过检查。

**处置（13:5x 现场完成）**：用 8 项 plist 重签 `Resources/dotnet/dotnet` + `libcoreclr.dylib` + `libclrjit.dylib` + `libhostfxr.dylib`，再 `codesign --force --deep` 重签整包。

**本次复核（13:5x 实测）**

| 断言 | 实测 |
|---|---|
| `codesign --verify --deep --strict /Applications/Ryujinx.app` | **rc=0** |
| `codesign -d --entitlements :- …/Resources/dotnet/dotnet` | **8 项**，含 `com.apple.security.hypervisor` |
| coreclr sha256（重签有没破坏补丁） | 仍 `a0c5436d…`（未变） |
| 三个 dylib 的 entitlements | 空 —— **正常且无害**（entitlements 只对主映像生效，dylib 上的不参与授权判定） |

**闭环证据**：重签后 `use_hypervisor=true` + 直接以 XCI 启动 TOTK：**3 分 21 秒**存活、**全程无 Denied**、**0 新 .ips**（队长实测 13:52:01，归入 W2 报告 §13.6；不与 §6 的 M1 轮混比——M1 是 hv off，只证明「补丁 coreclr 不触发守卫杀」）。

**教训（追加到 E7.4）**

4. **entitlements 要断言「进程主映像」，不是「bundle 目录」**：launcher 布局必须先验 `Contents/Resources/dotnet/dotnet` 的 8 项；只验整包会漏掉 `execv` 之后的权限丢失（本次代价：用户跑 TOTK 直接以 Denied 崩）。
5. **验收轮的条件要写进结论**：M1 是 hv off，不能拿来证明 hv 后端可用；hv on 的证明必须单独一轮（本次 3:21 无 Denied 才算闭环）。

