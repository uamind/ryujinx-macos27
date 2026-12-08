# W1 复审报告（round 2，t15）— t14 修复验证

- 任务：t15（kind=review，round 2，attempt 84e53a6e-6c27-417f-a54a-d681d927653e）
- 评审对象：t14 修复（F-01..F-04）与新增 N3 无探针长时对照
- 时间：2026-12-05 23:57–00:10（Asia/Shanghai）
- 结论：**needs_revision**（1 个 medium + 2 个 low；核心结论均已成立，但报告仍残留 4 处与日志相反/过期的表述，其中 F-05 涉及新 N3 对照的成立条件）
- 方法：只读（报告 / /tmp/w1/runs 的 summary、actions、sampler、console、.ips；源码注释）；未启动 app、未 kill/pkill、未改实现者文件。

## 0. 修复验证总表

| 原 finding | 修复内容 | 判定 | 证据 |
|---|---|---|---|
| F-01 C0 归因 | §4.1 行改为「作废：quit ok=0（未投递）、143 来自 reviewer 22:41:19 SIGTERM」；§7 同步 | **pass** | `C0/actions.log: quit pid=27508 ok=0`；`appctl.m:53-54` quit=`[NSRunningApplication terminate]`（不可能发 SIGTERM）；C0b `quit ok=1 → 134 + .ips 224155` |
| F-02 成本统计 | §2.3 改为 sampler 实测表（n/min/p50/p90/p99/max） | **部分**（见 F-02r） | 复核：C2 n=162 CPU 0.0/0.3/0.6/4.3、RSS 163,904/229,232/312,832/312,944；C3 n=127 CPU 0.6/96.8/206.5/276.5、RSS 285,264/1,066,816/1,072,064/1,868,544；C4 n=142 CPU 0.0/0.1/0.6/13.1、RSS 311,296/314,896/315,040/315,104；N3 n=142 CPU 0.0/0.1/0.6/41.3、RSS 306,608/308,496/308,608/308,640（p90 差异为分位数算法，可接受） |
| F-03 无探针长跑 | 新增 N3：同路径探针包、开关不设、720 s | **pass** | N3 summary：duration 722 s、alive、137、new_ips=0、probe_lines=0；`N3/exitprobe.log` 不存在；actions：probe_env=0、activate ok=1×3、session 锁屏；机制论证在 §4.7 |
| F-04 注释 | ExitProbe.cs:24-27 改为「one static bool read per call site + 首次调用触发类型初始化（3 次小分配）」 | **pass** | 注释放置在门控说明处；重建产物 build_time=23:44:20、codesign rc=0、冒烟 15 s |

## 1. 仍然存在的问题

**F-05（medium，N3 对照的成立条件写错两处）**，报告 :219：
```
env：RYUJINX_EXIT_PROBE / RYUJINX_EXIT_PROBE_LOG 均未设置；二进制仍是 /tmp/w1/probe-app/Ryujinx.app（与 C1–C4 完全同一个包）
```
- 事实 1：`N3-no-probe-long/actions.log` 与 `summary.txt` 都是 `probe_env=0 probe_log_env=1`，即 `RYUJINX_EXIT_PROBE_LOG` **已设置**（指向运行目录），只是开关未设。这其实是更强的对照（设了日志路径仍未建文件），报告写反了。
- 事实 2：N3 用的不是「与 C1–C4 完全同一个包」——`probe-app` 在 23:44:20 被 t14/F-04 重建（报告 :121 自己写了这条时间线），C4 在 23:23:50 结束，早于重建；C1–C4 的矩阵产物是 22:38:58。正确表述是「同一源码、仅 ExitProbe 注释差异重建的包（22:38:58 / 23:44:20），无行为差异」。
- 影响：F-03 的结论（无探针也不退出）不受影响，但这条 medium 级修复的**条件描述**与日志相反，必须改。

**F-02r（low，旧成本数字仍留在正文）**：
```
报告:182  sampler（每 5 s）: 0.3–0.4% CPU（空闲库界面）/ 305–312 MB RSS …   ← §4.4 C2
报告:195  sampler：0.6% CPU → 100% …、285 MB → 1005 MB RSS                 ← §4.5 C3
```
§2.3 已给正确表（C2 CPU 峰值 4.3%、RSS 163,904–312,944；C3 CPU 峰值 276.5%、RSS 峰值 1,868,544 KB），并且 :82 明说「原稿写的…是错的」；但 :182/:195 仍原样保留旧数字，读者会得到互相矛盾的结论。

**F-06（low，两处时间/条件对不上）**：
- 报告 :130 C1 行写「窗口后 25 s」，但 §4.2 的命令是 `--quit-after 20`，C1 的 summary note 是「20 s after the window appears」。
- 报告 :111 仍称「又重建了一次最终产物（build_time=23:25:11）」，而 :121 已把 23:44:20 列为最终产物；两处「最终」不一致。

## 2. 其余复核（与日志一致，无问题）

- N3 相关：`N3/console.log` 首行显示隔离 home 的 Config.json；harness `run-round2.sh:27 APP=/tmp/w1/probe-app/Ryujinx.app`，N3 于 23:44:49 启动（晚于 23:44:20 重建），路径与「同一源码」一致；`N3/exitprobe.log` 不存在；new_ips=0 (2→2)。
- F-01 文本逐字核对：:136 与 :292 的 C0 行与 actions.log/summary 一致（51 s、143、ok=0、reviewer SIGTERM）；有效对照 C0b（ok=1、134、.ips 224155）。
- F-04 重建：probe-app build-info `version=1.4.4 build_time=2026-12-05T23:44:20+08:00`，codesign verify rc=0；scripts/ 未变（22:47/22:49）；/Applications 未变（inode 59685265、mtime 1796480548、Info.plist sha 758abc67…）。
- C1/C1b/N2/C2/C3/C4 行数与事件计数、C1 的 22:39:49.626/.670/.716、N2 signal=SIGTERM number=15 + 143、§7 审计（仅 N2 一条 posix.signal、无 pid=27508）、harness 仅精确 kill -9 —— 均与 round-1 复核一致。

## 3. 五点判定（round 2）

| # | 要点 | 判定 | 说明 |
|---|---|---|---|
| 1 | 默认路径零侵入 | pass | 门控代码未变；N1/N3 两次 env 关运行均无日志文件；D1 默认路径隔离正确；F-04 只改注释 |
| 2 | 日志充分性 | pass | Avalonia 12.1.1 API 已在 round-1 核对；C1/C1b 命中链未变 |
| 3 | 证据链 | **needs_revision** | F-05（N3 条件写反）/F-02r（旧成本数字）/F-06（时间线） |
| 4 | 场景合理性 | pass | C1 有效阳性对照；锁屏状态逐采样可核验；C3 近似复刻已在 §10 标注 |
| 5 | Heisenbug | pass（条件描述待修） | N3 722 s 无探针不退出 + 机制论证；但 :219 的条件写错（F-05） |

## 4. Findings

| id | severity | problem | requiredFix | file:line |
|---|---|---|---|---|
| F-05 | medium | N3 段写「两个 env 均未设置、与 C1–C4 完全同一个包」，与 actions/summary（probe_log_env=1）及报告 :121 的 23:44:20 重建时间线矛盾；这是 F-03 修复的成立条件描述 | 改为「RYUJINX_EXIT_PROBE 未设；RYUJINX_EXIT_PROBE_LOG 已设但未建文件」+「同一源码、仅注释差异重建（22:38:58 → 23:44:20）」 | reports/runtime/F4-exitprobe-2026-12-05.md:219 |
| F-02r | low | §4.4/§4.5 仍保留旧成本数字（C2 0.3–0.4%/305–312 MB；C3 →100%/1005 MB），与 §2.3 新表及 :82 的更正说明矛盾 | 用新表的区间改写或删除这两行 | reports/runtime/F4-exitprobe-2026-12-05.md:182、:195 |
| F-06 | low | C1 行「窗口后 25 s」与 `--quit-after 20`/summary note 不符；:111 的「最终产物 23:25:11」与 :121 的 23:44:20 不一致 | 对齐两处时间/条件 | reports/runtime/F4-exitprobe-2026-12-05.md:130、:111 |

## 5. 复跑命令

```bash
cat /tmp/w1/runs/N3-no-probe-long/summary.txt          # probe_env=0 probe_log_env=1, 722 s, 137, new_ips=0
cat /tmp/w1/runs/N3-no-probe-long/actions.log         # activate ok=1 x3; deadline SIGKILL
ls /tmp/w1/runs/N3-no-probe-long/exitprobe.log        # No such file
jq -c "{version,build_time}" /tmp/w1/probe-app/Ryujinx.app/Contents/Resources/build-info.json   # 23:44:20
awk '{c=$3; gsub(/ps=\[/,"",c); print c}' /tmp/w1/runs/C2-locked-front/sampler.log | sort -n | tail -1   # 4.3
rg -n "305–312|0.3–0.4|1005 MB|均未设置|完全同一个包" reports/runtime/F4-exitprobe-2026-12-05.md
```
