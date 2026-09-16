# DSH 数据迁移到数据盘 —— 纯享版（傻瓜式：只有步骤 + 代码）

> 用法：把下面的代码块按顺序**复制粘贴到同一个 PowerShell 窗口**逐段执行即可。
> 目标盘自动选择（优先 D 盘，否则选剩余空间最大的非系统盘）、目标文件夹自动创建，全程零手动路径。
> 原理与踩坑解释见文末。
> 💡 **不想手动复制代码？直接用同目录的《DSH迁移一键脚本.ps1》**，支持 `-Check`（先体检）/ 全流程 / `-Cleanup`（48h 后清理）/ `-Rollback`（回滚）四种模式。

---

## 第 0 步：初始化（自动选盘 + 自动建文件夹）

```powershell
$dst = ""
if (-not $dst) {
  $drives = Get-PSDrive -PSProvider FileSystem | Where-Object { $_.Name -ne 'C' -and $_.Free -gt 20GB }
  $pick = if ($drives.Name -contains 'D') { Get-PSDrive -Name D } else { $drives | Sort-Object Free -Descending | Select-Object -First 1 }
  if (-not $pick) { Write-Host "没找到合适数据盘，请把 $dst 改成你的盘符路径后重跑"; exit 1 }
  $dst = "$($pick.Name):\dsh-data\dsh-desktop"
}
New-Item -ItemType Directory $dst -Force | Out-Null
$src = "$env:APPDATA\dsh-desktop"
"源:   $src"
"目标: $dst"
```

## 第 1 步：退出 DSH（托盘退出，禁止强杀）

```powershell
Get-Process | Where-Object { $_.Name -match 'dsh|deepseek|harness' }
# 无输出 = 已退出，继续下一步；有输出 = 还没退干净
```

## 第 2 步：备份

```powershell
$backup = "$($dst.Substring(0,1)):\dsh-migration-backup\dsh-desktop"
robocopy $src $backup /E /COPY:DAT /R:3 /W:5 /XJ /NFL /NDL
```

## 第 3 步：复制到目标盘

```powershell
robocopy $src $dst /E /COPY:DAT /R:3 /W:5 /XJ /NFL /NDL
```

## 第 4 步：校验（退出码 0 才继续）

```powershell
robocopy $src $dst /E /XJ /L /NFL /NDL /NJH /NJS
"退出码: $LASTEXITCODE   （0=一致；1=有差异，先排查）"
Get-ChildItem "$src\harness\sessions" -Recurse -File -Filter *.zstd -ErrorAction SilentlyContinue | ForEach-Object {
  $rel = $_.FullName.Substring($src.Length)
  if ((Get-FileHash $_.FullName -Algorithm SHA256).Hash -ne (Get-FileHash "$dst$rel" -Algorithm SHA256).Hash) { "MISMATCH: $rel" }
}
"哈希抽查完成"
```

## 第 5 步：原目录改名

```powershell
Rename-Item $src "dsh-desktop.old"
```

## 第 6 步：建立链接（关键，顺序不能反）

> DSH 0.9.0+ 要求 Symbolic Link（不接受 Junction）。创建 Symbolic Link 需要管理员权限或开启 Windows 开发者模式。
> 如未开启开发者模式，请先在管理员 PowerShell 中执行：
> `Set-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock" -Name AllowDevelopmentWithoutDevLicense -Value 1 -Type DWord`
> 或者用 `New-Item -ItemType Junction` 作为兼容方案（旧版 DSH 可用，0.9.0+ 会报错）。

```powershell
New-Item -ItemType SymbolicLink -Path $src -Target $dst
Get-Item $src | Select LinkType, Target   # 必须显示 LinkType=SymbolicLink
```

## 第 7 步：重启 DSH，验证写入已走数据盘

```powershell
Get-ChildItem "$dst\harness\sessions" -Recurse -Filter *.zstd |
  Sort-Object LastWriteTime -Descending | Select-Object -First 3 LastWriteTime, FullName
```

## 第 8 步：48 小时后清理备份（链接保留！）

```powershell
Remove-Item "$env:APPDATA\dsh-desktop.old" -Recurse -Force
Remove-Item $backup -Recurse -Force
```

---

## 附：插件市场安装失败的修复（如遇此问题）

```powershell
$proc = Get-Process | Where-Object { $_.Name -match 'dsh|deepseek|harness' } | Select-Object -First 1
$dshApp = if ($proc -and $proc.Path) { Join-Path (Split-Path $proc.Path -Parent) 'resources\app' } else { "D:\DSH\DSH Desktop\resources\app" }
$env:DSH_HOME = "$env:APPDATA\dsh-desktop\harness"
cd "$env:APPDATA\dsh-desktop\harness\profiles\web"
$env:PATH = "$env:PATH;$env:APPDATA\dsh-desktop\harness\.desktop-bin"
$env:CI = "true"
$env:NO_COLOR = "1"
& "$dshApp\node_modules\node\bin\node.exe" "$dshApp\node_modules\@deepseek-ai\dsh\lib\bin.js" plugin --profile web add --save-exact dshmarket@1.9.0
# 跑完重启 DSH
```

---

## 解释（为什么这么做 / 为什么之前会失败）

### 原理
- **Symbolic Link（符号链接）**：把 C 盘原路径"变成"一个指向数据盘的链接，应用无感知，数据物理上全在数据盘。需要管理员权限或开启 Windows 开发者模式。DSH 0.9.0+ 要求 Symbolic Link（Junction 不再被接受）。
- **junction（目录联接）**：旧版 DSH 可用，不需要管理员权限。0.9.0+ 不再接受，会报 `EPERM: operation not permitted, symlink` 或 `exists and is not a symlink` 错误。
- **为什么先复制再改名再建链接**：建链接时原路径必须不存在；把原目录改名成 `.old` 只是让位，不是删除，随时能回滚。
- **为什么必须退出应用再操作**：会话文件 `session.jsonl.zstd` 实时写入，运行中复制会拿到半截文件 = 损坏（这是"每次迁移都损坏"的真正原因）。

### 命令里的细节
- `$dst = ""` 留空 = 自动选盘（优先 D 盘，否则剩余空间最大的非系统盘）；想指定就填如 `"E:\dsh-data\dsh-desktop"`。
- `/XJ`：让 robocopy 不穿透 junction，防止循环或误删。
- 第 4 步退出码：`0` = 两侧一致；`1` = 有差异（robocopy 的约定，不是报错）。
- 第 8 步删的是 `.old`（旧数据）和备份，**链接本身永远保留**。

### 常见坑
1. **`mklink` 在 PowerShell 里不识别**（它是 cmd 的命令）→ 一律用 `New-Item -ItemType SymbolicLink`（0.9.0+）或 `New-Item -ItemType Junction`（旧版）。
2. **禁止一行式长命令**（用 `;` 串）：上一步失败也会继续执行，容易把数据目录搬空却没建成链接。
3. **Explorer 里不要剪切/删除那个链接目录**——会穿透链接把数据盘内容删掉；删链接用 `cmd /c rmdir`。
4. **备份/同步工具操作该目录必须带 `/XJ`**，否则可能顺着链接递归删除。
5. **DSH 0.9.0+ 不再接受 Junction**：旧版迁移用的 junction，升级 0.9.0 后会报 `EPERM: operation not permitted, symlink` 或 `exists and is not a symlink or dsh-managed module proxy`。修复方法：开启开发者模式，删除旧 junction，用 `New-Item -ItemType SymbolicLink` 重建。
6. **更新后安装路径可能变化**：DSH 更新可能装到不同路径（如 `D:\DSH\DSH Desktop` 而非 `D:\DSH Desktop`），导致旧的内部 symlink 全部失效。修复方法：删除 `profiles\node_modules` 后按新安装路径重建全部 symlink。
7. **插件市场安装失败的三重原因**：
   - pnpm store 里包下载残缺（首次下载中断留下的坏缓存）→ 重跑会自动重新下载；
   - 手动 `pnpm add` 不会注册到 `dsh.profile.bundles`（加载清单）→ 必须用 `dsh plugin add` 命令装；
   - 终端里没有 `DSH_HOME` 时 CLI 会装到 `~\.dsh` 幽灵目录 → 先 `$env:DSH_HOME = "$env:APPDATA\dsh-desktop\harness"` 再装。

### 相关资源
- 官方仓库：<https://github.com/deepseek-ai/deepseek-harness>（README 里有官方社区入口）
- 插件市场：<https://dshmarket.com> ｜ <https://github.com/dsh-market/dsh-market>

---

## 文件安置速查（这些文件都在哪、叫什么）

**迁移后（正式数据）**
- `$env:APPDATA\dsh-desktop` → 现在是一个 **Symbolic Link**（0.9.0+）或 **junction**（旧版），指向数据盘
- 数据物理位置：`<数据盘>:\dsh-data\dsh-desktop\`
  - `harness\sessions\*.jsonl.zstd`＝会话记忆 ｜ `harness\storages\`＝长期记忆
  - `harness\profiles\web\`＝插件 profile（package.json、node_modules）
  - `harness\profiles\node_modules\`＝内部 symlink 兜底层（指向应用安装目录的 node_modules）
  - `Cache\`、`GPUCache\` 等＝壳缓存（可随时删）

**待清理（48 小时后删）**
- `$env:APPDATA\dsh-desktop.old`＝迁移前原始数据（回滚用）
- `$env:APPDATA\dsh-desktop.pre-migration`、`…bak-20260820-233422`＝备份副本
- `<数据盘>:\dsh-migration-backup\dsh-desktop`＝第 2 步备份
- `$env:USERPROFILE\.dsh\`＝误建的幽灵 profile（可删）

**其他（与迁移无关）**
- `$env:LOCALAPPDATA\dsh-desktop-updater\installer.exe`＝更新包残骸（约 140MB，可清）
- `$env:LOCALAPPDATA\pnpm\store\`＝pnpm 包缓存
- `<数据盘>:\dsh-data\dsh-desktop\harness\.desktop-bin\`＝pnpm 启动器（勿删）
