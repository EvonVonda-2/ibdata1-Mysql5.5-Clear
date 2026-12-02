<#
.SYNOPSIS
  MySQL 5.5 ibdata1 回收 - 图形界面（自动扫描路径）

.EXAMPLE
  双击 start-gui.bat  或:
  powershell -ExecutionPolicy Bypass -File .\mysql55-reclaim-gui.ps1
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

function Test-GuiAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$WorkerScript = Join-Path $ScriptDir 'mysql55-reclaim-ibdata1.ps1'
if (-not (Test-Path -LiteralPath $WorkerScript)) {
    [void][System.Windows.Forms.MessageBox]::Show("找不到:`n$WorkerScript", '错误')
    exit 1
}

if (-not (Test-GuiAdmin)) {
    $r = [System.Windows.Forms.MessageBox]::Show(
        "当前不是管理员。`nRebuild / 启停服务 / 删旧目录都会失败。`n`n请关闭后用 start-gui.bat（会自动提权）。`n`n仍要继续打开界面吗？",
        '需要管理员',
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Warning)
    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { exit 1 }
}

$form = New-Object System.Windows.Forms.Form
$form.Text = 'MySQL ibdata1 回收工具 (5.5)'
$form.Size = New-Object System.Drawing.Size(960, 780)
$form.StartPosition = 'CenterScreen'
$form.MinimumSize = New-Object System.Drawing.Size(860, 660)
$form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

function New-Label([string]$text, [int]$x, [int]$y, [int]$w = 90) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text
    $l.Location = New-Object System.Drawing.Point($x, $y)
    $l.Size = New-Object System.Drawing.Size($w, 22)
    return $l
}
function New-Text([string]$text, [int]$x, [int]$y, [int]$w = 280) {
    $t = New-Object System.Windows.Forms.TextBox
    $t.Text = $text
    $t.Location = New-Object System.Drawing.Point($x, $y)
    $t.Size = New-Object System.Drawing.Size($w, 24)
    return $t
}

# ---- 设置 ----
$grp = New-Object System.Windows.Forms.GroupBox
$grp.Text = '连接与路径（启动时自动扫描；一般只需填密码）'
$grp.Location = New-Object System.Drawing.Point(12, 8)
$grp.Size = New-Object System.Drawing.Size(920, 200)
$form.Controls.Add($grp)

$grp.Controls.Add((New-Label 'MysqlBin' 12 28))
$txtBin = New-Text '' 100 26 520
$grp.Controls.Add($txtBin)

$grp.Controls.Add((New-Label 'my.ini' 12 56))
$txtIni = New-Text '' 100 54 520
$grp.Controls.Add($txtIni)

$grp.Controls.Add((New-Label '服务名' 12 84))
$txtSvc = New-Text '' 100 82 140
$grp.Controls.Add($txtSvc)
$grp.Controls.Add((New-Label '用户' 260 84 40))
$txtUser = New-Text 'root' 300 82 90
$grp.Controls.Add($txtUser)
$grp.Controls.Add((New-Label '密码' 410 84 40))
$txtPwd = New-Text '' 450 82 140
$txtPwd.UseSystemPasswordChar = $true
$grp.Controls.Add($txtPwd)

$btnScan = New-Object System.Windows.Forms.Button
$btnScan.Text = '重新扫描'
$btnScan.Location = New-Object System.Drawing.Point(620, 80)
$btnScan.Size = New-Object System.Drawing.Size(100, 28)
$grp.Controls.Add($btnScan)

$grp.Controls.Add((New-Label 'DumpDir' 12 112))
$txtDump = New-Text '' 100 110 520
$grp.Controls.Add($txtDump)

$grp.Controls.Add((New-Label 'OldData' 12 140))
$txtOld = New-Text '' 100 138 520
$grp.Controls.Add($txtOld)

$chkRename = New-Object System.Windows.Forms.CheckBox
$chkRename.Text = '同盘改名(无第二块大盘时勾选)'
$chkRename.Checked = $true
$chkRename.Location = New-Object System.Drawing.Point(640, 138)
$chkRename.AutoSize = $true
$grp.Controls.Add($chkRename)

$grp.Controls.Add((New-Label 'LogRoot' 640 28 70))
$txtLogRoot = New-Text '' 710 26 180
$grp.Controls.Add($txtLogRoot)

$lblTip = New-Object System.Windows.Forms.Label
$lblTip.Text = '提示: 路径可自动填；密码通常需手填。DumpDir 会优先选空闲大的盘；Rebuild 中断后再点 3 可续跑。'
$lblTip.Location = New-Object System.Drawing.Point(12, 170)
$lblTip.Size = New-Object System.Drawing.Size(890, 22)
$lblTip.ForeColor = [System.Drawing.Color]::DarkSlateGray
$grp.Controls.Add($lblTip)

# ---- 步骤按钮 ----
$grpStep = New-Object System.Windows.Forms.GroupBox
$grpStep.Text = '按 1→2→3→4→5→6 顺序点（7 有日志盘再做）'
$grpStep.Location = New-Object System.Drawing.Point(12, 216)
$grpStep.Size = New-Object System.Drawing.Size(920, 96)
$form.Controls.Add($grpStep)

$btnMeta = @(
    @{ K = 'Diagnose';  T = "1 诊断" },
    @{ K = 'Dump';      T = "2 导出" },
    @{ K = 'Rebuild';   T = "3 重建" },
    @{ K = 'Import';    T = "4 导入" },
    @{ K = 'Verify';    T = "5 校验" },
    @{ K = 'DeleteOld'; T = "6 删旧目录" },
    @{ K = 'MoveLogs';  T = "7 迁日志" }
)
$btns = @{}
$bx = 16
foreach ($m in $btnMeta) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $m.T
    $b.Tag = $m.K
    $b.Location = New-Object System.Drawing.Point($bx, 34)
    $b.Size = New-Object System.Drawing.Size(120, 44)
    $grpStep.Controls.Add($b)
    $btns[$m.K] = $b
    $bx += 126
}

$txtOut = New-Object System.Windows.Forms.TextBox
$txtOut.Multiline = $true
$txtOut.ScrollBars = 'Both'
$txtOut.ReadOnly = $true
$txtOut.Font = New-Object System.Drawing.Font('Consolas', 9)
$txtOut.Location = New-Object System.Drawing.Point(12, 326)
$txtOut.Size = New-Object System.Drawing.Size(920, 370)
$txtOut.Anchor = 'Top,Bottom,Left,Right'
$form.Controls.Add($txtOut)

$lblStatus = New-Object System.Windows.Forms.Label
$adminHint = $(if (Test-GuiAdmin) { '管理员' } else { '非管理员' })
$lblStatus.Text = "就绪（$adminHint）：自动扫描后填密码 → 1 诊断"
$lblStatus.Location = New-Object System.Drawing.Point(12, 706)
$lblStatus.Size = New-Object System.Drawing.Size(920, 24)
$lblStatus.Anchor = 'Bottom,Left,Right'
$form.Controls.Add($lblStatus)

$script:busy = $false
$script:pendingJob = $null
$script:pendingPhase = ''
$script:pollTimer = $null
$script:detectedDatadir = ''

function Write-UiLog([string]$msg) {
    if ($txtOut.IsDisposed) { return }
    if ($txtOut.InvokeRequired) {
        [void]$txtOut.BeginInvoke([Action[string]] { param($m) Write-UiLog $m }, $msg)
        return
    }
    $txtOut.AppendText( "$(Get-Date -Format 'HH:mm:ss')  $msg`r`n" )
}

function Set-UiBusy([bool]$on) {
    $script:busy = $on
    foreach ($k in $btns.Keys) { $btns[$k].Enabled = -not $on }
    $btnScan.Enabled = -not $on
    $lblStatus.Text = $(if ($on) { '运行中，请勿关闭…' } else { '就绪' })
    [System.Windows.Forms.Application]::DoEvents()
}

function Quote-Arg([string]$a) {
    if ($null -eq $a) { return '""' }
    if ($a -match '[\s"]') { return ('"{0}"' -f ($a -replace '"', '\"')) }
    return $a
}

function Resolve-GuiIniPath([string]$raw) {
    $p = "$raw".Trim().TrimEnd('\', '/')
    if ([string]::IsNullOrWhiteSpace($p)) { return $p }
    if ((Test-Path -LiteralPath $p -PathType Container) -and (Test-Path -LiteralPath (Join-Path $p 'my.ini') -PathType Leaf)) {
        return (Join-Path $p 'my.ini')
    }
    return $p
}

function Get-ServiceImagePath([string]$ServiceName) {
    try {
        $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName"
        $img = (Get-ItemProperty -LiteralPath $key -ErrorAction Stop).ImagePath
        if ($img) { return [string]$img }
    }
    catch { }
    try {
        $cim = Get-CimInstance -ClassName Win32_Service -Filter "Name='$ServiceName'" -ErrorAction Stop
        if ($cim -and $cim.PathName) { return [string]$cim.PathName }
    }
    catch { }
    return $null
}

function Get-IniDatadir([string]$IniPath) {
    if (-not (Test-Path -LiteralPath $IniPath -PathType Leaf)) { return $null }
    $raw = [System.IO.File]::ReadAllText($IniPath)
    $raw = $raw -replace "`r`n", "`n" -replace "`r", "`n"
    foreach ($line in ($raw -split "`n")) {
        $t = $line.Trim()
        if ($t -match '^\s*[#;]') { continue }
        if ($t -match 'datadir' -and $t -match 'innodb_file') { continue }
        if ($t -match '^\s*datadir\s*=\s*(.+)\s*$') {
            return $Matches[1].Trim().Trim('"').TrimEnd('\', '/')
        }
    }
    return $null
}

function Find-MysqlBinCandidates {
    $list = New-Object System.Collections.Generic.List[string]
    $roots = @(
        ${env:ProgramFiles},
        ${env:ProgramFiles(x86)},
        'C:\Program Files',
        'D:\Program Files',
        'E:\Program Files'
    ) | Where-Object { $_ } | Select-Object -Unique

    foreach ($root in $roots) {
        $mysqlRoot = Join-Path $root 'MySQL'
        if (-not (Test-Path -LiteralPath $mysqlRoot)) { continue }
        Get-ChildItem -LiteralPath $mysqlRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            $bin = Join-Path $_.FullName 'bin'
            $mysqld = Join-Path $bin 'mysqld.exe'
            if (Test-Path -LiteralPath $mysqld) { $list.Add($bin) }
        }
    }

    $cmd = Get-Command mysql.exe -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) {
        $bin = Split-Path -Parent $cmd.Source
        if ((Test-Path (Join-Path $bin 'mysqld.exe')) -and -not ($list -contains $bin)) {
            $list.Insert(0, $bin)
        }
    }
    return , $list.ToArray()
}

function Find-MyIniCandidates {
    $list = New-Object System.Collections.Generic.List[string]
    $dirs = @(
        'C:\ProgramData\MySQL',
        'D:\ProgramData\MySQL',
        'E:\ProgramData\MySQL',
        (Join-Path $env:ProgramData 'MySQL')
    ) | Where-Object { $_ } | Select-Object -Unique

    foreach ($d in $dirs) {
        if (-not (Test-Path -LiteralPath $d)) { continue }
        Get-ChildItem -LiteralPath $d -Recurse -Filter 'my.ini' -ErrorAction SilentlyContinue |
            Select-Object -First 20 |
            ForEach-Object { $list.Add($_.FullName) }
    }

    foreach ($bin in (Find-MysqlBinCandidates)) {
        $basedir = Split-Path -Parent $bin
        foreach ($name in @('my.ini', 'my.cnf')) {
            $p = Join-Path $basedir $name
            if ((Test-Path -LiteralPath $p -PathType Leaf) -and -not ($list -contains $p)) {
                $list.Add($p)
            }
        }
    }
    return , $list.ToArray()
}

function Choose-DumpDir([string]$Datadir) {
    $dataRoot = $null
    if ($Datadir) {
        try { $dataRoot = [System.IO.Path]::GetPathRoot($Datadir).TrimEnd('\').ToUpperInvariant() } catch { }
    }

    $drives = @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue |
        Where-Object { $null -ne $_.Free -and $_.Name -match '^[A-Z]$' } |
        Sort-Object Free -Descending)

    # 优先：非 datadir 盘且空闲 >= 40GB
    foreach ($d in $drives) {
        $root = ("{0}:" -f $d.Name).ToUpperInvariant()
        if ($dataRoot -and $root -eq $dataRoot) { continue }
        if ($d.Free -ge 40GB) {
            return (Join-Path ("{0}:\" -f $d.Name) 'mysql_dump')
        }
    }
    # 其次：任意空闲最大盘
    if ($drives.Count -gt 0) {
        return (Join-Path ("{0}:\" -f $drives[0].Name) 'mysql_dump')
    }
    return 'C:\mysql_dump'
}

function Choose-LogRoot {
    foreach ($letter in @('L', 'E', 'F', 'G', 'H')) {
        $drive = Get-PSDrive -Name $letter -ErrorAction SilentlyContinue
        if ($drive -and $null -ne $drive.Free -and $drive.Free -ge 80GB) {
            return ("{0}:\MySQL" -f $letter)
        }
    }
    return 'L:\MySQL'
}

function Find-MysqlEnvironment {
    $notes = New-Object System.Collections.Generic.List[string]
    $result = [ordered]@{
        ServiceName = ''
        MysqlBin    = ''
        DefaultsFile = ''
        Datadir     = ''
        DumpDir     = ''
        OldData     = ''
        LogRoot     = ''
        UseRename   = $true
        Notes       = $notes
    }

    # 1) 服务
    $svcs = @(Get-Service -ErrorAction SilentlyContinue | Where-Object {
            $_.Name -match '^(MySQL|MariaDB)' -or $_.DisplayName -match 'MySQL|MariaDB'
        } | Sort-Object @{ Expression = { if ($_.Status -eq 'Running') { 0 } else { 1 } } }, Name)

    if ($svcs.Count -eq 0) {
        $notes.Add('未找到 MySQL/MariaDB 服务，将按常见目录猜测')
    }
    else {
        $pick = $svcs | Where-Object { $_.Name -match '55|5\.5' } | Select-Object -First 1
        if (-not $pick) { $pick = $svcs[0] }
        $result.ServiceName = $pick.Name
        $notes.Add(("服务: {0} ({1})" -f $pick.Name, $pick.Status))
        if ($svcs.Count -gt 1) {
            $notes.Add(('本机还有其它服务: {0}' -f (($svcs | ForEach-Object { $_.Name }) -join ', ')))
        }

        $img = Get-ServiceImagePath $pick.Name
        if ($img) {
            $notes.Add("ImagePath: $img")
            # 例: "C:\Program Files\MySQL\...\bin\mysqld" --defaults-file="C:\ProgramData\...\my.ini" MySQL55
            $exe = $null
            if ($img -match '(?i)"([^"]*\\mysqld(?:\.exe)?)"') {
                $exe = $Matches[1]
            }
            elseif ($img -match '(?i)([A-Za-z]:\\[^\s"]*\\mysqld(?:\.exe)?)') {
                $exe = $Matches[1]
            }
            if ($exe) {
                if (-not $exe.EndsWith('.exe', [StringComparison]::OrdinalIgnoreCase)) { $exe = "$exe.exe" }
                if (Test-Path -LiteralPath $exe) {
                    $result.MysqlBin = Split-Path -Parent $exe
                }
            }
            $ini = $null
            if ($img -match '(?i)--defaults-file="([^"]+)"') {
                $ini = $Matches[1]
            }
            elseif ($img -match '(?i)--defaults-file=([^\s]+)') {
                $ini = $Matches[1]
            }
            if ($ini) {
                if (Test-Path -LiteralPath $ini -PathType Container) {
                    $c = Join-Path $ini 'my.ini'
                    if (Test-Path -LiteralPath $c) { $ini = $c }
                }
                if (Test-Path -LiteralPath $ini -PathType Leaf) {
                    $result.DefaultsFile = (Get-Item -LiteralPath $ini).FullName
                }
                elseif (Test-Path -LiteralPath $ini) {
                    $notes.Add("defaults-file 路径存在但不是普通文件: $ini")
                }
                else {
                    $notes.Add("服务写了 defaults-file 但文件不存在: $ini")
                }
            }
        }
    }

    # 2) 补全 bin
    if (-not $result.MysqlBin) {
        $bins = @(Find-MysqlBinCandidates)
        if ($bins.Count -gt 0) {
            # 优先 5.5
            $prefer = $bins | Where-Object { $_ -match '5\.5|55' } | Select-Object -First 1
            $result.MysqlBin = $(if ($prefer) { $prefer } else { $bins[0] })
            $notes.Add("MysqlBin 来自目录扫描: $($result.MysqlBin)")
        }
    }
    else {
        $notes.Add("MysqlBin 来自服务: $($result.MysqlBin)")
    }

    # 3) 补全 my.ini
    if (-not $result.DefaultsFile) {
        $inis = @(Find-MyIniCandidates)
        if ($inis.Count -gt 0) {
            $prefer = $inis | Where-Object { $_ -match '5\.5|55' } | Select-Object -First 1
            $result.DefaultsFile = $(if ($prefer) { $prefer } else { $inis[0] })
            $notes.Add("my.ini 来自目录扫描: $($result.DefaultsFile)")
        }
    }
    else {
        $notes.Add("my.ini 来自服务 defaults-file: $($result.DefaultsFile)")
    }

    # 4) datadir / OldData
    if ($result.DefaultsFile) {
        $dd = Get-IniDatadir $result.DefaultsFile
        if ($dd) {
            $result.Datadir = $dd
            $parent = Split-Path -Parent $dd
            $old = Join-Path $parent 'data_old'
            # 若已有 data_old_* 带时间戳的，仍默认 data_old（续跑友好）；存在则提示
            $result.OldData = $old
            if (Test-Path -LiteralPath $old) {
                $notes.Add("注意: 已存在 $old （可能是上次 Rebuild 备份，续跑/导入后可删）")
            }
            $notes.Add("datadir: $dd")
        }
    }

    # 5) DumpDir：优先空闲大盘，尽量避开 datadir 盘
    $result.DumpDir = Choose-DumpDir $result.Datadir
    $notes.Add("建议 DumpDir: $($result.DumpDir)")

    # 6) 同盘改名：若 datadir 盘以外没有 >= 100GB 空闲，默认勾选
    $result.UseRename = $true
    if ($result.Datadir) {
        $dataRoot = [System.IO.Path]::GetPathRoot($result.Datadir).TrimEnd('\').ToUpperInvariant()
        $otherBig = @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue | Where-Object {
                $null -ne $_.Free -and $_.Free -ge 100GB -and
                (("{0}:" -f $_.Name).ToUpperInvariant() -ne $dataRoot)
            })
        if ($otherBig.Count -gt 0) {
            $result.UseRename = $false
            $notes.Add(('检测到其它大空闲盘 {0}，可不勾「同盘改名」（也可仍勾选）' -f `
                (($otherBig | ForEach-Object { $_.Name + ':' }) -join ',')))
        }
        else {
            $notes.Add('未发现其它足够空闲的大盘，建议勾选「同盘改名」')
        }
    }

    $result.LogRoot = Choose-LogRoot
    if (-not $result.ServiceName) { $result.ServiceName = 'MySQL55' }

    return [pscustomobject]$result
}

function Apply-ScanResult($envInfo) {
    if ($envInfo.MysqlBin) { $txtBin.Text = $envInfo.MysqlBin }
    if ($envInfo.DefaultsFile) { $txtIni.Text = $envInfo.DefaultsFile }
    if ($envInfo.ServiceName) { $txtSvc.Text = $envInfo.ServiceName }
    if ($envInfo.DumpDir) { $txtDump.Text = $envInfo.DumpDir }
    if ($envInfo.OldData) { $txtOld.Text = $envInfo.OldData }
    if ($envInfo.LogRoot) { $txtLogRoot.Text = $envInfo.LogRoot }
    $chkRename.Checked = [bool]$envInfo.UseRename
    $script:detectedDatadir = [string]$envInfo.Datadir

    Write-UiLog '==== 自动扫描结果 ===='
    foreach ($n in @($envInfo.Notes)) { Write-UiLog $n }
    if (-not $envInfo.MysqlBin) { Write-UiLog '未找到 MysqlBin，请手工填写' }
    if (-not $envInfo.DefaultsFile) { Write-UiLog '未找到 my.ini，请手工填写' }
    Write-UiLog '密码未自动填写（安全起见），请手工输入后点「1 诊断」'
}

function Invoke-AutoScan {
    Write-UiLog '正在扫描本机 MySQL 服务 / 安装路径 / my.ini …'
    [System.Windows.Forms.Application]::DoEvents()
    try {
        $envInfo = Find-MysqlEnvironment
        Apply-ScanResult $envInfo
        $lblStatus.Text = '扫描完成：请确认路径并填写密码'
    }
    catch {
        Write-UiLog "扫描失败: $_"
        [void][System.Windows.Forms.MessageBox]::Show("$_", '扫描失败')
    }
}

function Build-PhaseArgs([string]$Phase) {
    $iniPath = Resolve-GuiIniPath $txtIni.Text
    if ($iniPath -ne $txtIni.Text.Trim() -and $iniPath) {
        $txtIni.Text = $iniPath
        Write-UiLog "已自动补全 my.ini: $iniPath"
    }
    $list = [System.Collections.Generic.List[string]]::new()
    foreach ($a in @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $WorkerScript,
            '-Phase', $Phase,
            '-MysqlBin', $txtBin.Text.Trim(),
            '-DefaultsFile', $iniPath,
            '-ServiceName', $txtSvc.Text.Trim(),
            '-User', $txtUser.Text.Trim(),
            '-Password', $txtPwd.Text,
            '-Force'
        )) { $list.Add([string]$a) }

    if ($Phase -in @('Dump', 'Import', 'Rebuild', 'Verify')) {
        $list.Add('-DumpDir'); $list.Add($txtDump.Text.Trim())
    }
    if ($Phase -eq 'Dump') { $list.Add('-PerSchema') }
    if ($Phase -eq 'Rebuild') {
        $list.Add('-OldDataBackupDir'); $list.Add($txtOld.Text.Trim())
        $list.Add('-ConfirmRebuildToken'); $list.Add('REBUILD')
        if ($chkRename.Checked) { $list.Add('-RenameDatadirInsteadOfCopy') }
    }
    if ($Phase -eq 'MoveLogs') {
        $list.Add('-LogRoot'); $list.Add($txtLogRoot.Text.Trim())
    }
    return , $list.ToArray()
}

function Start-Phase {
    param(
        [string]$Phase,
        [string]$confirmTitle = '',
        [string]$confirmBody = '',
        [System.Windows.Forms.MessageBoxIcon]$icon = [System.Windows.Forms.MessageBoxIcon]::Question
    )
    if ($script:busy) { return }
    if ([string]::IsNullOrWhiteSpace($txtBin.Text) -or [string]::IsNullOrWhiteSpace($txtIni.Text) -or [string]::IsNullOrWhiteSpace($txtSvc.Text)) {
        [void][System.Windows.Forms.MessageBox]::Show('MysqlBin / my.ini / 服务名 为空，请先点「重新扫描」或手工填写。', '缺少路径')
        return
    }
    if (-not [string]::IsNullOrWhiteSpace($confirmTitle)) {
        $r = [System.Windows.Forms.MessageBox]::Show(
            $confirmBody, $confirmTitle,
            [System.Windows.Forms.MessageBoxButtons]::YesNo, $icon)
        if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    }
    $argArr = Build-PhaseArgs $Phase
    $argLine = ($argArr | ForEach-Object { Quote-Arg $_ }) -join ' '
    Set-UiBusy $true
    Write-UiLog ">>> $Phase"
    $powershell = (Get-Command powershell.exe).Source
    $outLog = Join-Path $env:TEMP ("mysql55_gui_{0}_out.txt" -f $Phase)
    $errLog = Join-Path $env:TEMP ("mysql55_gui_{0}_err.txt" -f $Phase)

    $script:pendingPhase = $Phase
    $script:pendingJob = Start-Job -ScriptBlock {
        param($exe, $arguments, $outLog, $errLog)
        $gbk = [System.Text.Encoding]::GetEncoding(936)
        $utf8Bom = New-Object System.Text.UTF8Encoding $true
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $exe
        $psi.Arguments = $arguments
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $psi.StandardOutputEncoding = $gbk
        $psi.StandardErrorEncoding = $gbk
        $p = New-Object System.Diagnostics.Process
        $p.StartInfo = $psi
        [void]$p.Start()
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()
        $p.WaitForExit()
        $outText = $outTask.Result
        $errText = $errTask.Result
        [System.IO.File]::WriteAllText($outLog, $outText, $utf8Bom)
        [System.IO.File]::WriteAllText($errLog, $errText, $utf8Bom)
        [pscustomobject]@{ Code = $p.ExitCode; OutLog = $outLog; ErrLog = $errLog }
    } -ArgumentList $powershell, $argLine, $outLog, $errLog

    if ($null -eq $script:pollTimer) {
        $script:pollTimer = New-Object System.Windows.Forms.Timer
        $script:pollTimer.Interval = 500
        $script:pollTimer.Add_Tick({
                $job = $script:pendingJob
                $ph = $script:pendingPhase
                if ($null -eq $job) { return }
                if ($job.State -eq 'Running') {
                    $lblStatus.Text = "运行中：$ph …"
                    return
                }
                $script:pollTimer.Stop()
                try {
                    $result = Receive-Job $job -ErrorAction Stop | Select-Object -Last 1
                    Remove-Job $job -Force
                    $script:pendingJob = $null
                    if ($result.OutLog -and (Test-Path -LiteralPath $result.OutLog)) {
                        Get-Content -LiteralPath $result.OutLog -Encoding UTF8 -ErrorAction SilentlyContinue | ForEach-Object {
                            if ($_) { Write-UiLog $_ }
                        }
                    }
                    if ($result.ErrLog -and (Test-Path -LiteralPath $result.ErrLog)) {
                        Get-Content -LiteralPath $result.ErrLog -Encoding UTF8 -ErrorAction SilentlyContinue | ForEach-Object {
                            if ($_) { Write-UiLog "[ERR] $_" }
                        }
                    }
                    Write-UiLog "<<< $ph exit=$($result.Code)"
                    Set-UiBusy $false
                    if ($result.Code -eq 0) {
                        [void][System.Windows.Forms.MessageBox]::Show("「$ph」完成", '完成')
                    }
                    else {
                        [void][System.Windows.Forms.MessageBox]::Show("「$ph」失败 exit=$($result.Code)，请看日志", '失败')
                    }
                }
                catch {
                    Write-UiLog "异常: $_"
                    Set-UiBusy $false
                    $script:pendingJob = $null
                    [void][System.Windows.Forms.MessageBox]::Show("$_", '异常')
                    Remove-Job $job -Force -ErrorAction SilentlyContinue
                }
            })
    }
    $script:pollTimer.Start()
}

$btnScan.Add_Click({ if (-not $script:busy) { Invoke-AutoScan } })

$btns['Diagnose'].Add_Click({ Start-Phase -Phase 'Diagnose' })
$btns['Dump'].Add_Click({
        Start-Phase -Phase 'Dump' -confirmTitle '确认导出' -confirmBody "导出到:`n$($txtDump.Text)`n`n服务保持运行。继续？"
    })
$btns['Rebuild'].Add_Click({
        if (-not (Test-GuiAdmin)) {
            [void][System.Windows.Forms.MessageBox]::Show('请用管理员重新打开本工具后再重建。', '权限不足')
            return
        }
        $iniCheck = Resolve-GuiIniPath $txtIni.Text
        if (-not (Test-Path -LiteralPath $iniCheck -PathType Leaf)) {
            [void][System.Windows.Forms.MessageBox]::Show("my.ini 不是有效文件:`n$iniCheck", '路径错误')
            return
        }
        $body = "危险：停 MySQL，将 datadir 改名/移到:`n$($txtOld.Text)`n`nmy.ini=`n$iniCheck`n`n若上次已改名到 OldData、中途失败，再点本按钮会自动续跑。`n请确认 Dump 已成功。继续？"
        $r = [System.Windows.Forms.MessageBox]::Show($body, '确认重建',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Warning)
        if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        $r2 = [System.Windows.Forms.MessageBox]::Show("服务名是 「$($txtSvc.Text)」 吗？", '二次确认',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Warning)
        if ($r2 -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        Start-Phase -Phase 'Rebuild'
    })
$btns['Import'].Add_Click({
        Start-Phase -Phase 'Import' -confirmTitle '确认导入' `
            -confirmBody "导入前脚本会检查 innodb_file_per_table 必须为 ON。`n若为 OFF 将直接失败。`n`n大库可能要很久。继续？"
    })
$btns['Verify'].Add_Click({ Start-Phase -Phase 'Verify' })
$btns['MoveLogs'].Add_Click({
        Start-Phase -Phase 'MoveLogs' -confirmTitle '确认迁日志' `
            -confirmBody "迁到:`n$($txtLogRoot.Text)`n`n日志盘已就绪？继续？" `
            -icon ([System.Windows.Forms.MessageBoxIcon]::Warning)
    })
$btns['DeleteOld'].Add_Click({
        if ($script:busy) { return }
        $path = $txtOld.Text.Trim()
        if (-not (Test-Path -LiteralPath $path)) {
            [void][System.Windows.Forms.MessageBox]::Show("不存在:`n$path", '提示')
            return
        }
        $r = [System.Windows.Forms.MessageBox]::Show("业务已正常？删除后不可恢复:`n$path", '删旧目录',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Warning)
        if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        $r2 = [System.Windows.Forms.MessageBox]::Show('最后确认：删除？', '再次确认',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Stop)
        if ($r2 -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        Set-UiBusy $true
        Write-UiLog "删除 $path ..."
        try {
            Remove-Item -LiteralPath $path -Recurse -Force
            Write-UiLog '删除完成，磁盘应已释放'
            [void][System.Windows.Forms.MessageBox]::Show('旧目录已删除', '完成')
        }
        catch {
            Write-UiLog "删除失败: $_"
            [void][System.Windows.Forms.MessageBox]::Show("$_", '失败')
        }
        finally { Set-UiBusy $false }
    })

Write-UiLog "脚本: $WorkerScript"
Write-UiLog $(if (Test-GuiAdmin) { '当前: 管理员' } else { '当前: 非管理员（请用 start-gui.bat 提权）' })
Write-UiLog '启动后自动扫描路径；一般只需填密码 → 1诊断 → 2导出 → 3重建 → 4导入 → 5校验 → 6删旧目录'

$form.Add_Shown({
        Invoke-AutoScan
        if ([string]::IsNullOrWhiteSpace($txtPwd.Text)) {
            $txtPwd.Focus()
        }
    })

[void]$form.ShowDialog()
