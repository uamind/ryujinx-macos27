# Rosetta x64 过渡基线（macOS 27.3 / M1 Pro）

- 日期：2026-12-05
- 任务：t15 — 在 Xcode/原生补丁到位前，给出一个「现在能启动」的过渡选项与调参依据
- 约束：全程未改动 `/Applications`、未写用户数据；所有产物在 `/tmp/rosetta-baseline/`
- 结论摘要：**Rosetta 基线可构建、可启动（官方 .NET 10.0.15 x64 运行时在 Rosetta 下正常初始化），
  启动期未观察到 EXC_GUARD；但 5 分钟进游戏场景未完成自动化验证**（原因见 §3/§4），
  因此不能据此宣称「Rosetta 长时稳定」，STATUS 里的过渡建议仍应标注为「待实机复核」。

## 1. 构建（scripts/build-native-app.sh --rosetta）

新增 `--rosetta` 模式：直接使用官方 universal 包，把 `Contents/MacOS/Ryujinx` 用 `lipo -thin x86_64`
裁成单架构，保留官方内嵌的自包含 .NET 10 运行时，整包 adhoc 重签（8 项 entitlements），不注入 .NET 11。

```bash
scripts/build-native-app.sh --rosetta \
  --out /tmp/rosetta-baseline/Ryujinx.app \
  --smoke-timeout 20
```

原始输出（截取）：

```
[0] preflight
  ok macOS 27.3 on arm64
  ok Rosetta x86_64 available (--rosetta mode: official runtime, no .NET 11 injection)
  ok source tarball: /Users/<user>/Downloads/ryujinx-1.4.0-macos_universal.app.tar.gz
[1] unpack official bundle
  ok official bundle 1.4.0-a2b8127 (1.4.0)
[2] assemble Rosetta (x86_64) baseline
  ok apphost thinned: x86_64 arm64 -> x86_64
  ok embedded runtime kept as shipped (self-contained .NET 10; no .NET 11 injection)
[3] write provenance
  ok provenance: Contents/Resources/build-info.json (mode=rosetta-x86_64)
[4] adhoc sign (full entitlements)
  ok signed (adhoc)
[5] self-check
  ok apphost is x86_64 only
  ok codesign verifies (deep+strict)
  ok hypervisor entitlement present
  ok official bundle layout intact (runtime and payload stay inside the single-file apphost)
[6] Rosetta launch smoke test (20s)
  ok official .NET 10 runtime started under Rosetta: Application PrintSystemInfo: .NET Runtime: .NET 10.0.15
  ok process stayed alive for 20s
  ok no new .ips crash report
[7] publish
  ok bundle written: /tmp/rosetta-baseline/Ryujinx.app (115 MiB)
```

产物信息：

| 项 | 值 |
|---|---|
| 路径 | `/tmp/rosetta-baseline/Ryujinx.app` |
| 架构 | `lipo -archs` = x86_64 |
| 运行时 | 官方自包含 .NET 10.0.15（日志 `.NET Runtime: .NET 10.0.15`） |
| CPU 标识 | 日志 `CPU: VirtualApple @ 2.50GHz`（Rosetta 翻译层） |
| 体积 | 115 MiB |
| 签名 | adhoc + 8 项 entitlements，`codesign --verify --deep --strict` 通过 |
| 溯源 | `Contents/Resources/build-info.json` = `mode=rosetta-x86_64` |

> 官方包自身带 `updater.sh`，首次启动会访问 `update.ryujinx.app`（日志 `Up to date.`）；
> 这是官方行为，未影响启动，但正式对外发布时应移除（与 t3 的原生构建一致）。

## 2. 启动期证据（无游戏）

- 20s 冒烟：进程存活、无新 `.ips`、无 CoreCLR 失败；
- 45–60s 多次重试（调参/换启动方式）同样能稳定初始化，日志出现：
  `Gpu : Backend Threading (Auto): True`、`UpdateGamepadDb`、为 `0100152000022000`（MK8DX）创建 metadata；
- 未出现 `EXC_GUARD`，也未见托管异常落盘。

## 3. 进游戏 5 分钟场景：未完成自动化（关键限制）

尝试过的启动方式（均使用 `CFFIXED_USER_HOME=/tmp/rosetta-run*/home` 隔离配置）：

| # | 配置/方式 | 结果 |
|---|---|---|
| 1 | 默认配置（`use_hypervisor=true`），argv 传入 XCI | 6.3s 出现 `LoadApplication: LoadGuestApplication was interrupted !!! The operation was canceled.`；随后只创建 metadata，未 boot |
| 2 | `use_hypervisor=false`，argv 传入 XCI | 不再出现取消日志，但也没有 `LoadApplication/HLE/Gpu` 启动行，进程空转（~8% CPU） |
| 3 | 再加 `start_no_ui=true` | 同上 |
| 4 | `game_dirs=["/Volumes/Ventoy/Games"]` + argv | 同上（只创建 metadata） |

补充候选原因：隔离目录里没有固件（真实 `bis/system` 为 326 MiB）。本次**没有**复制固件
（体积大，且会与并发基准抢 I/O）；若后续需要，单独复制 `bis/system`（不要复制 `bis/user` 存档）到隔离目录再试。

同时段环境：队友的 t10（canary 逐字节补丁）与 t18（`/tmp/t18/rt18.app`，1800s 轮次）在并发跑 MK8DX，
显示链路/GPU/CPU 被占用（`/Volumes/Ventoy` 上的同一 XCI 正被它们读取）。
在这种环境下即使强行跑 5 分钟，帧数与稳定性也不可归因。

**结论**：5 分钟「进游戏到标题」的自动判定在当前构建/环境下没有跑通；本报告不提供伪造的帧数或
「长时无 EXC_GUARD」结论。人工复跑命令（等机器空闲时）：

```bash
# 1) 准备隔离目录与 keys（只读复制，用完删除）
ROOT=/tmp/rosetta-manual; mkdir -p "$ROOT/home/Ryujinx/system"
cp -p "$HOME/Library/Application Support/Ryujinx/system/"{prod,title}.keys "$ROOT/home/Ryujinx/system/"
chmod 600 "$ROOT/home/Ryujinx/system/"*.keys
# 2) 写入 use_hypervisor=false（见 §5）
python3 -c 'import json,sys; p=sys.argv[1]; c=json.load(open(p)); c["use_hypervisor"]=False; json.dump(c,open(p,"w"))' "$ROOT/home/Ryujinx/Config.json" 2>/dev/null || true
# 3) 启动并计时 5 分钟
HOME="$ROOT/home" CFFIXED_USER_HOME="$ROOT/home" \
  /tmp/rosetta-baseline/Ryujinx.app/Contents/MacOS/Ryujinx \
  "/Volumes/Ventoy/Games/[XCI][Mario Kart 8 Deluxe][3.0.1][1G+1U+1D][11.24 GB].xci" &
sleep 300
# 4) 判据：无新 .ips；日志出现 HLE/Gpu 行；结束时删除 keys
rm -f "$ROOT/home/Ryujinx/system/"*.keys
```

## 4. EXC_GUARD 判据：探针与环境观察

### 4.1 arm64 对照（t1 已取证）

普通 arm64 进程对自身线程调用 `thread_set_state`：`SIGKILL`（exit 137），内核日志
`EXC_GUARD / GUARD_TYPE_MACH_PORT / THREAD_SET_STATE`。见 `docs/diag/DIAG-exc-guard-2026-12-05.md`。

### 4.2 x86_64 探针在 Rosetta 下

```bash
clang -arch x86_64 -O0 -o /tmp/probe_x86 /tmp/probe_x86.c   # thread_get_state + thread_set_state 自身线程
arch -x86_64 /tmp/probe_x86
```

输出与崩溃报告：

```
thread_get_state=0
exit=139                        # SIGSEGV
.ips: EXC_BAD_ACCESS / KERN_INVALID_ADDRESS at 0x000000d000001513
（内核日志中未出现 EXC_GUARD）
```

**判定**：Rosetta 下的 `thread_set_state` 没有复现 arm64 的 EXC_GUARD 签名，而是死在 Rosetta
翻译层（EXC_BAD_ACCESS）。这**不能**证明 Rosetta 版长时安全——只能说「直接调用路径与 arm64 不同」；
且该探针可能受结构体/计数在 Rosetta 下的兼容性影响，属于观察而非定论。

### 4.3 对过渡建议的影响

- 未观察到反证（启动/重试期间无 EXC_GUARD、无新 .ips）；
- 但缺少 5 分钟进游戏的长时验证，**不应把「Rosetta 稳」写成结论**；
- 若后续人工跑出 EXC_GUARD，按任务约定立刻上报并推翻过渡建议。

## 5. 参数建议（先保证不崩，再谈帧数）

> 说明：以下排序基于参数语义 + 本次启动期观察；**帧数影响未实机量化**（§3 未跑通），
> 标了「待测」的项需要在机器空闲时按 §3 的命令做 A/B。

### 5.0 不能动（会破坏存档/固件或直接不可用）

| 参数/路径 | 原因 |
|---|---|
| `bis/user`、`sdcard`、`system/prod.keys`、`title.keys`、`profiles` | 存档、固件、密钥；移动/删除/合并会丢档或无法启动 |
| `graphics_backend` | 只能用 Vulkan；OpenGL 后端在 macOS 已弃用且不稳 |
| `memory_manager_mode` | 当前 `HostMappedUnsafe` 是已验证可用值；换 Software/其他模式可能崩或显著变慢（未做 A/B，不建议在过渡期动） |
| `audio_backend` | SDL3 为当前可用值；改动不影响崩溃，但会引入新的不确定性 |

### 5.1 建议顺序（从「保证不崩」到「压帧数」）

1. **`use_hypervisor=false`**：x64 构建没有 AppleHv 后端；默认 `true` 时本次观测到
   `LoadApplication ... canceled`，改 `false` 后取消日志消失（相关性，非严格因果）。
   过渡期建议固定 `false`。**待测**：在机器空闲时做 true/false 各一次 5 分钟 A/B，确认加载成功率。
2. **`res_scale=1`**：Rosetta 下把 720p/1080p 放大是 CPU+GPU 双开销；先 Native。
   稳定后再试 2x，并记录首次进入新场景的 shader 编译卡顿。**待测**：1x vs 2x 的 5 分钟平均帧率/CPU。
3. **`enable_vsync=false`**：与用户当前配置一致；vsync 只能改善撕裂/功耗，不解决崩溃，
   在 Rosetta 帧率不稳时反而增加输入延迟。**待测**：on/off 的主观卡顿与功耗。
4. **`enable_shader_cache=true`**：保留。减少重复编译造成的卡顿，代价是磁盘；不影响崩溃面。
5. **`enable_texture_recompression=false`**：保持关闭。Rosetta 下额外 CPU 解压开销，
   收益（显存/带宽）在 16GB 统一内存上不明显；开启属于「先谈帧数」的阶段。
6. 其余（`enable_ptc`、`enable_macro_hle`、`enable_fs_integrity_checks`）保持默认；
   它们更多影响兼容性/正确性，不属于帧数调参。

### 5.2 如何量化（等机器空闲）

- 每次改动只动一个参数；每次 5 分钟；记录：
  - 是否有新 `.ips`（尤其 `EXC_GUARD`）；
  - `ps -o %cpu,rss` 的 5s 采样均值；
  - 日志中 `HLE` / `Gpu` 行数与 `mvk-warn` / `mvk-error` 计数；
  - 主观帧率（Ryujinx 无内置 FPS 日志，只能目测或用系统级 GPU 工具）。
- **MoltenVK 统计的可用性**：默认日志只有 `mvk-warn` / `mvk-error`，没有 FPS/帧时间统计；
  因此「用日志估算 GPU 压力」只能做**告警计数**与 CPU 占用，不能替代帧率测量。若要精确数据，
  需要 Metal System Trace 或 MoltenVK 的环境变量/层配置（本报告未启用）。

## 6. 回滚

- 删除基线：`rm -rf /tmp/rosetta-baseline`（不会影响任何系统状态）。
- 隔离运行目录：`/tmp/rosetta-run*` 可整体删除；其中的 keys 副本已由脚本删除（`rm -f .../system/*.keys`）。
- `/Applications/Ryujinx.app` 未改动（mtime 仍为 2026-12-04 18:25）；用户数据未写入。
- 若曾把 rosetta 包手动安装到别处：删除该 `.app`，从安装前备份恢复即可。

## 7. 原始证据摘要

| 证据 | 值/片段 |
|---|---|
| 构建 | `apphost thinned: x86_64 arm64 -> x86_64`；`bundle written ... (115 MiB)` |
| 启动 | `.NET Runtime: .NET 10.0.15`；`CPU: VirtualApple @ 2.50GHz`；20s 存活 |
| 崩溃报告 | 启动期无新 `.ips`；x86_64 探针产生 `EXC_BAD_ACCESS`（非 EXC_GUARD） |
| 加载尝试 | `LoadGuestApplication was interrupted !!! The operation was canceled.`（仅默认 hypervisor=true 那次） |
| 并发干扰 | t10 canary 会话（11:52–11:53）、t18 `/tmp/t18/rt18.app`（12:25 起）占用同一 XCI/显示链路 |

## 8. 结论与后续

1. **Rosetta 基线可用**：x86_64 单架构 + 官方 .NET 10.0.15，启动稳定、无 EXC_GUARD、无新 .ips。
2. **长时可玩性未验证**：argv/`start_no_ui`/`game_dirs` 都没能让官方 1.4.0 在隔离环境自动进游戏；
   隔离目录缺固件（`bis/system`）也是候选原因（未复制验证）；队友 t18 正在跑 1800s 基准占满显示/GPU，
   5 分钟基线不可信。需等机器空闲、补齐固件后按 §3 命令人工跑一次。
3. **参数建议**：先 `use_hypervisor=false` + `res_scale=1` + shader cache 开 + texture recompression 关；
   存档/固件路径与 `memory_manager_mode` 不要动；帧数影响待 A/B。
4. **过渡建议的措辞**：可以写「Rosetta 版本可启动、启动期未见 EXC_GUARD」，
   **不要**写「已稳定可玩」；等 5 分钟人工验证后再升级结论。
