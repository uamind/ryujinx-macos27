# ryujinx-macos27

macOS 27（26C5035r / Apple M1 Pro）上让 Ryujinx 跑起来的取证、补丁与打包工程。

> 2026-12-07 从 ~/Works/temp 迁入本目录。文内若出现 /Users/crymang/Works/temp/... 的历史路径，等价于本仓库根。

## 这是什么问题

macOS ≥ 26 硬化了 thread_set_state：非「内核异常投递挂起态」的线程写状态会被 EXC_GUARD / GUARD_TYPE_MACH_PORT 直接 SIGKILL。
coreclr 的 forward-exception 路径 MachExceptionInfo::RestoreState 正好这么干，于是任何一次 Mach 异常 forward 都会静默打死进程。
官方 macOS 载荷（PublishTrimmed 裁剪版）在进游戏约 5 秒抛异常触发 forward → 17–23 秒必崩。

## 目录

```
STATUS.md                           当前状态（唯一权威，先读这个）
docs/diag/                          根因取证：.ips 抽取、内核日志、静态分析、mach 探针、interposer
docs/pr/                            可发上游的 issue/PR 素材（dotnet/runtime、Ryujinx toolkit）
docs/plan/                          计划书 + 执行记录（E0–E7）
reports/runtime/                    构建报告、稳定性数据、coreclr 补丁 diff 与评审
reports/review/                     各轮评审报告
scripts/build-native-app.sh         官方 tarball + 私有 .NET 11 运行时 + launcher（含私有 dotnet 重签与 hypervisor 断言）
scripts/build-source-app.sh         源码重建单文件包（版本化 + build-info.json provenance）
scripts/build-source-patched-app.sh 源码载荷 + 补丁 coreclr → 可签名 launcher 包
scripts/lib/                        apphost 解析器、launcher、coreclr 补丁脚本
build/t4/Ryujinx/                   Ryujinx 源码树（4 处 TFM/SDK 改动 + W1 探针改动，未提交）
artifacts/                          组装产物（.app，不入库）
```

## 快速开始

```bash
# 1) 源码单文件包（不携带补丁 coreclr，仅用于日常/对照）
scripts/build-source-app.sh --check
scripts/build-source-app.sh --version 1.4.0 --git-hash 6639e2d --out /tmp/out

# 2) 「源码载荷 + 补丁 coreclr」的可签名 launcher 包
./scripts/build-source-patched-app.sh            # 产物 artifacts/source-patched/Ryujinx.app

# 3) 官方 tarball 路线（私有运行时 + launcher，含 muxer 重签）
scripts/build-native-app.sh --check
```

## 两条硬教训（别再踩）

1. **单文件发布不携带你换的 coreclr**：coreclr 静链接进 apphost 模板，换 NUGET_PACKAGES 里的 runtime pack 不生效。
   判据：与官方 pack 构建的对照包逐字节只差签名区；把 coreclr 换成 1 MB 全零文件照样能构建启动。
2. **entitlements 只对进程主映像生效**：launcher execv 到 Resources/dotnet/dotnet 后，主映像是那个二进制；
   它若没有 com.apple.security.hypervisor，hv_vm_map 直接 Denied，表现为进游戏即崩。
   打包时必须重签主映像并断言（build-native-app.sh 已内置；build-source-patched-app.sh 对 payload apphost 同样处理）。

## 备份与回滚

- 新备份一律放家目录（/Applications 下的 .bak 会被清理类工具扫进废纸篓）。
- 回滚前必须 codesign --verify --deep --strict 与 PlistBuddy 版本核对。
- 细节见 STATUS.md §9。
