# Xcode 可用性核对 — 2026-12-05（W2 前置 gate，只读）

- 任务：t4 / attempt 1 · 执行者 runtime-engineer（W2）
- 目的：判定 W2（coreclr B 补丁重建 arm64 `libcoreclr.dylib`）的**唯一 P0 前置**是否满足
- 结论先行：**Xcode 缺失 → gate 未过 → T-W2 的实现（构建）不得启动**
- 本任务期间**未安装任何软件、未执行任何 `sudo`、未修改 `xcode-select` 指向**；全部命令只读
- 机器：macOS 27.3 (26C5035r) / arm64 M1 Pro / SIP 已关 / 系统时间 2026-12-05 22:0x CST

---

## ① 现状表（7 条命令的实际输出，原样）

| # | 命令 | exit | 实际输出（原样） | 判定 |
|---|---|---|---|---|
| 1 | `xcode-select -p` | 0 | `/Library/Developer/CommandLineTools` | 指向 **CLT**，不是 Xcode.app |
| 2 | `command -v xcodebuild` | 0 | `/usr/bin/xcodebuild` | 只有 Apple 的 **shim**（有文件、不能用） |
| 3 | `xcodebuild -version` | **1** | `xcode-select: error: tool 'xcodebuild' requires Xcode, but active developer directory '/Library/Developer/CommandLineTools' is a command line tools instance` | **失败**：无完整 Xcode |
| 4 | `xcrun --find clang` | 0 | `/Library/Developer/CommandLineTools/usr/bin/clang` | 命中（CLT 自带 clang） |
| 4b | `clang --version` | 0 | `Apple clang version 17.0.0 (clang-1700.6.3.2)` / `Target: arm64-apple-darwin27.3.0` / `InstalledDir: /Library/Developer/CommandLineTools/usr/bin` | clang **可用**（17.0.0） |
| 5 | `xcrun --find debugserver` | **72** | `xcrun: error: unable to find utility "debugserver", not a developer tool or in PATH` | **失败**：debugserver 不存在 |
| 6 | `df -h /` | 0 | `/dev/disk3s1s1  461G  281G  180G  61%  /` | 可用 **180 G**（`df -k` : 188,416,196 KiB ≈ 179.7 GiB） |
| 7 | `sw_vers` | 0 | `ProductName: macOS` / `ProductVersion: 27.3` / `BuildVersion: 26C5035r` | — |

### 补充只读观测（同样实测）

| 检查 | 命令 | 输出 | 含义 |
|---|---|---|---|
| Xcode.app 是否存在 | `ls -d /Applications/Xcode*.app` | （无输出，目录不存在） | **不存在**，任何变体都没有 |
| CLT 目录 | `ls -d /Library/Developer/CommandLineTools` | `/Library/Developer/CommandLineTools` | 存在，占 1.9 G |
| CLT 的 macOS SDK | `xcrun --sdk macosx --show-sdk-version` | `26.2` | SDK 26.2 ≠ 系统 27.3（推断：需装带 27.x SDK 的 Xcode） |
| SDK 列表 | `xcodebuild -showsdks` | 同 #3 的报错 | 无可用 SDK 描述 |
| `xcodes` CLI | `command -v xcodes` | （not found） | 未安装（备份获取方式需先装） |
| Homebrew | `brew --version` | `Homebrew 7.0.18-9-g230c044` | 可用，可 `brew install xcodes` |

### 与 2026-12-05 基线的差异（以本次实测为准）

| 项 | 基线 | 本次实测 | 差异 |
|---|---|---|---|
| `xcode-select -p` | `/Library/Developer/CommandLineTools` | 同 | **一致** |
| clang 版本 | 17.0.0 | `Apple clang 17.0.0 (clang-1700.6.3.2)` | **一致** |
| `/Applications/Xcode.app` | 不存在 | 不存在 | **一致** |
| `debugserver` | 找不到 | 找不到（exit 72） | **一致** |
| 磁盘可用 | 181 G | **180 G**（179.7 GiB） | **-1 G**，正常波动（同一 APFS 卷，61% 占用），不影响 W2（需 ~25 G 峰值） |
| macOS 版本 | — | 27.3 / 26C5035r | 新增记录 |

结论：**基线全部复现，无一项“好消息”**。Xcode 缺口真实存在，不是判定口径问题。

---

## ② 判定

> **Xcode：缺失（MISSING）。W2 gate 未通过。**

判据（两者必须同时成立，本机均不成立）：

1. `xcodebuild -version` 退出码 0 并打印 `Xcode <版本>` → 本机 **exit 1**，报 `requires Xcode`。
2. `xcrun --find debugserver` 返回一个路径 → 本机 **exit 72**，`unable to find utility "debugserver"`。

可用项（不要误读成“够了”）：

- `clang 17.0.0` 存在，但 **dotnet/runtime 的 `build.sh` 不接受 CLT-only 环境**：它要求完整 Xcode（`docs/workflow/requirements/macos-requirements.md` @ tag v11.0.0），且本机 CLT 的 macOS SDK 是 **26.2**，与系统 27.3 不匹配（推断：这将触发 SDK/版本检查失败）。
- `debugserver` 缺失同时意味着 **lldb 附加调试不可用** → 即使侥幸构建出 dylib，S3/S5 阶段也无法用 lldb 观察 `MachExceptionInfo::RestoreState`。

---

## ③ 解除阻塞：需要你（人工）执行的精确命令

> 以下命令**全部需要你亲手执行**：需要 **Apple ID**（下载 Xcode）与 **sudo 密码**（3 条系统命令）。本 agent 在本机非交互环境下 `sudo` 必失败，故不代跑。

### 3.1 获取 Xcode（二选一）

**方式 A — App Store（最省事，需 Apple ID）**

```fish
# 1) 打开 App Store → 搜索 "Xcode" → 点「获取 / 安装」（体积 ~10–15 GB，需登录 Apple ID）
open -a "App Store"
# 2) 安装完成后确认落地
ls -d /Applications/Xcode.app
```

- 需要：Apple ID 已在本机 App Store 登录；网络可长时间下载。
- 装完首次启动会提示同意许可 + 安装附加组件（要管理员密码）。

**方式 B — `xcodes` CLI（可脚本化、可看进度、可指定版本）**

```fish
# 1) 安装 xcodes（只需一次，约 1 分钟）
brew install xcodesorg/made/xcodes

# 2) 登录 Apple ID（推荐先在 appleid.apple.com 生成「App 专用密码」，避免 2FA 卡住）
xcodes auth

# 3) 查看可装版本，然后装最新的稳定版到 /Applications
xcodes list
xcodes install --latest --directory /Applications

# 4)（可选）若第 3 步被提示需要移动/解压权限，再跑这条并输入 sudo 密码
sudo xcodes select
```

- 需要：**Apple ID（含 App 专用密码）**；第 4 步如动用 **sudo 密码**。
- 优点：失败可重试、可指定版本（本机系统 27.3，建议取与 macOS 27 同期的最新稳定 Xcode，而非旧版）。
- 备选：Apple 开发者下载页 `https://developer.apple.com/download/all/` 下 `.xip` 后 `xip --expand`（同样要 Apple ID；`xcodes` 只是把它自动化了）。

### 3.2 切到 Xcode（3 条 sudo 命令，装完必跑）

```fish
sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer
sudo xcodebuild -license accept
sudo xcodebuild -runFirstLaunch
```

| 命令 | 作用 | 不动它会怎样 |
|---|---|---|
| `xcode-select --switch …` | 把 active developer dir 从 CLT 切到 Xcode.app | `xcodebuild` 继续报 `requires Xcode` |
| `xcodebuild -license accept` | 以 root 接受 Xcode 许可 | 所有 `xcodebuild` 调用卡在许可提示，构建直接失败 |
| `xcodebuild -runFirstLaunch` | 装命令行工具包/运行时组件 | `xcrun` 找不到部分工具，仍可能缺 `debugserver` |

### 3.3 装完后的验收（无需 sudo，请把输出贴回团队）

```fish
xcode-select -p                              # 期望：/Applications/Xcode.app/Contents/Developer
xcodebuild -version                          # 期望：Xcode <ver> / Build version <build>
xcrun --find debugserver                     # 期望：/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/bin/debugserver
xcrun --sdk macosx --show-sdk-version         # 期望：27.x（与系统 27.3 匹配）
df -h /                                      # 期望：可用 ≥ 25 G（Xcode ~10-15 G + 构建峰值 ~15 G）
```

**gate 通过的判据（二值，不写信含糊）**：`xcodebuild -version` exit 0 **且** `xcrun --find debugserver` 返回路径 **且** `--show-sdk-version` ≥ 27。

---

## ④ 对 W2 的影响

1. **gate 未过 → T-W2 的“实现”（S2 构建 `./build.sh clr+libs`）不得启动。**
   任务书要求：`xcodebuild -version` 失败就立刻 failed 并写清缺失项，绝不在没有完整 Xcode 的情况下尝试构建。本条已按此执行——本次**没有**下载 dotnet/runtime 源码、**没有**跑 `build.sh`、**没有**动 `~/.nuget` 里的 `libcoreclr.dylib`。
2. 与计划书一致：`PLAN-unclosed-2026-12-05.md` §4.1 把 **Xcode 列为唯一 P0 阻塞**（`❌ 缺`），附录把 3 条 `sudo` 命令列在 S0（人工）。本次核对 = 对 §4.1 该行的独立复核，结论**未变化**。
3. 与可行性报告一致：`coreclr-patch-feasibility.md` §5.1 把「装 Xcode + 授权 0.5–1.0 h」计入 P3 的 1.8–3.2 h 之内；§5 的止损原则是“每一步都能独立否决后面更贵的一步”，Xcode 正是 P3 的入口闸门。
4. **不阻塞的部分（有价值，别一起停）**：按 feasibility §5.2，P0a / P0b / P1 / P2 共约 **1.75 h** 的取证与近似验证（`PAL_MachExceptionMode=7` 拿真实 fault、`probe_mach.c` 判 B/A、`nm 0x371f9c` 字节补丁、`mach_msg` interposer abort）**零构建、零 Xcode、clang 现成**。Xcode 在后台下载期间这段可以并行——本次 t4 的判定就是为这条并行路径清路。（推断：这一段通过后再投 P3，可避免“建完 3 h 才发现补丁方向错”。）
5. `debugserver` 缺失的附带影响：W2 的 S3（秒级 repro）不需要 lldb，但若要观察 `MachExceptionInfo` 内部状态或单步 `thread_set_state` 三连，必须等 Xcode 到位。
6. 磁盘无风险：180 G 可用，Xcode ~10–15 G + 构建峰值 12–15 G，余量充足；不需要清理。

---

## ⑤ 命令审计（本任务实际执行的全部命令，均只读）

```bash
xcode-select -p
command -v xcodebuild
xcodebuild -version
xcrun --find clang
clang --version
xcrun --find debugserver
df -h /
df -k /
sw_vers
ls -d /Applications/Xcode*.app
ls -d /Library/Developer/CommandLineTools
ls /Applications | grep -i xcode
du -sh /Library/Developer/CommandLineTools
xcrun --sdk macosx --show-sdk-version
xcodebuild -showsdks
command -v xcodes
command -v brew
brew --version
```

无 `sudo`、无 `brew install`、无 `xcode-select --switch`、无文件下载、无写入本仓库以外的路径。本报告是唯一产物（`reports/runtime/xcode-status-2026-12-05.md`）。

---

## ⑥ 一句话交接

**Xcode 缺失这件事已复核为真（`xcodebuild -version` exit 1、`debugserver` exit 72、`/Applications/Xcode.app` 不存在）；请用户按 §3 装 Xcode 并跑 3 条 sudo 命令，把 §3.3 的五条输出贴回；在此之前 W2 只做 §④ 第 4 条那 1.75 h 的零构建取证，不碰 `build.sh`。**
