# W2 复审报告（round 2，t21）— t20 文档修复验证 + 现场状态复核

- 任务：t21（kind=review，round 2，attempt b21bc462-2c09-4f25-a66a-ac0d22099aef）
- 评审对象：t20 对 t10 findings 的修复（reports/runtime/coreclr-build-2026-12-05.md，现 534 行 / 34,186 B）
- 时间：2026-12-06 14:20–14:35（Asia/Shanghai）
- **结论：pass**（F-01..F-05 均已落地并与现场一致；余项为 cosmetic，不再开修复轮）
- 方法：只读 + 现场状态复核；未改实现者文件、未启动 app、未 kill。

## 0. 原 findings 逐条复核

| 原 finding | 修复 | 判定 | 证据 |
|---|---|---|---|
| F-01 §10 树状态 | 改为「当前 pristine（未打补丁）；重建前必须先 git apply」 | **pass** | 实测 machexception.cpp `a1ab5c01…` / thread.hpp `c40a9d08…`（pristine）；`git apply --check` **rc=0**；报告 §10:404 已写明 t9 14:10 的还原 |
| F-02 备份路径 | 改为「134512 已被 14:17 的 mv 消费；新备份 + 补丁包 + 两条带守卫的回滚命令」 | **pass** | 实测：`/Applications/Ryujinx.app` = 单文件 1.4.0（无 Resources/dotnet、sha `033d43ba…`、verify rc=0）；`~/Ryujinx.app.bak-src-1.4.0-20261206-141745` 175 MB、同 sha、verify rc=0；`/tmp/w2/patched-resigned/Ryujinx.app` 177 MB、coreclr `a0c5436d…`、dotnet 8 项 entitlements、verify rc=0 |
| F-03 版本戳 | 新增 §3.2 差异表 + 严格重建命令 | **pass（含一处 cosmetic）** | CoreLib AssemblyVersion 自建/官方均 11.0.0.0；runtime pack 11.0.0；`-dev` 仅展示用。表内 FileVersion 行不精确（见 §2） |
| F-04 §13.2 dylib entitlements | 改为「dylib adhoc 无 entitlements + 8 项 plist 重签 dotnet」 | **pass** | 安装包 dylib `codesign -d --entitlements` 为空；`dotnet` 8 项含 hypervisor；与 §13.3 一致 |
| F-05 N1/N2/N3 | 新增 §4.3，引用 docs/pr §3.5，写明 N3 livelock 与「未加上限」 | **pass** | §4.3 文本逐条覆盖 N1/N2/N3；并给出「卡住不会被 .ips 记录」的验收集口径 |

## 1. 六点复核（当前状态）

| # | 要点 | 判定 | 证据 |
|---|---|---|---|
| 1 | 补丁保真度 | pass | patch 7 hunk/2 文件；`git apply --check` rc=0；对象文件符号在；patch mtime 12-05 12:07 |
| 2 | 同 tag | pass | GitHub API v11.0.0 → deae2e32…；commit 下两文件 sha256 与本机 pristine 逐字节相同（t10 已核，未变） |
| 3 | ABI | pass（含 cosmetic） | CoreLib 11.0.0.0、minos 14.0/sdk 27.2；版本串 `11.0.0-dev` 已在 §3.2 记录并说明 |
| 4 | 失败模式 | pass | 报告 §4.3 引用 docs/pr §3.5 的 N1/N2/N3，N3 写明「无限往返/卡住而非泄漏，未加上限」 |
| 5 | 回滚 | pass | 当前 /Applications = 未打补丁单文件 1.4.0；新备份与补丁版 launcher 均在，两条回滚命令带 `test -d` 守卫并已实测目标存在 |
| 6 | gate | pass/N/A | Xcode 27.2、SDK 27.2、debugserver 在位；gate 已过 |

## 2. 自洽扫描（命中分类）

| 模式 | 命中 | 分类 | 说明 |
|---|---|---|---|
| `~/.Trash/Ryujinx.app.bak-20261206-134512`（作为现存备份） | 0（仅出现在「已被 14:17 mv 消费」的叙述里） | — | 不再是错误路径 |
| `已打补丁源码` | 0 | — | §10 已改为 pristine |
| `134512` | 4（§9.5/§9.6 的消费说明） | — | 与现场一致（两处均无该 .bak） |
| `11.0.0-dev` | 2（§3.2 表 + 实测段） | — | 已记录 |
| `无挂死` | 1（§4.2） | **cosmetic** | 指 thrower 场景；§4.3 已限定边界，建议加一句交叉引用 |
| `FileVersion` 行 | 1（§3.2） | **cosmetic** | 表内写 `11.0.0-dev / 11.0.0`；实测 FileVersion 分别为 `42.42.42.42424` / `11.0.26.53018`（ProductVersion 才是 11.0.0-dev / 11.0.0-rtm…）。该行本就标「不影响兼容」，ABI 结论不变 |
| §0 TL;DR 未提 §13.7 的 TotK 9:19 崩溃 | 1 | **cosmetic** | §12 第 7 条与 §13.7 已完整披露；建议摘要补一行「launcher 包跑 TotK 有未归因 9:19 崩溃，待固定变量复测」 |
| 「背向下落」错字 / 「13:48 清理类工具」归因 | 2 | **cosmetic** | 不影响结论；后者宜按报告自己的「现象记录（不推断）」口径降级 |

## 3. 现场状态（2026-12-06 14:2x 实测）

```
/Applications/Ryujinx.app                    单文件 1.4.0，sha 033d43ba…，verify rc=0，无 Resources/dotnet
~/Ryujinx.app.bak-src-1.4.0-20261206-141745  175 MB，sha 033d43ba…，verify rc=0
/tmp/w2/patched-resigned/Ryujinx.app         177 MB，coreclr a0c5436d…，dotnet 8 项 entitlements，verify rc=0
/tmp/runtime-11.0.0                          pristine（a1ab5c01… / c40a9d08…），apply --check rc=0
```

说明：14:17 队长把 `.bak-20261206-134512` mv 成安装包本体（回滚到未打补丁单文件），因此该 .bak 不再存在；报告 §9.5/§9.6 已同步这一事实并给出新备份/补丁包/回滚命令。

## 4. 结论

按队长尺度：**无结论性错误**。F-01..F-05 全部修复且与现场一致；剩余 4 项均为 cosmetic（FileVersion 行、TL;DR 未提 9:19、无挂死交叉引用、措辞/归因），不影响 ABI/复现/回滚结论，建议随集成文档顺手改，不再单独开修复轮。

## 5. 复跑命令

```bash
shasum -a 256 /tmp/runtime-11.0.0/src/coreclr/pal/src/exception/machexception.cpp   # a1ab5c01…
git -C /tmp/runtime-11.0.0 apply --check /Users/crymang/Works/temp/reports/runtime/coreclr-patch-B.diff  # rc=0
shasum -a 256 /Applications/Ryujinx.app/Contents/MacOS/Ryujinx                        # 033d43ba…
codesign --verify --deep --strict /Applications/Ryujinx.app.bak-src-1.4.0-20261206-141745 2>/dev/null || true
codesign --verify --deep --strict /tmp/w2/patched-resigned/Ryujinx.app
codesign -d --entitlements :- /tmp/w2/patched-resigned/Ryujinx.app/Contents/Resources/dotnet/dotnet | grep -o "<key>" | wc -l  # 8
```
