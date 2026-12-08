# 修复单：launcher 私有运行时缺 hypervisor entitlement（2026-12-06）

- 等级：**high**（硬件后端完全不可用）· 归属：`scripts/build-native-app.sh`（打包层，不涉及 coreclr 补丁）
- 证据来源：`reports/runtime/coreclr-build-2026-12-05.md` §13（本任务实测）+ 队长 13:52:01 的 hv-on 实测
- 读者：packaging-engineer（按本页改脚本，勿改其它逻辑）

---

## 1. 缺陷与触发条件

**一句话**：launcher 布局把 .NET 运行时放在 `Contents/Resources/dotnet/`，启动器 `execv` 换成该目录下的微软原版 `dotnet`，而它**没有 `com.apple.security.hypervisor`**；macOS 的 entitlements 按**进程主映像**授予，execv 之后整个进程失去 hv 权限。

触发链（缺一不触发）：

1. 打包成 launcher 布局（`Contents/MacOS/Ryujinx` 是 C 启动器，运行时在 `Contents/Resources/dotnet/`）；
2. 启动器 `execv(".../Resources/dotnet/dotnet", ...)`（`scripts/lib/launcher.c` 已如此实现，**不用改**）；
3. 该 `dotnet` 未被重签 → 进程无 `com.apple.security.hypervisor`；
4. 用户在设置里启用了 **hardware（AppleHv）** 后端 → `hv_vm_map` 返回 **Denied** → `Ryujinx.Cpu.AppleHv.HvVm.CreateAddressSpace` 抛 `System.Exception: Unexpected result "Denied"`；
5. 该异常在分发时栈遍历失败（`.ips` 栈 `IL_Throw → DispatchManagedException → SfiNextWorker → TerminateProcess → PROCAbort`），进程 abort。

> 第 5 步仅作现象记录：权限修复后不再出现，不足以判为独立缺陷。

---

## 2. 最小改动清单

### 2.1 `scripts/build-native-app.sh`

**插入位置**：私有运行时组装完（`Contents/Resources/dotnet/` 内容齐备）之后、`codesign` 整包**之前**。

| # | 意图（行级） | 要点 |
|---|---|---|
| ① | 用**同一份 8 项 entitlements plist** 对 `$APP/Contents/Resources/dotnet/dotnet` 重签 | 复用脚本里已有的 ent.plist（与 bundle 同源）；`codesign --force --sign - --entitlements <plist> "$APP/Contents/Resources/dotnet/dotnet"`；不要只签 bundle |
| ② | 在 `--check` / 自检阶段加**硬断言** | `codesign -d --entitlements :- "$APP/Contents/Resources/dotnet/dotnet" \| grep -q com.apple.security.hypervisor`，不命中即 `die`（与现有 "hypervisor entitlement present" 同类，但对象换成主映像） |
| ③ | 断言对象说明（写进注释，防后人改错） | entitlements 只对**进程主映像**生效；`libcoreclr.dylib` / `libclrjit.dylib` / `libhostfxr.dylib` 自身 entitlements 为空是**正常**的，签它们属冗余动作，不构成授权依据 |

顺序要求：**①先于整包 `codesign --force --deep`**，否则整包签名会覆盖/失效；重签 `dotnet` 后 bundle 仍需重新签一次（`_CodeSignature` 要覆盖新字节）。

### 2.2 `scripts/build-source-app.sh`（仅当未来加 launcher 模式）

同样照搬 ①+②：组装私有运行时后重签 `dotnet`、自检断言主映像的 `hypervisor` entitlement。当前该脚本只产单文件包，**现在不需要改**。

**明确不改**：`scripts/lib/launcher.c`（execv 逻辑正确）、coreclr 补丁链路与 `libcoreclr.dylib` 字节；不引入新依赖、不新增实验。

---

## 3. 验证与回滚

### 3.1 重签后的验收（三条，缺一不可）

```bash
codesign --verify --deep --strict /Applications/Ryujinx.app        # 期望 rc=0
codesign -d --entitlements :- /Applications/Ryujinx.app/Contents/Resources/dotnet/dotnet \
  | grep -c 'com.apple.security.hypervisor'                        # 期望 1（且总 8 项）
sha256sum /Applications/Ryujinx.app/Contents/Resources/dotnet/shared/Microsoft.NETCore.App/11.0.0/libcoreclr.dylib
# 若替换过 coreclr：必须仍为本任务产物 a0c5436deede66ca...（重签不得改变代码字节）
./scripts/build-native-app.sh --check                              # 期望通过（含 ② 的新断言）
```

### 3.2 功能闭环（队长已实测，勿重复做）

重签后同一安装包、`use_hypervisor=true`、王国之泪 XCI：加载链 `Loading as XCI → rtld/main/subsdk0/sdk → LoadShaders: 3913 → Vulkan 就绪`，**全程无 `Denied`**；存活 3:21（RSS 858 MB→1.13 GB、CPU ~15%）；**0 个新 `.ips`**（13:46:58 / 13:47:35 两个在修签名之前）。

### 3.3 回滚（注意是 `mv`，不是 `ditto`）

```bash
rm -rf /Applications/Ryujinx.app
mv ~/.Trash/Ryujinx.app.bak-20261206-134512 /Applications/Ryujinx.app
```

该备份已核验：175 MB、`codesign --verify --deep --strict` rc=0、`CFBundleVersion=1.4.0` / `1.4.0-6639e2d`、`Contents/MacOS/Ryujinx` 150,094,384 B 且无 `Resources/dotnet`（单文件形态）。

---

## 4. 验收清单（给 packaging-engineer 自查）

- [ ] 私有运行时 `dotnet` 重签发生在整包签之前；
- [ ] `--check` 新增主映像级断言，删掉该行后 `--check` 会失败（自测一次即恢复）；
- [ ] 三条验收命令全绿（§3.1）；
- [ ] 未触碰 `launcher.c`、coreclr 补丁链路与 `/Applications` 现有安装。