# ryujinx-macos27

macOS 27（`26C5035r` / Apple M1 Pro / arm64）上让 Ryujinx 重新可用：**根因取证 → coreclr 补丁 → 可签名打包 → 长时验证**。

当前实装 **`1.4.5+12f681a`**：源码载荷（372 项）+ 自建补丁 coreclr，launcher 布局，TotK 实测跑满 20 分钟零崩溃、零新 `.ips`。

> **接手先读**：[STATUS.md](STATUS.md)（唯一权威状态）→ 本 README → [scripts/README.md](scripts/README.md)（打包脚本手册）→ [docs/plan/PLAN-unclosed-2026-12-05.md](docs/plan/PLAN-unclosed-2026-12-05.md) 的执行记录。
>
> 历史：本仓库 2026-12-07 从 `~/Works/temp` 迁入；文档内出现的 `/Users/crymang/Works/temp/...` 一律等价于仓库根。
>
> ⚠️ **使用前先读 [DISCLAIMER.md](DISCLAIMER.md)**：本仓库不含游戏、ROM、密钥与模拟器二进制；只在合法拥有的游戏与自 dump 密钥下使用；按现状提供，无担保。

## 结论速览

| 问题 | 结论 |
|---|---|
| 为什么必崩 | macOS ≥ 26 硬化 `thread_set_state`：只有当目标线程仍被「内核异常投递」挂起时，进程才被允许写它的状态；否则直接 `EXC_GUARD` / `GUARD_TYPE_MACH_PORT` → SIGKILL。coreclr 的 forward-exception 路径（`MachExceptionInfo::RestoreState`）正好这么干，于是任何一次 Mach 异常 forward 都会静默打死进程。 |
| 怎么修 | 用 dotnet/runtime `v11.0.0` 同 tag 源码重建 coreclr：exception thread 不再调 `thread_set_state`，改为先在 faulting thread 上等 ack，再由该线程自己 `RtlRestoreContext` / `RestoreCompleteContext` 续跑。 |
| 怎么交付 | 单文件发布会把 coreclr 静链接进 apphost，换掉 runtime pack 不生效（已字节级证否）。⇒ **可执行代码放 `Contents/Resources/app`，薄 launcher 放 `Contents/MacOS`**，`libcoreclr.dylib` 成为普通文件、可用 sha256 断言。 |
| 证据 | **固定载荷、只换 coreclr**：同一 TotK 从「9 分钟必崩」变成「20 分 05 秒跑满、0 新 `.ips`」⇒ 补丁有效；12-06 那次崩溃的元凶是**官方裁剪载荷**，不是补丁。 |
| 遗留 | 主动退出（Cmd+Q / AppleEvent）仍 SIGABRT 134 + 1 个 `.ips`；最大化状态下窗口控件失效（见「已知缺陷」）。两者都与 `EXC_GUARD` 无关。 |

## 当前实装状态（2026-12-08）

| 项 | 值 |
|---|---|
| 安装路径 | `/Applications/Ryujinx.app` |
| 版本 | `CFBundleVersion` = `1.4.5`，`CFBundleLongVersionString` = `1.4.5+12f681a` |
| 布局 | `Contents/MacOS/Ryujinx` = C launcher；`Contents/Resources/app` = 372 项源码载荷（293 个 `*.dll`，含本地化资源程序集 + 运行时 native） |
| coreclr | `a0c5436d…` / 5,422,720 B（自建 B 补丁版；官方 `7a42c04e…` / 5,451,056 B 不同） |
| 签名 | ad-hoc；`codesign --verify --deep --strict` **rc=0**；payload apphost 8 项 entitlements 含 `com.apple.security.hypervisor` |
| 体积 | 179 MB |
| 验证 | TotK v1.0.0 + `use_hypervisor=true` + Vulkan：20 分 05 秒存活、0 新 `.ips`、3913 条 shader cache 正常加载；合并 `12f681a` 后进游戏 180 s 存活、0 新 `.ips` |
| 已验原件 | 仓库内 `artifacts/verified/Ryujinx.app`（`artifacts/` 不入库，仅本地工作副本） |
| 备份 | `~/Ryujinx.app.bak-src-1.4.0-20261208-165228`（替换前的 1.4.0 单文件包） |

> 已知 cosmetic 瑕疵：`CFBundleShortVersionString` 仍是 `1.3`（沿用上游 plist 模板），版本事实以 `CFBundleVersion` / `CFBundleLongVersionString` 为准。

## 根因

1. **内核侧**：macOS 26 起，`thread_set_state` 只对「因异常投递而被内核挂起」的线程放行；进程已经释放该异常后，任何写状态都会触发 `EXC_GUARD`（`kGUARD_EXC_THREAD_SET_STATE`），进程被 SIGKILL，无托管异常、无日志。
2. **coreclr 侧**：Mach 异常在 PAL 里要 forward 给托管处理器，转发后由 **exception thread** 用 `thread_set_state` 恢复 **faulting thread** 的上下文。此时内核已不持有 faulting thread 的异常 ⇒ 命中上面的硬化。
3. **表现**：官方 macOS 裁剪载荷进游戏约 5 s 抛异常 → forward → 17–23 s 必崩；不进游戏或不触发 forward 时不崩，因此这个缺陷一度被误读成「游戏/负载问题」。

取证材料：[docs/diag/DIAG-exc-guard-2026-12-05.md](docs/diag/DIAG-exc-guard-2026-12-05.md)（.ips 抽取、内核日志、静态分析）、[docs/diag/DIAG-interposer-2026-12-05.md](docs/diag/DIAG-interposer-2026-12-05.md)（mach interposer 实证）、`docs/diag/dotnet-repro/`（最小复现工程）、`docs/diag/probe_mach.c` 等探针源码。

## 补丁与交付

**coreclr** —— [patches/coreclr-macos27-machstate-B.patch](patches/coreclr-macos27-machstate-B.patch)（7 hunks，0 fuzz）：

- 新增 forward-exception 的 **ack 握手**（`SetForwardExceptionAck` / `WaitForForwardExceptionAck`），faulting thread 等 exception thread 记录完转发异常再续跑，避免重复劫持死循环；
- **续跑改在 faulting thread 自己身上**（`RestoreCompleteContext` / `RtlRestoreContext`），删除 exception thread 的 `pExceptionInfo->RestoreState(thread)`；
- [patches/coreclr-macos27-machstate-A.diff](patches/coreclr-macos27-machstate-A.diff) 是不改续跑位置的止损变体；
- 重建口径：`./build.sh clr+libs`（18m45s，产物 minos 14.0），补丁的完整 diff 与二审记录见 `reports/runtime/coreclr-patch-B.diff`、[docs/diag/REVIEW-coreclr-patch-round2-2026-12-05.md](docs/diag/REVIEW-coreclr-patch-round2-2026-12-05.md)。

**Ryujinx** —— 基线 `12f681a`（`Canary-1.4.5`）上加两处可复现补丁：

- [patches/ryujinx-net11.patch](patches/ryujinx-net11.patch)：TFM/SDK 升到 .NET 11；
- [patches/ryujinx-exitprobe.patch](patches/ryujinx-exitprobe.patch)：`RYUJINX_EXIT_PROBE=1` 时才启用的退出取证探针（默认零开销、不建文件）；
- 两者对新基线 `git apply --check` 均 rc=0。

**打包形态** —— 三条脚本，细节见 [scripts/README.md](scripts/README.md)：

| 脚本 | 用途 | 产物 |
|---|---|---|
| [scripts/build-source-patched-app.sh](scripts/build-source-patched-app.sh) | **当前交付形态**：源码多文件发布 + 补丁 coreclr → launcher 布局（含 coreclr sha256 断言、payload apphost 重签） | `artifacts/source-patched/Ryujinx.app` |
| [scripts/build-source-app.sh](scripts/build-source-app.sh) | 源码重建单文件包（版本化 + `build-info.json` provenance，用于日常/对照） | `--out` 指定 |
| [scripts/build-native-app.sh](scripts/build-native-app.sh) | 官方 tarball + 私有 .NET 运行时 + launcher（含 muxer 重签、`--rosetta` 过渡基线） | `--out` / `--install` |

## 仓库结构

```
STATUS.md                         唯一权威状态：实装、口径、台账、证据索引
docs/diag/                        根因取证：.ips、内核日志、静态分析、mach 探针、interposer、dotnet 最小复现
docs/plan/                        计划书与执行记录（E1–E7）
docs/pr/                          可发上游的 issue/PR 素材（dotnet/runtime、Ryubing）
docs/review/                      里程碑评审
patches/                          coreclr A/B + Ryujinx net11 / exitprobe（可复现补丁集）
reports/runtime/                  构建报告、稳定性矩阵、补丁 diff、原始证据（logs/csv/evidence）
reports/review/                   各轮评审报告
scripts/                          三条打包脚本 + scripts/lib/（launcher、apphost 解析、coreclr 替换）+ interposer
assets/entitlements.plist         打包用 entitlements（含 hypervisor）
build/t4/Ryujinx/                 上游源码树（含 4 处 TFM/SDK 改动 + 探针；**不入库**）
artifacts/                        组装产物与已验原件（**不入库**）
```

## 快速开始

```bash
# 0) 现状核对（不动任何东西）
/usr/libexec/PlistBuddy -c 'Print :CFBundleLongVersionString' /Applications/Ryujinx.app/Contents/Info.plist
shasum -a 256 /Applications/Ryujinx.app/Contents/Resources/app/libcoreclr.dylib   # 期望 a0c5436d…
codesign --verify --deep --strict /Applications/Ryujinx.app

# 1) 组装当前交付形态（前置：build/t4/Ryujinx 已 dotnet publish 到
#    bin/Release/net11.0/osx-arm64，且换入补丁 coreclr；组装前务必 rm -rf <publish-dir>/publish）
VERSION=1.4.5 LONG_VERSION=1.4.5+12f681a ./scripts/build-source-patched-app.sh

# 2) 安装（先备份到家的目录；/Applications 下的 .bak 会被清理类工具扫走）
cp -a /Applications/Ryujinx.app ~/Ryujinx.app.bak-$(date +%Y%m%d-%H%M%S)
rm -rf /Applications/Ryujinx.app && ditto artifacts/source-patched/Ryujinx.app /Applications/Ryujinx.app

# 3) 源码单文件包（不携带补丁 coreclr，仅对照/日常）
scripts/build-source-app.sh --check
scripts/build-source-app.sh --version 1.4.0 --git-hash 6639e2d --out ~/out

# 4) 官方 tarball 路线（私有运行时 + launcher，含 muxer 重签）
scripts/build-native-app.sh --check
```

想跑游戏实测，按 [STATUS.md](STATUS.md) §3 的口径记录：用 `CFFIXED_USER_HOME` 隔离、不带旧的 30 MB shader cache、同一时刻只跑一个占 GPU 的实例。

## 两条硬教训（别再踩）

1. **单文件发布不携带你换的 coreclr**：coreclr 静链接进 apphost 模板，换 `NUGET_PACKAGES` 里的 runtime pack 不生效。
   判据：与官方 pack 构建的对照包逐字节只差签名区（同尺寸 150,106,672 B、前 149,812,768 B 相同）；把 coreclr 换成 1 MB 全零文件照样能构建启动。
2. **entitlements 只对进程主映像生效**：launcher `execv` 到 `Resources/app/Ryujinx` 后，主映像是那个二进制；
   它若没有 `com.apple.security.hypervisor`，`hv_vm_map` 直接 `Denied`，表现为进游戏即崩。
   打包时必须重签主映像并断言（两个 launcher 类脚本都已内置）。

## 稳定性与验收口径

按 [STATUS.md](STATUS.md) §3，表述务必照此：

- **运行期**：零 `EXC_GUARD`、零新 `.ips`（按 pid 归属）。
- **主动退出（已知缺陷，单列）**：AppleEvent / Cmd+Q / 菜单 Quit → SIGABRT 134 + 1 个 `.ips`；验收表述为「主动退出允许 1 个已知 SIGABRT `.ips`」。
- **不得用「退出码 0」判优雅退出**：`kill -TERM` → 143 且无 teardown；AppleEvent quit → 134。
- **不得写「零崩溃」**：正确写法是「运行期零崩溃信号 / 主动退出有一个已知 SIGABRT」。
- **`.ips` 命名随布局变化**：launcher 布局的进程名是 `dotnet`，崩溃报告落成 `dotnet-*.ips`；统计必须同时匹配 `Ryujinx-*` 与 `dotnet-*`，再按 pid 归属。

## 已知缺陷与规避

| 现象 | 根因 | 处置 |
|---|---|---|
| 主动退出 SIGABRT 134 + 1 个 `.ips` | Avalonia 关停后静态析构 → `VSD_ResolveWorker` → `EbrCollector::EnterCriticalRegion()` 断言 → FailFast（`PROCAbort ← RaiseFailFastException ← FailFastOnAssert`）。**与探针无关、与补丁无关**，补丁版仍复现 | 单列缺陷；不影响运行期口径。详见 [STATUS.md](STATUS.md) §7 |
| 最大化状态下窗口红绿灯变灰、无法拖动缩放 | `window_startup.window_maximized=true` 时还原为铺满可见区域（四边贴边、无拖拽边框），且窗口不是 key window；launcher 布局（`CFBundleExecutable` ≠ 实际主可执行文件）加剧了 key 化异常 | 设 `window_maximized=false` 并给窗口尺寸（实测 1600×960 @120,100 正常）。见 [reports/runtime/WINDOW-CONTROLS-2026-12-08.md](reports/runtime/WINDOW-CONTROLS-2026-12-08.md) |
| 启动后卡在 `Gpu.LoadShaders` | 旧 shader cache（约 30 MB）与新载荷/驱动组合会挂死 | 测试用 `CFFIXED_USER_HOME` 隔离，不要复用旧 cache |
| 显示器睡眠时秒崩 | `Avalonia.Native RenderTimer` 报 -6661 | 长测前置 `caffeinate -d -u` |

## 备份与回滚

备份一律放家目录（`/Applications` 下的 `.bak` 曾被清理类工具移入废纸篓）；回滚前先 `codesign --verify --deep --strict` + `PlistBuddy` 核对版本。

```bash
# 回滚到「未打补丁的源码单文件 1.4.0」
test -d ~/Ryujinx.app.bak-src-1.4.0-20261208-100237 && \
  { rm -rf /Applications/Ryujinx.app && ditto ~/Ryujinx.app.bak-src-1.4.0-20261208-100237 /Applications/Ryujinx.app; }

# 从已验原件恢复当前形态（源码载荷 + 补丁 coreclr）
test -d artifacts/verified/Ryujinx.app && \
  { rm -rf /Applications/Ryujinx.app && ditto artifacts/verified/Ryujinx.app /Applications/Ryujinx.app; }
```

完整备份台账（含 `~/.Trash` 里 4 个旧包，其中 `.bak-20261205-221727` 已 **INVALID**）见 [STATUS.md](STATUS.md) §9。

## 证据索引（读哪里）

| 想确认什么 | 看这里 |
|---|---|
| 根因与三连 `EXC_GUARD` | [docs/diag/DIAG-exc-guard-2026-12-05.md](docs/diag/DIAG-exc-guard-2026-12-05.md)、`docs/diag/evidence/ips-exc-guard-214431.json`、`docs/diag/evidence/kernel-guard-log-2026-12-05.txt` |
| 补丁本体与评审 | [patches/coreclr-macos27-machstate-B.patch](patches/coreclr-macos27-machstate-B.patch)、`reports/runtime/coreclr-patch-B.diff`、[docs/diag/REVIEW-coreclr-patch-round2-2026-12-05.md](docs/diag/REVIEW-coreclr-patch-round2-2026-12-05.md) |
| coreclr 怎么重建、单文件为什么不行 | `reports/runtime/coreclr-build-2026-12-05.md`、`reports/runtime/byte-patch-validation.md` |
| 20 分钟决定性验证的原始日志 | `reports/runtime/evidence/sp-totk-stdout.log`、[STATUS.md](STATUS.md) §2.9 |
| 合并 `12f681a` 的重建过程 | `reports/runtime/evidence/publish-12f681a.log`、[STATUS.md](STATUS.md) §2.10 |
| 退出缺陷的 9 轮矩阵与 A/B/C 排除 | `reports/runtime/F4-exitprobe-2026-12-05.md`、`reports/runtime/verify-w1-2026-12-05.md` |
| 打包脚本的六条判据与独立复跑 | `reports/runtime/verify-w3-2026-12-05.md`、`reports/review/review-w3-round2-2026-12-05.md` |
| 各轮评审结论 | [reports/review/](reports/review/) |
| 完整证据清单 | [STATUS.md](STATUS.md) §10、§8（`.ips` 台账） |

## 上游材料（仅文档，未提交上游、未使用任何凭据）

- [docs/pr/RUNTIME-EXC_GUARD-2026-12-05.md](docs/pr/RUNTIME-EXC_GUARD-2026-12-05.md) —— dotnet/runtime `v11.0.0` 前向异常路径的修复说明（技术附件）；
- [docs/pr/TOOLKIT-2026-12-05.md](docs/pr/TOOLKIT-2026-12-05.md) —— 官方 macOS 包内嵌的 `CommunityToolkit.Mvvm` 被 `PublishTrimmed` 裁成不可加载的 `ObservableObject`（已复现并验证修复）；
- [docs/pr/SHADER-CACHE-2026-12-05.draft.md](docs/pr/SHADER-CACHE-2026-12-05.draft.md) —— 旧 shader cache 导致 `Gpu.LoadShaders` 挂死（草稿）。

## 时间线

| 日期 | 事件 | 记录 |
|---|---|---|
| 12-04 | 计划书 + 阶段 0 可玩性基线（原生/Rosetta、hv on/off） | [docs/plan/PLAN-ryujinx-macos27-arm64-2026-12-04.md](docs/plan/PLAN-ryujinx-macos27-arm64-2026-12-04.md)、`reports/runtime/PHASE0-report.md` |
| 12-05 | `EXC_GUARD` 根因取证、退出探针、打包版本化闭合（W3） | `docs/diag/`、`reports/runtime/F4-exitprobe-2026-12-05.md`、`reports/runtime/verify-w3-2026-12-05.md` |
| 12-06 | coreclr B 补丁重建 + 官方裁剪载荷实装 → TotK `00:09:19` 客机崩 → 14:17 回滚 | `reports/runtime/coreclr-build-2026-12-05.md`、[STATUS.md](STATUS.md) §2.8 |
| 12-08 09:42→10:02 | **决定性验证**：固定源码载荷只换 coreclr，TotK 跑满 20 分 05 秒 | `reports/runtime/evidence/sp-totk-stdout.log`、[STATUS.md](STATUS.md) §2.9 |
| 12-08 14:2x | 最大化窗口控件失效定位与规避 | [reports/runtime/WINDOW-CONTROLS-2026-12-08.md](reports/runtime/WINDOW-CONTROLS-2026-12-08.md) |
| 12-08 16:5x | 合并上游 `12f681a`，重建并实装 `1.4.5+12f681a` | `reports/runtime/evidence/publish-12f681a.log`、[STATUS.md](STATUS.md) §2.10 |

## 约定

- 产物写在仓库内（`artifacts/`、`reports/`）或家目录备份，**不要放 `/tmp`**（该目录已被系统清理丢失过交付物）。
- 不改 `/Applications/Ryujinx.app`，除非明确要求安装；改动前先备份 + `codesign --verify --deep --strict`。
- 详细工程约定见 [AGENTS.md](AGENTS.md)：路径纪律、工具链、验收口径、测试隔离。

## 许可证与免责声明

- 本仓库原创内容（文档、脚本、取证数据）采用 **MIT 许可证**，见 [LICENSE](LICENSE)。
- `patches/` 中的补丁是对 MIT 许可上游源码（dotnet/runtime `v11.0.0`、Ryujinx/Canary `12f681a`）的衍生修改，同样适用其上游许可证；随包分发的 `THIRDPARTY.md` 列出全部第三方组件。
- **本仓库不包含任何游戏、ROM、密钥或模拟器二进制**；仅用于合法拥有的游戏与自 dump 密钥。完整条款见 **[DISCLAIMER.md](DISCLAIMER.md)**。
