# DSH Desktop 数据迁移到 D 盘 + 插件市场修复 —— 全流程操作清单（社区分享版）

> 适用对象：DeepSeek Harness（dsh-desktop）用户，想把 C 盘的数据/缓存搬到 D 盘，以及排查"插件市场安装失败"问题。
> 所有命令在 **PowerShell** 中执行，目标盘自动选择、目标文件夹自动创建，**开箱即用、零手动路径、不含任何个人信息**。
> 想要纯代码版？直接看同目录下的《DSH迁移-纯享版.md》。
> 已在 Windows 10/11 + PowerShell 5.1+ 实测。

---

## 一、背景与目标

DSH 桌面端的数据全部位于：

```
$env:APPDATA\dsh-desktop        （即 C:\Users\你的用户名\AppData\Roaming\dsh-desktop）
```

其中：
- `harness\` = **真正的"记忆"**（会话 `sessions\*.jsonl.zstd`、`storages`、`profiles`、`settings.yaml`、`.credentials.yaml`）
- 其余 `Cache / GPUCache / Local Storage / Session Storage / blob_storage` 等 = Electron/Chromium 壳缓存（有上限、可随时清）

目标：**让这些数据物理上只占数据盘，C 盘路径保持不变（应用无感知），未来增长全部落在数据盘**。

**为什么用 Symbolic Link（0.9.0+）或 junction（旧版）而不是"迁移 + 改配置"：**
- DSH 的数据目录是写死的，`settings.yaml` 里没有改路径的选项，没有"配置文件搬家"这条路。
- Symbolic Link 透明、可回滚，DSH 0.9.0+ 要求此类型；旧版可用 junction（无需管理员权限，但 0.9.0+ 不再接受）。
- 创建 Symbolic Link 需要管理员权限或开启 Windows 开发者模式（`设置 → 隐私和安全性 → 开发者选项 → 开发人员模式`）。

---

## 二、关键概念（30 秒科普）

| 项目 | junction（目录联接） | Symbolic Link（符号链接） |
|---|---|---|
| PowerShell 命令 | `New-Item -ItemType Junction` | `New-Item -ItemType SymbolicLink` |
| 需要管理员？ | **否** | 是（或开启开发者模式） |
| 跨卷（C→D）？ | 是 | 是 |
| 应用感知？ | 完全无感知 | 完全无感知 |
| DSH 0.9.0+ | **不接受**（报 EPERM 或 not a symlink） | **接受** |
| Node.js `fs.lstat().isSymbolicLink()` | false | true |

> ⚠️ `mklink` 是 **cmd.exe 的内置命令，PowerShell 里不识别**！在 PowerShell 中用 `New-Item -ItemType SymbolicLink`（0.9.0+）或 `New-Item -ItemType Junction`（旧版）。
> ⚠️ **DSH 0.9.0+ 严格要求 Symbolic Link**：harness 的 `healProfilesModuleFallback` 用 Node.js `fs.symlinkSync()` 创建链接，检测时 `fs.lstat().isSymbolicLink()` 对 Junction 返回 false，对 Symbolic Link 返回 true。即使 Junction 功能上等效，DSH 仍会认为"链接不存在"并尝试重新创建，遇到已存在的 Junction 就报错。

**为什么不能在运行中迁移：** `session.jsonl.zstd` 是实时写入的压缩会话文件，运行中复制 = 拿到半截 zstd 帧 = 打不开（"文件损坏"的经典原因）。

---

## 三、完整操作清单（按顺序执行）

> **使用前提（必读）**
> 1. 所有代码块请在**同一个 PowerShell 窗口里按顺序执行**（第 0 步定义的变量后面会用到），中途不要新开窗口。
> 2. 目标盘**自动选择**（优先 D 盘，否则选剩余空间最大的非系统盘），目标文件夹**自动创建**；想自己指定盘，在第 0 步 `$dst = ""` 里填路径即可。
> 3. 目标盘需为**本机 NTFS 分区**（不能是 FAT32、移动硬盘或网络盘）。

### 第 0 步：初始化（自动选盘 + 自动建文件夹）
```powershell
# 留空=自动选盘；想指定就填，例如 $dst = "E:\dsh-data\dsh-desktop"
$dst = ""
if (-not $dst) {
  $drives = Get-PSDrive -PSProvider FileSystem | Where-Object { $_.Name -ne 'C' -and $_.Free -gt 20GB }
  $pick = if ($drives.Name -contains 'D') { Get-PSDrive -Name D } else { $drives | Sort-Object Free -Descending | Select-Object -First 1 }
  if (-not $pick) { Write-Host "没有找到合适的数据盘（非系统盘、剩余>20GB），请手动填 `$dst 后重跑"; exit 1 }
  $dst = "$($pick.Name):\dsh-data\dsh-desktop"
}
New-Item -ItemType Directory $dst -Force | Out-Null   # 自动创建目标文件夹
$src = "$env:APPDATA\dsh-desktop"
"源:   $src"
"目标: $dst"
```

### 第 1 步：准备
```powershell
# ① 优雅退出 DSH：托盘图标右键 → 退出（绝不要 taskkill /F 强杀！）
# ② 确认进程已消失（无输出才继续）：
Get-Process | Where-Object { $_.Name -match 'dsh|deepseek|harness' }
# ③ 若自动选中的盘不是 NTFS，请手动填 $dst 重跑（资源管理器里右键盘符看属性）。
```
> 进程名因安装包而异（可能是 `DSH Desktop` / `DeepSeek Harness` / `dsh-desktop`），所以用宽松匹配；若上面没输出但应用看起来还开着，请再确认托盘图标已退出。

### 第 2 步：备份（可选但强烈建议）
```powershell
$backup = "$($dst.Substring(0,1)):\dsh-migration-backup\dsh-desktop"
robocopy $src $backup /E /COPY:DAT /R:3 /W:5 /XJ /NFL /NDL
```

### 第 3 步：复制到目标盘
```powershell
robocopy $src $dst /E /COPY:DAT /R:3 /W:5 /XJ /NFL /NDL
# 注：目标文件夹已由第 0 步自动创建；若里面已有旧数据（重复迁移），先确认无需保留再清空：
# Remove-Item $dst -Recurse -Force
```

### 第 4 步：校验（必须 0 差异才继续）
```powershell
robocopy $src $dst /E /XJ /L /NFL /NDL /NJH /NJS
"退出码: $LASTEXITCODE   （0=两侧一致；1=有差异，先排查再继续）"

# 再抽查关键记忆文件（会话）的哈希：
Get-ChildItem "$src\harness\sessions" -Recurse -File -Filter *.zstd -ErrorAction SilentlyContinue | ForEach-Object {
  $rel = $_.FullName.Substring($src.Length)
  $h1 = (Get-FileHash $_.FullName -Algorithm SHA256).Hash
  $h2 = (Get-FileHash "$dst$rel" -Algorithm SHA256).Hash
  if ($h1 -ne $h2) { "MISMATCH: $rel" }
}
"会话哈希抽查完成（无 MISMATCH 即通过）"
```

### 第 5 步：原目录改名让位（顺序不能反！）
```powershell
Rename-Item $src "dsh-desktop.old"
Test-Path "$env:APPDATA\dsh-desktop.old"   # 应为 True
```

### 第 6 步：建立 Symbolic Link（关键一步）

> DSH 0.9.0+ 要求 Symbolic Link。创建前需开启 Windows 开发者模式（`设置 → 隐私和安全性 → 开发者选项 → 开发人员模式`），或在管理员 PowerShell 中执行：
> `Set-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock" -Name AllowDevelopmentWithoutDevLicense -Value 1 -Type DWord`

```powershell
New-Item -ItemType SymbolicLink -Path $src -Target $dst
# 验证：
Get-Item $src | Select LinkType, Target
# 必须显示 LinkType=SymbolicLink，Target=你选的数据盘路径
```

> 旧版 DSH 用户可用 `New-Item -ItemType Junction` 替代（不需要管理员权限），但 0.9.0+ 不再接受。

### 第 7 步：重启 DSH 验证
1. 启动 DSH，确认历史会话、记忆都在。
2. 确认写入已走数据盘（打开会话后看文件时间戳在更新）：
```powershell
Get-ChildItem "$dst\harness\sessions" -Recurse -Filter *.zstd |
  Sort-Object LastWriteTime -Descending | Select-Object -First 3 LastWriteTime, FullName
```

### 第 8 步：48 小时后清理备份
确认一切正常后，再删除旧目录与备份（**链接本身要保留**）：
```powershell
Remove-Item "$env:APPDATA\dsh-desktop.old" -Recurse -Force
Remove-Item $backup -Recurse -Force
```

---

## 四、血泪踩坑记录（社区重点！）

### 坑 1：运行中复制 / 强杀进程 → 文件损坏
- 现象：每次迁移都导致 `.zstd` 文件损坏打不开。
- 根因：应用未退出时复制，或 `taskkill /F` 在写入瞬间杀掉进程。
- 教训：**先优雅退出并确认进程消失，再动数据目录**。

### 坑 2：`mklink` 在 PowerShell 里不识别 → 链接没建成，破坏步骤照跑
- 现象：报"无法将 mklink 识别为 cmdlet"；如果命令用 `;` 串起来，后续改名/删除照常执行 → 数据目录被搬空却无链接。
- 教训：**PowerShell 用 `New-Item -ItemType SymbolicLink`**（0.9.0+）或 `New-Item -ItemType Junction`（旧版）；**禁止一行式长命令**（`;` 链不会在失败时中止）。

### 坑 2.5：DSH 0.9.0+ 不再接受 Junction（升级后集中爆发）
- 现象：升级 0.9.0 后启动报 `EPERM: operation not permitted, symlink 'D:\...\node_modules\@deepseek-ai\dsh' -> 'C:\...\profiles\node_modules\@deepseek-ai\dsh'` 或 `exists and is not a symlink or dsh-managed module proxy`。
- 根因：DSH 0.9.0 的 `healProfilesModuleFallback` 用 Node.js `fs.symlinkSync()` 创建链接，检测时 `fs.lstat().isSymbolicLink()` 对 Junction 返回 false。即使 Junction 功能上等效，DSH 仍会认为"链接不存在"并尝试重新创建，遇到已存在的 Junction 就报错。
- 修复：开启 Windows 开发者模式 → 删除 `profiles\node_modules` 下所有旧 junction → 用 `New-Item -ItemType SymbolicLink` 按新安装路径重建全部链接。

### 坑 3：无备份、无校验就动原目录
- 教训：复制后必须先做差异比对 100% 通过，才允许改名原目录。

### 坑 4：Explorer 对链接目录做剪切/删除 → 穿透删掉数据盘内容
- 教训：删除链接用 `cmd /c rmdir`（只删链接，不动数据）；备份工具/`robocopy /MIR` 必须带 `/XJ`。

### 坑 5：插件市场安装失败（与迁移无关，但迁移后集中爆发）
- 现象：点安装 → 报 `dsh: pnpm failed in profile directory ...`。
- 根因 A：**pnpm store 里包下载残缺**。首次安装时下载中断，store 里留下坏条目，此后每次安装都在校验时失败。手动重跑时 pnpm 显示 `reused 0, downloaded 1`（重新下载）后成功。
- 根因 B：**手动 `pnpm add` 不会注册 bundle**。DSH 的插件加载清单是 `profiles\web\package.json` 里的 `dsh.profile.bundles`，只有通过 `dsh plugin add` 命令安装，成功后才会自动把声明了 `dsh.bundle` 的包追加进去。直接 `pnpm add` 装完重启也不加载，界面一直提示"重启一次 Harness"。
- 根因 C：**普通终端没有 `DSH_HOME` 环境变量** → `dsh` CLI 默认用 `~/.dsh` 作为 home，把包装进了"幽灵 profile"（`$env:USERPROFILE\.dsh\profiles\web`），真实 profile 毫发无损但也没生效。
- 修复（关键：先设 DSH_HOME，再用 CLI 安装；安装目录自动探测）：
  ```powershell
  # ① 自动定位 DSH 安装目录（若探测失败，把下面 else 里的路径改成你自己的）
  $proc = Get-Process | Where-Object { $_.Name -match 'dsh|deepseek|harness' } | Select-Object -First 1
  $dshApp = if ($proc -and $proc.Path) { Join-Path (Split-Path $proc.Path -Parent) 'resources\app' } else { "D:\DSH\DSH Desktop\resources\app" }
  "DSH 安装目录: $dshApp"

  # ② 设置 DSH_HOME（关键！否则会装进 ~\.dsh 幽灵 profile）并安装
  $env:DSH_HOME = "$env:APPDATA\dsh-desktop\harness"
  cd "$env:APPDATA\dsh-desktop\harness\profiles\web"
  $env:PATH = "$env:PATH;$env:APPDATA\dsh-desktop\harness\.desktop-bin"
  $env:CI = "true"
  $env:NO_COLOR = "1"
  & "$dshApp\node_modules\node\bin\node.exe" "$dshApp\node_modules\@deepseek-ai\dsh\lib\bin.js" plugin --profile web add --save-exact dshmarket@1.9.0
  ```
  然后重启 DSH。
- 顺带知识：**pnpm v10 在 Windows 上用 junction 创建 store 项目链接**（不需要管理员权限）；但 **DSH 0.9.0+ 的 `healProfilesModuleFallback` 要求 Symbolic Link**，因此 `profiles\node_modules` 兜底层必须用 symlink 而非 junction。安装时的 `missing peer @deepseek-ai/cordis` 警告可忽略——运行时由 `profiles\node_modules` 的兜底层解析到应用内置的 cordis。

---

## 五、迁移成功的判据（自检清单）

- [ ] `LinkType = SymbolicLink`（0.9.0+）或 `Junction`（旧版），`Target` 指向你的数据盘
- [ ] C 盘路径视图与数据盘目标视图完全一致（无"脑裂"——应用没有在 C 盘重建空目录）
- [ ] 会话文件通过 C 路径和数据盘路径看到的是**同一物理文件**（Length / LastWriteTime 一致）
- [ ] 应用重启后历史会话、记忆完整
- [ ] 新会话写入时，数据盘文件 LastWriteTime 实时更新

---

## 六、长期注意事项

1. **任何备份/同步工具**操作 C 盘那个目录时，务必带 `/XJ`（防穿透递归删掉数据盘内容）。
2. **Explorer 里不要对该目录做剪切/删除**。
3. **每次 dsh-desktop 升级后**复查链接是否还在、安装路径是否变化：
   ```powershell
   Get-Item "$env:APPDATA\dsh-desktop" | Select LinkType, Target
   # 如果升级后报 EPERM 或 not a symlink 错误，说明安装路径变了或 junction 需要改为 symlink
   # 参见坑 2.5 的修复方法
   ```
4. 回滚方案（任何时候可用；新窗口也能直接跑）：
   ```powershell
   $src = "$env:APPDATA\dsh-desktop"
   cmd /c rmdir "$src"                                  # 只删链接，不动数据盘
   Rename-Item "$env:APPDATA\dsh-desktop.old" "dsh-desktop"   # 还原原目录
   ```

---

## 七、相关资源与社区

- **官方仓库（DeepSeek Harness）**：<https://github.com/deepseek-ai/deepseek-harness>
  - 仓库 README 中有官方社区频道的入口（Discord 等），打开仓库主页即可看到。
- **插件市场（dshmarket）**：<https://dshmarket.com>（源码：<https://github.com/dsh-market/dsh-market>）
- **市场作者经验帖**（阿里云开发者社区）：<https://developer.aliyun.com/article/1756637>

---


## 八、这些文件都安置在哪（名称与位置速查）

### ① 迁移后的"正式"数据（重点）

| 位置 | 是什么 |
|---|---|
| `$env:APPDATA\dsh-desktop` | **Symbolic Link**（0.9.0+）或 **junction**（旧版），指向数据盘 |
| `<数据盘>:\dsh-data\dsh-desktop\` | 数据**物理存放地**（即链接的 Target） |
| `…\harness\sessions\` | 会话记忆：`*.jsonl.zstd`（每个会话一个压缩文件） |
| `…\harness\storages\` | 长期记忆存储 |
| `…\harness\profiles\web\` | web 插件 profile：`package.json`、`node_modules\`、已装插件 |
| `…\harness\profiles\node_modules\` | 插件依赖兜底层（一堆指向应用安装目录的 symlink；0.9.0+ 必须是 symlink，junction 会报错） |
| `…\Cache` / `…\GPUCache` 等 | 壳缓存（有上限、可随时删） |

> 使用中你看到的路径永远是 `$env:APPDATA\dsh-desktop\...`（C 盘路径不变），实际读写都发生在 `<数据盘>:\dsh-data\dsh-desktop\...`。

### ② 迁移过程产生的"待清理"文件（48 小时后删）

| 位置 | 是什么 |
|---|---|
| `$env:APPDATA\dsh-desktop.old` | 迁移前的原始数据（改名保留，回滚用） |
| `$env:APPDATA\dsh-desktop.pre-migration` | 迁移前做的备份副本 |
| `$env:APPDATA\dsh-desktop.bak-20260820-233422` | 更早的一次快照备份 |
| `<数据盘>:\dsh-migration-backup\dsh-desktop` | 第 2 步做的备份 |
| `$env:USERPROFILE\.dsh\` | 误建的"幽灵 profile"（终端缺 DSH_HOME 所致，可删） |

### ③ 应用自身还会用到的其他位置（与迁移无关，顺带说明）

| 位置 | 是什么 |
|---|---|
| `$env:LOCALAPPDATA\dsh-desktop-updater\installer.exe` | 更新安装包残骸（约 140MB，确认版本正常后可改名/删除） |
| `$env:LOCALAPPDATA\pnpm\store\` | pnpm 包缓存（装插件用，在 C 盘属正常） |
| `<数据盘>:\dsh-data\dsh-desktop\harness\.desktop-bin\` | pnpm 启动器 shim（应用自建，勿删） |
