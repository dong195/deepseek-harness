<#
.SYNOPSIS
DSH Desktop 数据迁移到数据盘 —— 一键脚本（傻瓜式）

.DESCRIPTION
把 DSH 桌面端数据从 C 盘迁移到数据盘（Symbolic Link 方式，应用无感知），
目标盘自动选择（优先 D 盘，否则剩余空间最大的非系统盘），目标文件夹自动创建。
全程逐步确认；失败自动回滚；不删任何数据（清理备份需单独 -Cleanup）。
DSH 0.9.0+ 要求 Symbolic Link（Junction 不再被接受）。脚本自动检测开发者模式状态。

用法（在 PowerShell 窗口运行）：
  右击本文件 → 使用 PowerShell 运行
  或：
    powershell -ExecutionPolicy Bypass -File "DSH迁移一键脚本.ps1"            # 全流程迁移
    powershell -ExecutionPolicy Bypass -File "DSH迁移一键脚本.ps1" -Check      # 只检查环境，不改任何东西
    powershell -ExecutionPolicy Bypass -File "DSH迁移一键脚本.ps1" -Cleanup    # 48 小时后清理备份
    powershell -ExecutionPolicy Bypass -File "DSH迁移一键脚本.ps1" -Rollback   # 回滚迁移
    powershell -ExecutionPolicy Bypass -File "DSH迁移一键脚本.ps1" -Target "E:\dsh-data\dsh-desktop"  # 指定目标盘

注意：
  1. 迁移前请先托盘图标右键退出 DSH（脚本也会自动检测并阻止）。
  2. 目标盘必须为本机 NTFS 分区（不能是 FAT32/移动盘/网络盘）。
  3. 创建 Symbolic Link 需要管理员权限或开启 Windows 开发者模式。
#>
[CmdletBinding()]
param(
    [switch]$Check,      # 只检查环境，不做任何修改
    [switch]$Cleanup,    # 48 小时后清理备份
    [switch]$Rollback,   # 回滚迁移（删链接、还原原目录）
    [string]$Target = "" # 手动指定目标路径，如 "E:\dsh-data\dsh-desktop"
)

$ErrorActionPreference = 'Stop'
$src    = "$env:APPDATA\dsh-desktop"
$srcOld = "$env:APPDATA\dsh-desktop.old"

function Write-Info ($m)  { Write-Host "[信息] $m" -ForegroundColor Cyan }
function Write-Ok ($m)    { Write-Host "[完成] $m" -ForegroundColor Green }
function Write-Warn ($m)  { Write-Host "[注意] $m" -ForegroundColor Yellow }
function Write-Fatal ($m) { Write-Host "[错误] $m" -ForegroundColor Red; exit 1 }

function Ask-Yes ($msg) {
    $r = Read-Host "$msg (y/N)"
    if (-not $r) { return $false }
    return ($r -match '^(y|yes|是)$')
}
function Confirm-Step ($msg) {
    if (-not (Ask-Yes $msg)) { Write-Warn "已取消，未做任何更改"; exit 0 }
}

function Get-DstPath {
    if ($Target) { return $Target }
    $drives = Get-PSDrive -PSProvider FileSystem | Where-Object { $_.Name -ne 'C' -and $_.Free -gt 20GB }
    $pick = if ($drives.Name -contains 'D') { Get-PSDrive -Name D } else { $drives | Sort-Object Free -Descending | Select-Object -First 1 }
    if (-not $pick) { return $null }
    return "$($pick.Name):\dsh-data\dsh-desktop"
}

function Test-NtfsDrive ($path) {
    try {
        $di = [System.IO.DriveInfo]::new([System.IO.Path]::GetPathRoot($path))
        return ($di.DriveFormat -eq 'NTFS')
    } catch { return $null }
}

function Test-DshRunning {
    return [bool](Get-Process | Where-Object { $_.Name -match 'dsh|deepseek|harness' })
}

function Test-DevMode {
    try {
        $val = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock" -ErrorAction SilentlyContinue).AllowDevelopmentWithoutDevLicense
        return ($val -eq 1)
    } catch { return $false }
}

function Test-IsAdmin {
    $id = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object System.Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

function New-DirLink {
    param([string]$Path, [string]$Target)
    # Try SymbolicLink first (0.9.0+), fall back to Junction (old versions)
    try {
        New-Item -ItemType SymbolicLink -Path $Path -Target $Target -ErrorAction Stop | Out-Null
        return $true
    } catch {
        Write-Warn "创建 SymbolicLink 失败（$($_.Exception.Message)），尝试 Junction..."
        try {
            New-Item -ItemType Junction -Path $Path -Target $Target -ErrorAction Stop | Out-Null
            Write-Warn "已创建 Junction（DSH 0.9.0+ 不接受，请开启开发者模式后重新运行）"
            return $true
        } catch {
            return $false
        }
    }
}

function Get-LinkType {
    param([string]$Path)
    $item = Get-Item $Path -Force -ErrorAction SilentlyContinue
    if ($item -and $item.LinkType) { return $item.LinkType }
    return $null
}

function Invoke-RoboCopy ($s, $d, [switch]$ListOnly) {
    $a = @($s, $d, '/E', '/COPY:DAT', '/R:3', '/W:5', '/XJ', '/NFL', '/NDL', '/NJH', '/NJS')
    if ($ListOnly) { $a += '/L' }
    & robocopy @a 2>&1 | Out-Null
    return $LASTEXITCODE   # 0=两侧一致；1=有差异；8 及以上=失败
}

# ============ 模式一：检查（只读） ============
if ($Check) {
    Write-Info "=== 环境检查（只读，不修改任何东西）==="
    Write-Info "源目录: $src  （存在: $(Test-Path $src)）"
    $item = Get-Item $src -Force -ErrorAction SilentlyContinue
    if ($item -and $item.LinkType) { Write-Warn "源目录已是链接: $($item.LinkType) -> $($item.Target)（说明已迁移过）" }
    Write-Info "进程状态: $(if (Test-DshRunning) { 'DSH 正在运行（迁移前需退出）' } else { '未检测到 DSH 进程 ✓' })"
    $devMode = Test-DevMode
    $isAdmin = Test-IsAdmin
    if ($devMode) { Write-Info "开发者模式: 已开启 ✓（可创建 SymbolicLink）" }
    elseif ($isAdmin) { Write-Info "管理员权限: 是 ✓（可创建 SymbolicLink）" }
    else { Write-Warn "开发者模式: 未开启，管理员权限: 否。创建 SymbolicLink 会失败，请先开启开发者模式（设置 → 隐私和安全性 → 开发者选项）或以管理员身份运行" }
    $dst = Get-DstPath
    if ($dst) {
        Write-Info "自动选择的目标: $dst"
        $ntfs = Test-NtfsDrive $dst
        if ($ntfs -eq $true) { Write-Info "目标盘格式: NTFS ✓" }
        elseif ($ntfs -eq $false) { Write-Warn "目标盘格式: 非 NTFS ✗（必须换盘或用 -Target 指定）" }
        else { Write-Warn "目标盘格式: 无法自动检测（请在资源管理器里右键盘符确认 NTFS）" }
    } else {
        Write-Warn "未找到合适数据盘（非系统盘且剩余>20GB），可用 -Target 参数指定"
    }
    Write-Info "检查完成。"
    exit 0
}

# ============ 模式二：清理备份（48 小时后） ============
if ($Cleanup) {
    Write-Info "=== 清理备份模式（请在迁移稳定 48 小时后使用）==="
    if (Test-DshRunning) { Write-Warn "建议先退出 DSH 再清理" }
    $targets = @()
    if (Test-Path $srcOld) { $targets += $srcOld }
    if (Test-Path "$env:APPDATA\dsh-desktop.pre-migration") { $targets += "$env:APPDATA\dsh-desktop.pre-migration" }
    Get-ChildItem "$env:APPDATA" -Directory -Filter "dsh-desktop.bak-*" -ErrorAction SilentlyContinue | ForEach-Object { $targets += $_.FullName }
    $dstTmp = Get-DstPath
    if ($dstTmp) {
        $backupDir = "$($dstTmp.Substring(0,1)):\dsh-migration-backup\dsh-desktop"
        if (Test-Path $backupDir) { $targets += $backupDir }
    }
    if ($targets.Count -eq 0) { Write-Ok "没有发现需要清理的备份"; exit 0 }
    Write-Info "将删除以下备份："
    $targets | ForEach-Object { Write-Host "  - $_" -ForegroundColor Yellow }
    if (Ask-Yes "确认删除以上全部备份？（删除后不可恢复）") {
        foreach ($t in $targets) { Remove-Item $t -Recurse -Force; Write-Ok "已删除 $t" }
    } else { Write-Warn "已取消" }
    $ghost = "$env:USERPROFILE\.dsh"
    if (Test-Path $ghost -and (Ask-Yes "发现误建的幽灵目录 `$ghost，是否一并删除？")) {
        Remove-Item $ghost -Recurse -Force; Write-Ok "已删除 $ghost"
    }
    $inst = "$env:LOCALAPPDATA\dsh-desktop-updater\installer.exe"
    if (Test-Path $inst -and (Ask-Yes "发现更新安装包残骸 installer.exe（约 140MB），是否改名保留？")) {
        Rename-Item $inst "$inst.old" -Force; Write-Ok "已改名 $inst.old"
    }
    Write-Ok "清理完成"
    exit 0
}

# ============ 模式三：回滚 ============
if ($Rollback) {
    Write-Info "=== 回滚模式 ==="
    $item = Get-Item $src -Force -ErrorAction SilentlyContinue
    $linkT = Get-LinkType $src
    if ($item -and $linkT) {
        if (Ask-Yes "将删除链接（$linkT）$src 并把 $srcOld 还原回去。继续？") {
            cmd /c rmdir "$src"
            Write-Ok "链接已删除（数据盘内容未动）"
            if (Test-Path $srcOld) { Rename-Item $srcOld "dsh-desktop"; Write-Ok "原目录已还原" }
            else { Write-Warn "未找到 $srcOld（可能已被清理）" }
        } else { Write-Warn "已取消" }
    } else {
        Write-Warn "源目录当前不是链接，无需回滚"
    }
    exit 0
}

# ============ 模式四：全流程迁移 ============
Write-Info "=== DSH 数据迁移到数据盘（一键流程）==="

# 前置检查
if (Test-DshRunning) { Write-Fatal "检测到 DSH 正在运行！请先托盘图标右键→退出，再运行本脚本" }

$devMode = Test-DevMode
$isAdmin = Test-IsAdmin
if (-not $devMode -and -not $isAdmin) {
    Write-Warn "未开启开发者模式且非管理员权限，创建 SymbolicLink 可能失败"
    Write-Warn "建议：开启 Windows 开发者模式（设置 → 隐私和安全性 → 开发者选项）或以管理员身份运行此脚本"
    if (-not (Ask-Yes "仍然继续？（Junction 可作为旧版 DSH 的兼容方案，0.9.0+ 不接受）")) { exit 0 }
}

$dst = Get-DstPath
if (-not $dst) { Write-Fatal "未找到合适数据盘（非系统盘、剩余>20GB），请用 -Target 指定，例如 -Target `"E:\dsh-data\dsh-desktop`"" }
$ntfs = Test-NtfsDrive $dst
if ($ntfs -eq $false) { Write-Fatal "目标盘不是 NTFS（$dst），请换盘或指定 -Target" }

$item = Get-Item $src -Force -ErrorAction SilentlyContinue
$existingLinkType = Get-LinkType $src
if ($item -and $existingLinkType) { Write-Fatal "检测到已迁移过（$src 已是 $existingLinkType 链接）。如需回滚请用 -Rollback" }
if (-not (Test-Path $src)) { Write-Fatal "源目录不存在：$src" }

Write-Info "源:   $src"
Write-Info "目标: $dst"
if (-not (Test-Path $dst)) {
    New-Item -ItemType Directory $dst -Force | Out-Null
    Write-Ok "目标文件夹已自动创建"
} elseif ((Get-ChildItem $dst -Force -ErrorAction SilentlyContinue | Measure-Object).Count -gt 0) {
    Write-Fatal "目标文件夹已存在且有内容！请确认里面没有需要的数据后手动清空，再运行本脚本"
}

Confirm-Step "将开始：备份→复制→校验→改名→建链接。继续？"

# 第 1 步：备份
if (Ask-Yes "是否先做备份（强烈建议）？") {
    $backup = "$($dst.Substring(0,1)):\dsh-migration-backup\dsh-desktop"
    Write-Info "第 1/4 步：备份到 $backup"
    $code = Invoke-RoboCopy $src $backup
    if ($code -gt 7) { Write-Fatal "备份失败（robocopy 退出码 $code）" }
    Write-Ok "备份完成"
} else {
    Write-Warn "跳过备份（风险自负）"
}

# 第 2 步：复制
Write-Info "第 2/4 步：复制数据到 $dst"
$code = Invoke-RoboCopy $src $dst
if ($code -gt 7) { Write-Fatal "复制失败（robocopy 退出码 $code）" }
Write-Ok "复制完成"

# 第 3 步：校验
Write-Info "第 3/4 步：校验（0 差异才继续）"
$code = Invoke-RoboCopy $src $dst -ListOnly
if ($code -ne 0) { Write-Fatal "校验发现差异（robocopy 退出码 $code），请检查后重试，不要继续" }
Get-ChildItem "$src\harness\sessions" -Recurse -File -Filter *.zstd -ErrorAction SilentlyContinue | ForEach-Object {
    $rel = $_.FullName.Substring($src.Length)
    if ((Get-FileHash $_.FullName -Algorithm SHA256).Hash -ne (Get-FileHash "$dst$rel" -Algorithm SHA256).Hash) {
        Write-Fatal "会话文件哈希不一致: $rel"
    }
}
Write-Ok "校验通过"

# 第 4 步：改名 + 建链接
Confirm-Step "校验通过。将执行：改名 dsh-desktop → dsh-desktop.old，再创建 Symbolic Link。继续？"
Rename-Item $src "dsh-desktop.old"
Write-Ok "原目录已改名 $srcOld"
$linkOk = New-DirLink -Path $src -Target $dst
if (-not $linkOk) {
    Write-Warn "创建链接失败，正在自动回滚改名…"
    if (Test-Path $srcOld) { Rename-Item $srcOld "dsh-desktop" }
    Write-Fatal "已回滚。原因：无法创建链接（请确认开发者模式已开启或以管理员身份运行）"
}
$verify = Get-Item $src -Force
$verifyType = $verify.LinkType
Write-Ok "链接创建成功: $src -> $dst（类型: $verifyType）"
if ($verifyType -eq 'Junction') {
    Write-Warn "当前创建的是 Junction，DSH 0.9.0+ 不接受此类型。如需 Symbolic Link，请开启开发者模式后重新运行。"
}

$scriptName = $MyInvocation.MyCommand.Name
Write-Info ""
Write-Ok "迁移完成！接下来："
Write-Host "  1. 重启 DSH，确认历史会话、记忆都在" -ForegroundColor Green
Write-Host "  2. 打开新会话，确认 $dst 下文件时间戳在更新（写入已走数据盘）" -ForegroundColor Green
Write-Host "  3. 48 小时后确认稳定，再运行： .\$scriptName -Cleanup" -ForegroundColor Green
Write-Host "  4. 想撤销？运行： .\$scriptName -Rollback" -ForegroundColor Green
