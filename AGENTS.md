# AGENTS.md — 本项目约定

## 路径纪律
- 产物写在仓库内（artifacts/、reports/）或家目录备份；不要把交付物放 /tmp（2026-12-07 已因此丢过 /tmp/w2 与 /tmp/runtime-11.0.0）。
- 不改 /Applications/Ryujinx.app，除非用户明确要求安装；改动前先 codesign --verify 并存家目录备份。

## 工具链
- 用户态 GNU（sed -i 不带空串参数、date -d、stat -c、rg、fd、jq）；脚本用 bash，交互命令才用 fish。
- Xcode 27.2 / SDK 27.2 / clang 21 已装；debugserver 在 Xcode.app/Contents/SharedFrameworks/LLDB.framework/Resources/，xcrun --find 找不到属正常。

## 验收口径（重要）
- 「退出码 0」不能当作优雅退出：AppleEvent/Cmd+Q 会 SIGABRT 134（Avalonia 静态析构 → EBrCollector 断言）。
- 稳定性只数运行期新 .ips（按 pid 归属）；主动退出产生的 1 个已知 .ips 单列。
- 换 coreclr 的包必须验 sha256 与运行时 lsof；只看构建参数不算证据。

## 测试隔离
- 用 CFFIXED_USER_HOME 隔离；不要带旧的 30 MB shader cache（会让 Gpu.LoadShaders 挂死）。
- 同一时刻只跑一个占 GPU 的实例；测帧率时机器独占。
