# W3 复审报告（round 2）— build-source-app.sh 修复验证

- 任务：t13（kind=review，round 2，attempt 8a834a6b-e2f4-4ba2-b257-fcc6f32a648f）
- 评审对象：t12 修复（scripts/build-source-app.sh 771→863 行、scripts/README.md 更新）
- 时间：2026-12-05 22:50–22:57（Asia/Shanghai）
- **结论：pass**
- 字节绑定：当前 `scripts/build-source-app.sh` = **111ccd77aba53761ff888617b8a063e17c9e0850177f8bbbd02dda2d05e63621**（863 行）；t2 的 pass 属于旧字节 59eb1938，本 verdict 只对 111ccd77 生效。README = 5c00c3cf…
- 范围：只读评审 + 在 `/tmp/review-w3/` 做隔离实测（fixture 自超时，无 kill/pkill/osascript）；未改实现者文件、未碰 `/Applications`、未碰 `/tmp/w1`。

## 0. 判定总表

| # | 要点 | 判定 | 关键证据 |
|---|---|---|---|
| 1 | 顺序：签名 → sed → 再签名 | pass | sed :506-507 → provenance :546 → dylib :637 → 整包 :648 → verify :659；改 Info.plist 一字 → `invalid Info.plist` rc=1，dest5 的 CodeResources 收录 build-info ×2 |
| 2 | 失败路径 / provenance 在签名前 | pass | F-05 三种非法调用 0.00–0.07 s 内 rc=1、日志 0 条 `dotnet publish`；build-info 在 :546 写、:648 签；安装包 verify rc=0 |
| 3 | 幂等与回滚 | pass | 两次 `--install` 到 dest5：文件清单相同、仅 3 个文件哈希不同（CodeResources/apphost/build-info，与 single-file bundle 头随机 ID + build_time 一致）、verify rc=0；备份逐次追加不覆盖；§15.7 回滚/保留段已补 |
| 4 | 环境假设 | pass | 无 `/Users/` 硬编码；GNU sed 断言保留；`SCRIPT_COMPLETED` 兜底保留（:70/:403/:863）；bash -n rc=0 |
| 5 | 文档与 --help 一致 | pass | README §15.2 增 `-h/--help` 与 `--opt=value`；`--help` 同步该句；§15.6 两条探针原样复跑与文档一致 |
| 6 | 版本语义 | pass | 未改动版本链路（1.4.0 / 1.4.0-6639e2d / git_describe=Canary-1.4.4）；`--check` 仍打印 dest |
| 7 | 范围纪律 | pass | git status 与 round-1 相同（仅 W1 探针改动）；src mtime 22:30 未变；用户数据 mtime 未变；/Applications inode/mtime/size 未变 |

## 1. F-01 修复实测（核心）

实现（静态）：`bundle_executable()` 读 `<dest>/Contents/Info.plist` 的 CFBundleExecutable（:224-232）；`bundle_macos_dir()` 用 `pwd -P` 解析符号链接（:234-239）；`bundle_running_pid()` 用 `ps -Ao pid=,comm=`（macOS 上 comm 是全路径）+ `realpath` 归一化后与 `<dir>/<exe>` 比对（:241-273）；裸名 `bundle_named_pid()` 只 warn（:275-286、:819-822）；`--force` 只跳过守卫，备份与安装后校验照旧（:812-853）。

按队长口径用**不含 Ryujinx 子串**的 dest 与 fixture 执行（`/tmp/review-w3/dest2/App99.app`，CFBundleExecutable=**rt99**；进程名 rt99）：

```
run1 正向:  fixture rt99 在 dest2/App99.app 内运行 →
  rc=1  error Ryujinx is running (pid 36650); quit it before --install, or pass --force
  bak-count=0
  Info.plist sha256 42827fd0… 不变；rt99 sha256 b8a5a29a… 不变；dest inode=59710012 mtime=1796482403 不变

run2 反向:  同一 fixture 存活时 --force →
  rc=0  warn installing over a running bundle (pid 36650); --force given
  ==> previous bundle backed up: /tmp/review-w3/dest2/App99.app.bak-20261205-225415
  ok installed bundle verified: 1.4.0 / 1.4.0-6639e2d / 1.3, signed, provenance present
  dest2 codesign --verify rc=0；CFBundleVersion=1.4.0

run3 负向:  另起 ucomm=other99 的进程，安装到全新 dest3 → rc=0，无误拒，installed verified

run4 负向:  dest4/App99c.app 的 CFBundleExecutable=rt99，但 rt99 只在 dest4 之外运行 →
  rc=0  warn a process named 'rt99' runs outside /tmp/review-w3/dest4/App99c.app (pid 36650); the path-anchored guard ignores it
  ==> previous bundle backed up: …/App99c.app.bak-20261205-225429；installed verified
```

结论：路径锚定 + CFBundleExecutable 读取 + 同名不误伤 + 裸名降级 warn，全部符合要求；rt99 命中证明没有硬编码 Ryujinx。

## 2. F-02：§15.6 探针复跑（与文档一致）

```
A) bash -c 'set -Eeuo pipefail; cleanup(){ local rc=$?; echo "trap rc=$rc"; exit "$rc"; }; trap cleanup EXIT; X="$UNSET"'
   → trap rc=0 / status=0（无 EXIT trap 的同类脚本 status=1）
B) bash -c 'set -Eeuo pipefail; f(){ local x=$(false); echo "after local x=[$x]"; }; f; echo end'
   → after local x=[] / end / status=0
```

文档对「兜底只覆盖 A、B 管不了」的表述与实测一致。

## 3. F-03/F-04/F-05

- §15.7（README:427-448）已含命名/追加 `-1 -2`/回滚前 `codesign --verify`/失效备份 `.bak-20261205-221727` 标注/保留最近 2 个；保留命令在合成目录实测 **4→2**（只写 /tmp/t13-cleanup）。/Applications 仍有 3 个备份，未被该命令触碰。
- §15.2 已含 `-h, --help` 行与 `--opt=value` 说明；`--help` 尾部也打印同一句。
- F-05：`--coreclr` 无 `--multifile`、`--out` 入用户数据、`--install --dest` 入用户数据，三者 rc=1、耗时 0.00–0.07 s、日志 0 条 `dotnet publish`（第三条 error 在日志第 9 行）。

## 4. 回归

- `bash -n` rc=0；`--check` rc=0（新增 `ok dest: /Applications/Ryujinx.app`）。
- 幂等：dest5 两次安装，`FILE_LIST_IDENTICAL`，`differing-files=3`（Contents/_CodeSignature/CodeResources、Contents/MacOS/Ryujinx、Contents/Resources/build-info.json），dest5 verify rc=0、CFBundleVersion=1.4.0；与 round-1 的 32 字节 bundle 头差异解释一致。
- 备份：dest2 `.bak-20261205-225415`、dest5 `.bak-20261205-225510`，逐次新增不覆盖。
- 顺序：sed :506-507、provenance :546、签名 :637/:648、verify :659；156 行之后无对 $APP 的写入（安装分支只写 DEST）。

## 5. 低优先级观察（不阻断）

- N-1：`--help` 仍写 `Refuses while Ryujinx is running` / `--force install even if another Ryujinx instance is running`，与路径锚定语义（只拒绝该 bundle 内的进程）不完全一致；README §15.2 已精确。建议一行措辞更新。
- N-2：`realpath` 在 :263 使用但未列入 `require_cmd`（:296）；本机 GNU coreutils 存在，缺失时 fallback 保留原路径，符号链接 dest 会漏判。建议加入 require_cmd。
- N-3：README §15.7「实测：4 个备份 → 删掉最早 2 个」未说明是在临时目录实测（/Applications 仍有 3 个），易误读。
- N-4：守卫报错固定写 `Ryujinx is running`，fixture 的 exe 是 rt99 时消息仍称 Ryujinx（cosmetic）。

## 6. 协作与善后

- 全程零信号：没有 kill/pkill/osascript；fixture（rt99 / other99 / rt99-outside）只用 `sleep N` 自超时，22:56:25 检查三者均已自然退出。
- W1 探针一直存活：评审前 pid 28559（/tmp/w1/probe-app），评审后 22:56 仍为 28559。
- `/Applications/Ryujinx.app` 未动：inode 59685265 / mtime 1796480548 / size 96，verify rc=0；3 个备份未变。
- 用户数据目录 mtime 未变（1796448986 / 1796470273）；build/t4/Ryujinx 源码未动（W1 探针 mtime 22:30）。

## 7. 复跑命令

```bash
shasum -a 256 scripts/build-source-app.sh                 # 111ccd77…
bash -n scripts/build-source-app.sh                       # rc=0
scripts/build-source-app.sh --check                       # rc=0
# F-01（fixture 自超时；dest 不含 Ryujinx 子串）
# /tmp/review-w3/dest2/App99.app/Contents/Info.plist → CFBundleExecutable=rt99
# cp /bin/sleep …/Contents/MacOS/rt99; …/rt99 180 &
scripts/build-source-app.sh --version 1.4.0 --git-hash 6639e2d --install --dest /tmp/review-w3/dest2/App99.app --no-smoke
# → rc=1 + error Ryujinx is running (pid …)，无 .bak，dest 哈希不变
scripts/build-source-app.sh --version 1.4.0 --git-hash 6639e2d --install --dest /tmp/review-w3/dest2/App99.app --no-smoke --force
# → rc=0 + warn installing over a running bundle + backup + installed verified
```

证据目录：/tmp/review-w3/（r2-pos.log、r2-force.log、r2-neg1.log、r2-neg2.log、r2-neg3.log、r2-idem1/2.log、dest2、dest3、dest4、dest5、seal2）。
