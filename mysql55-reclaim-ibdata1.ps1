<#
.SYNOPSIS
  MySQL 5.5 ibdata1 回收 + 日志分盘（半自动，分阶段确认）

.DESCRIPTION
  在目标机运行。ibdata1 无法原地缩小，必须 Dump -> Rebuild -> Import。
  阶段：Diagnose | Dump | Rebuild | Import | MoveLogs | Verify

.EXAMPLE
  .\mysql55-reclaim-ibdata1.ps1 -Phase Diagnose -MysqlBin "C:\Program Files\MySQL\MySQL Server 5.5\bin" -DefaultsFile "C:\ProgramData\MySQL\MySQL Server 5.5\my.ini" -ServiceName MySQL55

.EXAMPLE
  .\mysql55-reclaim-ibdata1.ps1 -Phase Dump -DumpDir "E:\mysql_dump" -User root -Password "***"
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Diagnose', 'Dump', 'Rebuild', 'Import', 'MoveLogs', 'Verify')]
    [string]$Phase,

    [string]$MysqlBin = 'C:\Program Files\MySQL\MySQL Server 5.5\bin',
    [string]$DefaultsFile = 'C:\ProgramData\MySQL\MySQL Server 5.5\my.ini',
    [string]$ServiceName = 'MySQL55',

    [string]$User = 'root',
    [string]$Password = '',
    [string]$HostName = '127.0.0.1',
    [int]$Port = 3306,

    # Dump / Import
    [string]$DumpDir = '',
    [switch]$PerSchema,                 # 按库拆分 dump（大库更稳）
    [string[]]$IncludeSchemas = @(),    # 空=除 information_schema/performance_schema 外全库
    [string[]]$ExcludeSchemas = @('information_schema', 'performance_schema'),
    [switch]$SkipMysqlSchema,           # 不导 mysql 系统库（一般不建议）

    # Rebuild
    [string]$OldDataBackupDir = '',     # 空则在 datadir 同级建 data_old_yyyyMMdd_HHmmss
    [switch]$RenameDatadirInsteadOfCopy, # 直接改名 datadir（更快，需有足够旁路空间或二次确认）

    # MoveLogs（阶段 C，日志盘已划好后）
    [string]$LogRoot = '',              # 例 L:\MySQL
    [string]$RedoDir = '',              # 默认 $LogRoot\Redo
    [string]$BinlogPrefix = '',         # 默认 $LogRoot\Binlog\mysql-bin
    [string]$ErrorLogPath = '',         # 默认 $LogRoot\Logs\error.log
    [string]$SlowLogPath = '',          # 默认 $LogRoot\Logs\slow.log
    [int]$ExpireLogsDays = 7,

    [switch]$Force,                    # 跳过 YES 确认（供 GUI 使用）
    [string]$ConfirmRebuildToken = ''  # GUI 二次确认：传 REBUILD 才允许非交互 Rebuild
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
# 尽量让中文日志在重定向/GUI 捕获时一致（控制台仍可能是系统代码页）
try {
    $OutputEncoding = [System.Text.Encoding]::GetEncoding(936)
    if ([Console]::OutputEncoding.CodePage -ne 936) {
        [Console]::OutputEncoding = [System.Text.Encoding]::GetEncoding(936)
    }
} catch { }

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
function Write-Step([string]$Message) {
    Write-Host ""
    Write-Host "==== $Message ====" -ForegroundColor Cyan
}

function Confirm-OrExit([string]$Prompt) {
    if ($Force) {
        Write-Host "[Force] $Prompt -> YES" -ForegroundColor Yellow
        return
    }
    $ans = Read-Host "$Prompt 输入 YES 继续，其它键退出"
    if (("" + $ans).Trim().ToUpperInvariant() -ne 'YES') {
        throw "用户取消：$Prompt"
    }
}

function Test-IsAdministrator {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Assert-Administrator([string]$Why = '控制 Windows 服务 / 改 datadir') {
    if (Test-IsAdministrator) { return }
    throw ("需要管理员权限（{0}）。请右键 start-gui.bat → 以管理员身份运行，或用提升后的 PowerShell。" -f $Why)
}

function Resolve-DefaultsFilePath([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw "请指定 -DefaultsFile 为 my.ini 的完整文件路径"
    }
    $p = $Path.Trim().TrimEnd('\', '/')
    if (Test-Path -LiteralPath $p -PathType Container) {
        $candidate = Join-Path $p 'my.ini'
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            Write-Host "注意: DefaultsFile 填的是目录，已自动改为文件: $candidate" -ForegroundColor Yellow
            return (Get-Item -LiteralPath $candidate).FullName
        }
        throw "DefaultsFile 是目录且其中找不到 my.ini: $p （请填 ...\my.ini 文件路径，不要只填文件夹）"
    }
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) {
        throw "找不到 my.ini 文件: $p"
    }
    $item = Get-Item -LiteralPath $p
    if ($item.PSIsContainer) {
        throw "DefaultsFile 不能是目录: $p"
    }
    return $item.FullName
}

function Get-MysqlExe([string]$Name) {
    $p = Join-Path $MysqlBin $Name
    if (-not (Test-Path -LiteralPath $p)) {
        throw "找不到 $p ，请用 -MysqlBin 指定 bin 目录"
    }
    return $p
}

function Get-MysqlAuthArgs {
    $args = @("-h$HostName", "-P$Port", "-u$User")
    if ($Password -ne '') {
        $args += "-p$Password"
    }
    return $args
}

function Invoke-MysqlQuery {
    param(
        [Parameter(Mandatory = $true)][string]$Sql,
        [switch]$Raw
    )
    $mysql = Get-MysqlExe 'mysql.exe'
    $auth = Get-MysqlAuthArgs
    $allArgs = @()
    $allArgs += $auth
    $allArgs += @('--batch', '--raw', '--skip-column-names', '-e', $Sql)
    $out = & $mysql @allArgs 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "mysql 查询失败 (exit=$LASTEXITCODE): $out"
    }
    if ($Raw) { return ($out | Out-String) }
    return @($out | Where-Object { $_ -ne $null -and "$_".Trim() -ne '' })
}

function Read-IniLines([string]$Path) {
    # 统一 \r\n / \r / \n，避免记事本/粘贴产生的 CR-only 把多行粘成一行
    $raw = [System.IO.File]::ReadAllText($Path)
    $raw = $raw -replace "`r`n", "`n" -replace "`r", "`n"
    return @($raw -split "`n")
}

function Write-IniLines([string]$Path, [System.Collections.Generic.List[string]]$Lines) {
    # ANSI + CRLF：MySQL 5.5 Windows 最稳；避免 Set-Content 编码/换行不一致
    $text = ($Lines -join "`r`n") + "`r`n"
    [System.IO.File]::WriteAllText($Path, $text, [System.Text.Encoding]::Default)
}

function Test-IniLineCorrupted([string]$Trimmed) {
    # 典型损坏：innodb_file_per_table=10.0ptions *** 或与 datadir 粘在一起
    if ($Trimmed -match 'innodb_file_per_table' -and $Trimmed -notmatch '^\s*innodb_file_per_table\s*=\s*[01]\s*$') {
        return $true
    }
    if ($Trimmed -match 'datadir' -and $Trimmed -match 'innodb_file') {
        return $true
    }
    return $false
}

function Get-IniValue {
    param([string]$Path, [string]$Key)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $lines = Read-IniLines $Path
    foreach ($line in $lines) {
        $t = $line.Trim()
        if ($t -match '^\s*[#;]') { continue }
        if (Test-IniLineCorrupted $t) { continue }
        if ($t -match ("^\s*{0}\s*=\s*(.+)\s*$" -f [regex]::Escape($Key))) {
            return $Matches[1].Trim().Trim('"')
        }
    }
    return $null
}

function Set-IniKey {
    param(
        [string]$Path,
        [string]$Key,
        [string]$Value,
        [string]$Section = 'mysqld'
    )
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "找不到 my.ini 文件: $Path （必须是文件，不能是目录）"
    }
    $item = Get-Item -LiteralPath $Path
    if ($item.PSIsContainer) {
        throw "拒绝写入：路径是目录而不是 my.ini 文件: $Path"
    }

    $bak = "$Path.bak_$(Get-Date -Format 'yyyyMMdd_HHmmss')"
    Copy-Item -LiteralPath $Path -Destination $bak -Force
    Write-Host "已备份 my.ini -> $bak"

    $lines = Read-IniLines $Path
    $out = New-Object System.Collections.Generic.List[string]
    $inSection = $false
    $sectionFound = $false
    $keyWritten = $false
    $sectionHeader = "[{0}]" -f $Section
    $dropped = 0

    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        $trim = $line.Trim()

        if (Test-IniLineCorrupted $trim) {
            Write-Host "丢弃损坏的 ini 行: $trim" -ForegroundColor Yellow
            $dropped++
            continue
        }

        if ($trim -match '^\[(.+)\]$') {
            if ($inSection -and -not $keyWritten) {
                $out.Add("$Key=$Value")
                $keyWritten = $true
            }
            $inSection = ($trim -eq $sectionHeader)
            if ($inSection) { $sectionFound = $true }
            $out.Add($line)
            continue
        }

        if ($inSection -and $trim -match ("^\s*{0}\s*=" -f [regex]::Escape($Key))) {
            $out.Add("$Key=$Value")
            $keyWritten = $true
            continue
        }
        $out.Add($line)
    }

    if ($inSection -and -not $keyWritten) {
        $out.Add("$Key=$Value")
        $keyWritten = $true
    }

    if (-not $sectionFound) {
        $out.Add('')
        $out.Add($sectionHeader)
        $out.Add("$Key=$Value")
    }

    Write-IniLines -Path $Path -Lines $out
    $verify = Get-IniValue -Path $Path -Key $Key
    if ("$verify" -ne "$Value") {
        throw "写入 my.ini 后校验失败: 期望 $Key=$Value ，实际=$verify 。文件: $Path"
    }
    Write-Host "已设置 [$Section] $Key=$Value（ANSI+CRLF 写入）"
    if ($dropped -gt 0) {
        Write-Host "已清理 $dropped 行损坏配置" -ForegroundColor Yellow
    }
}

function Get-MysqlVariableValue([string]$Name) {
    $rows = Invoke-MysqlQuery "SHOW VARIABLES LIKE '$Name'"
    foreach ($r in $rows) {
        $parts = "$r" -split "`t"
        if ($parts.Count -ge 2) { return $parts[1].Trim() }
    }
    return $null
}

function Assert-FilePerTableOn([string]$When) {
    $v = Get-MysqlVariableValue 'innodb_file_per_table'
    if ($v -and ($v.ToUpperInvariant() -in @('ON', '1', 'TRUE'))) {
        Write-Host "校验通过: innodb_file_per_table=$v ($When)" -ForegroundColor Green
        return
    }
    throw ("innodb_file_per_table 当前为 '{0}'（需要 ON）。{1} 已中止，否则数据会再次写入共享 ibdata1。请确认 DefaultsFile 指向正在使用的 my.ini，且其中有单独一行 innodb_file_per_table=1，然后 Restart-Service。" -f $v, $When)
}

function Stop-MysqlServiceSafe {
    Assert-Administrator '停止/启动 MySQL 服务'
    Write-Step "停止服务 $ServiceName"
    try {
        Stop-Service -Name $ServiceName -Force -ErrorAction Stop
    }
    catch {
        throw ("无法停止服务 {0}: {1}`n常见原因: 未以管理员运行。" -f $ServiceName, $_)
    }
    Start-Sleep -Seconds 3
    $svc = Get-Service -Name $ServiceName
    if ($svc.Status -ne 'Stopped') {
        throw "服务未能停止，当前状态=$($svc.Status)"
    }
}

function Start-MysqlServiceSafe {
    Assert-Administrator '停止/启动 MySQL 服务'
    Write-Step "启动服务 $ServiceName"
    try {
        Start-Service -Name $ServiceName -ErrorAction Stop
    }
    catch {
        throw ("无法启动服务 {0}: {1}`n请查看 error log / my.ini（尤其 datadir、换行是否损坏）。" -f $ServiceName, $_)
    }
    Start-Sleep -Seconds 5
    $svc = Get-Service -Name $ServiceName
    if ($svc.Status -ne 'Running') {
        throw "服务启动失败，当前状态=$($svc.Status)。请查看 error log。"
    }
}

function Ensure-Dir([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
}

function Get-DatadirFromServer {
    $rows = Invoke-MysqlQuery "SHOW VARIABLES LIKE 'datadir'"
    # batch 无列名时可能是 "datadir\tC:\..."
    foreach ($r in $rows) {
        $parts = "$r" -split "`t"
        if ($parts.Count -ge 2) { return $parts[1].TrimEnd('\', '/') }
        if ("$r" -match 'datadir') { continue }
        return "$r".TrimEnd('\', '/')
    }
    $fromIni = Get-IniValue -Path $DefaultsFile -Key 'datadir'
    if ($fromIni) { return $fromIni.TrimEnd('\', '/') }
    throw "无法取得 datadir"
}

function Test-DumpCompleted([string]$File) {
    if (-not (Test-Path -LiteralPath $File)) { return $false }
    $item = Get-Item -LiteralPath $File
    if ($item.Length -lt 64) { return $false }
    # 读末尾几 KB（必须用 Int64：大 dump 超过 Int32.MaxValue）
    $fs = [System.IO.File]::Open($File, 'Open', 'Read', 'ReadWrite')
    try {
        $tail = [Math]::Min([int64]4096, [int64]$fs.Length)
        $fs.Seek(-$tail, 'End') | Out-Null
        $buf = New-Object byte[] $tail
        [void]$fs.Read($buf, 0, $tail)
        $text = [System.Text.Encoding]::ASCII.GetString($buf)
        return ($text -match 'Dump completed on')
    }
    finally {
        $fs.Close()
    }
}

function Find-CompletedSchemaDump([string]$Dir, [string]$Schema) {
    $pattern = '{0}_*.sql' -f $Schema
    $candidates = @(Get-ChildItem -LiteralPath $Dir -Filter $pattern -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending)
    foreach ($c in $candidates) {
        if (Test-DumpCompleted $c.FullName) { return $c.FullName }
    }
    return $null
}

function Get-SchemaList {
    $sql = @"
SELECT schema_name FROM information_schema.schemata
ORDER BY schema_name
"@
    $all = Invoke-MysqlQuery $sql
    $list = @()
    foreach ($s in $all) {
        $name = "$s".Trim()
        if ($ExcludeSchemas -contains $name) { continue }
        if ($SkipMysqlSchema -and $name -eq 'mysql') { continue }
        if ($IncludeSchemas.Count -gt 0 -and -not ($IncludeSchemas -contains $name)) { continue }
        $list += $name
    }
    return $list
}

function Format-GB([long]$Bytes) {
    return ('{0:N2} GB' -f ($Bytes / 1GB))
}

# -----------------------------------------------------------------------------
# Phase: Diagnose
# -----------------------------------------------------------------------------
function Invoke-PhaseDiagnose {
    Write-Step "Diagnose"
    if (Test-IsAdministrator) {
        Write-Host "管理员权限 : 是" -ForegroundColor Green
    }
    else {
        Write-Host "管理员权限 : 否（诊断可继续；Rebuild/Import/删旧目录必须用管理员）" -ForegroundColor Yellow
    }

    $mysql = Get-MysqlExe 'mysql.exe'
    $dump = Get-MysqlExe 'mysqldump.exe'
    Write-Host "mysql.exe     : $mysql"
    Write-Host "mysqldump.exe : $dump"
    Write-Host "defaults-file : $DefaultsFile"
    Write-Host "service       : $ServiceName"

    $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($svc) {
        Write-Host "service status: $($svc.Status)"
    }
    else {
        Write-Host "警告: 找不到服务 $ServiceName" -ForegroundColor Yellow
    }

    $ver = Invoke-MysqlQuery "SELECT VERSION()"
    Write-Host "VERSION       : $($ver -join ' ')"

    $vars = @(
        'datadir',
        'innodb_file_per_table',
        'innodb_data_file_path',
        'innodb_log_group_home_dir',
        'log_error',
        'log_bin',
        'basedir',
        'version'
    )
    foreach ($v in $vars) {
        $rows = Invoke-MysqlQuery "SHOW VARIABLES LIKE '$v'"
        Write-Host ($rows -join ' | ')
    }

    Write-Step "各库大致占用 (data_length+index_length)"
    $sizeSql = @"
SELECT table_schema,
       ROUND(SUM(data_length+index_length)/1024/1024/1024, 2) AS gb
FROM information_schema.tables
GROUP BY table_schema
ORDER BY gb DESC
"@
    $mysqlExe = Get-MysqlExe 'mysql.exe'
    $auth = Get-MysqlAuthArgs
    & $mysqlExe @auth -e $sizeSql

    $logicalRows = Invoke-MysqlQuery @"
SELECT IFNULL(ROUND(SUM(data_length+index_length)/1024/1024/1024, 2), 0)
FROM information_schema.tables
WHERE table_schema NOT IN ('information_schema','performance_schema')
"@
    $logicalGb = 0.0
    if ($logicalRows.Count -gt 0) {
        [void][double]::TryParse(("$($logicalRows[0])".Trim()), [ref]$logicalGb)
    }
    Write-Host ("有效数据合计约 {0:N2} GB（information_schema）" -f $logicalGb)

    $datadir = Get-DatadirFromServer
    Write-Host ""
    Write-Host "datadir = $datadir"
    $ib = Join-Path $datadir 'ibdata1'
    $ibLen = [int64]0
    if (Test-Path -LiteralPath $ib) {
        $ibLen = (Get-Item -LiteralPath $ib).Length
        Write-Host ("ibdata1 size = {0} ({1} bytes)" -f (Format-GB $ibLen), $ibLen) -ForegroundColor Yellow
    }
    else {
        Write-Host "未找到 ibdata1（路径是否正确？）" -ForegroundColor Yellow
    }

    Get-ChildItem -LiteralPath $datadir -Filter 'ib_logfile*' -ErrorAction SilentlyContinue |
        ForEach-Object { Write-Host ("{0} = {1}" -f $_.Name, (Format-GB $_.Length)) }

    Write-Host ""
    Write-Host "磁盘空闲:" -ForegroundColor Cyan
    Get-PSDrive -PSProvider FileSystem | ForEach-Object {
        if ($null -ne $_.Free) {
            Write-Host ("  {0}: Free={1}  Used={2}" -f $_.Name, (Format-GB $_.Free), (Format-GB $_.Used))
        }
    }

    $dataRoot = [System.IO.Path]::GetPathRoot($datadir)
    $dataDrive = Get-PSDrive -Name $dataRoot.TrimEnd('\').TrimEnd(':') -ErrorAction SilentlyContinue
    if ($dataDrive -and $null -ne $dataDrive.Free) {
        $needBytes = [int64]([Math]::Max($logicalGb, 1) * 1.3 * 1GB)
        if ($dataDrive.Free -lt $needBytes) {
            Write-Host ("警告: datadir 所在盘 {0} 空闲 {1}，导入约需 >{2:N0} GB。DumpDir 请放到其它盘；同盘改名后导入前可能仍需先腾空间或接受偏紧。" -f `
                $dataRoot, (Format-GB $dataDrive.Free), ($logicalGb * 1.3)) -ForegroundColor Yellow
        }
    }

    Write-Host ""
    if ($logicalGb -gt 200) {
        Write-Host "下一步: 有效数据仍约 $logicalGb GB，建议先手工删历史到 100-200GB，再 -Phase Dump（DumpDir 放空闲盘，勿与将满的 datadir 盘挤在一起）" -ForegroundColor Green
    }
    else {
        Write-Host "下一步: 有效数据约 $logicalGb GB，可直接 -Phase Dump（DumpDir 建议放空闲较大的盘，如 C:；勿放几乎满的 datadir 盘）" -ForegroundColor Green
    }
    if ($ibLen -gt 50GB -and $logicalGb -lt ($ibLen / 1GB * 0.5)) {
        Write-Host "说明: ibdata1 远大于有效数据，属正常膨胀；删表不会缩小文件，必须 Dump→Rebuild→Import。" -ForegroundColor Cyan
    }
}

# -----------------------------------------------------------------------------
# Phase: Dump
# -----------------------------------------------------------------------------
function Invoke-PhaseDump {
    Write-Step "Dump"
    if ([string]::IsNullOrWhiteSpace($DumpDir)) {
        throw "请指定 -DumpDir（建议放在非 datadir 盘，且空闲 > 预计 dump*1.2）"
    }
    Ensure-Dir $DumpDir
    Confirm-OrExit "即将导出数据库到 $DumpDir （服务保持运行）"

    $schemas = Get-SchemaList
    if ($schemas.Count -eq 0) { throw "没有可导出的 schema" }
    Write-Host "将导出库: $($schemas -join ', ')"

    $mysqldump = Get-MysqlExe 'mysqldump.exe'
    $auth = Get-MysqlAuthArgs
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $manifest = Join-Path $DumpDir "manifest_$stamp.txt"
    $logFile = Join-Path $DumpDir "dump_$stamp.log"

    $common = @(
        "--default-character-set=utf8",
        "--single-transaction",
        "--routines",
        "--triggers",
        "--events",
        "--hex-blob",
        "--max_allowed_packet=512M"
    )
    # 5.5 有 binlog 时可选；失败则忽略
    # --master-data=2 需要 RELOAD 权限；用注释形式写入

    $files = @()
    if (Test-Path -LiteralPath $manifest) { Remove-Item -LiteralPath $manifest -Force }
    if ($PerSchema) {
        foreach ($db in $schemas) {
            $existing = Find-CompletedSchemaDump -Dir $DumpDir -Schema $db
            if ($existing) {
                Write-Host "跳过 $db （已有完整 dump）-> $existing" -ForegroundColor Yellow
                $files += $existing
                Add-Content -LiteralPath $manifest -Value $existing
                Write-Host ("  REUSE size={0}" -f (Format-GB (Get-Item $existing).Length))
                continue
            }

            $outFile = Join-Path $DumpDir ("{0}_{1}.sql" -f $db, $stamp)
            Write-Host "Dumping $db -> $outFile ..."
            $dumpArgs = @()
            $dumpArgs += $auth
            $dumpArgs += $common
            $dumpArgs += @('--databases', $db)
            $errFile = Join-Path $DumpDir ("{0}_{1}.err" -f $db, $stamp)
            $p = Start-Process -FilePath $mysqldump -ArgumentList $dumpArgs -RedirectStandardOutput $outFile -RedirectStandardError $errFile -NoNewWindow -PassThru -Wait
            if ($p.ExitCode -ne 0) {
                throw "mysqldump $db 失败 exit=$($p.ExitCode)，见 $errFile"
            }
            if (-not (Test-DumpCompleted $outFile)) {
                throw "dump 未正常结束（缺 Dump completed）: $outFile"
            }
            $files += $outFile
            Add-Content -LiteralPath $manifest -Value $outFile
            Write-Host ("  OK size={0}" -f (Format-GB (Get-Item $outFile).Length))
        }
    }
    else {
        $outFile = Join-Path $DumpDir "all_databases_$stamp.sql"
        Write-Host "Dumping ALL selected -> $outFile ..."
        $dumpArgs = @()
        $dumpArgs += $auth
        $dumpArgs += $common
        $dumpArgs += '--databases'
        $dumpArgs += $schemas
        $errFile = Join-Path $DumpDir "all_$stamp.err"
        $p = Start-Process -FilePath $mysqldump -ArgumentList $dumpArgs -RedirectStandardOutput $outFile -RedirectStandardError $errFile -NoNewWindow -PassThru -Wait
        if ($p.ExitCode -ne 0) {
            throw "mysqldump 失败 exit=$($p.ExitCode)，见 $errFile"
        }
        if (-not (Test-DumpCompleted $outFile)) {
            throw "dump 未正常结束（缺 Dump completed）: $outFile"
        }
        $files += $outFile
        Set-Content -LiteralPath $manifest -Value $outFile
        Write-Host ("  OK size={0}" -f (Format-GB (Get-Item $outFile).Length))
    }

    @"
stamp=$stamp
service=$ServiceName
defaults=$DefaultsFile
files:
$($files -join "`n")
"@ | Set-Content -LiteralPath $logFile -Encoding UTF8

    # 方便 Import 找最新
    $latest = Join-Path $DumpDir 'LATEST_MANIFEST.txt'
    Copy-Item -LiteralPath $manifest -Destination $latest -Force

    Write-Host ""
    Write-Host "Dump 完成。manifest: $manifest" -ForegroundColor Green
    Write-Host "下一步: 进入停机窗口后执行 -Phase Rebuild -DumpDir `"$DumpDir`" -OldDataBackupDir <另一盘路径>" -ForegroundColor Green
}

# -----------------------------------------------------------------------------
# Phase: Rebuild
# -----------------------------------------------------------------------------
function Invoke-PhaseRebuild {
    Write-Step "Rebuild（危险：将移走/重建 datadir 中的 InnoDB 系统表空间）"
    Assert-Administrator 'Rebuild 需停服务并改名 datadir'
    if ([string]::IsNullOrWhiteSpace($DumpDir)) {
        throw "Rebuild 前必须指定 -DumpDir，并确认 dump 已成功"
    }
    $latest = Join-Path $DumpDir 'LATEST_MANIFEST.txt'
    if (-not (Test-Path -LiteralPath $latest)) {
        throw "找不到 $latest ，请先成功执行 Dump"
    }
    foreach ($f in @(Get-Content -LiteralPath $latest)) {
        if ($f -and (Test-Path -LiteralPath $f) -and "$f".EndsWith('.sql')) {
            if (-not (Test-DumpCompleted $f)) {
                throw "dump 校验失败: $f"
            }
        }
    }
    Write-Host "已检测到 dump manifest: $latest"

    # 尽量从仍在跑的实例读 datadir；若已停则从 ini
    $datadir = $null
    try {
        $datadir = Get-DatadirFromServer
    }
    catch {
        $datadir = Get-IniValue -Path $DefaultsFile -Key 'datadir'
    }
    if (-not $datadir) { throw "无法确定 datadir" }
    $datadir = $datadir.TrimEnd('\', '/')
    Write-Host "datadir = $datadir"

    if ([string]::IsNullOrWhiteSpace($OldDataBackupDir)) {
        $parent = Split-Path -Parent $datadir
        $OldDataBackupDir = Join-Path $parent ("data_old_{0}" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
    }
    Write-Host "旧数据将保存到: $OldDataBackupDir"

    # ---- 断点续跑检测：上次已改名 data→data_old，但改 my.ini/启动失败 ----
    $resumeMidRebuild = $false
    $oldIb = Join-Path $OldDataBackupDir 'ibdata1'
    $newIb = Join-Path $datadir 'ibdata1'
    if (Test-Path -LiteralPath $OldDataBackupDir) {
        if (-not (Test-Path -LiteralPath $oldIb)) {
            throw "备份目标已存在但不是有效旧 datadir（无 ibdata1）: $OldDataBackupDir"
        }
        if ((Test-Path -LiteralPath $newIb) -and ((Get-Item -LiteralPath $newIb).Length -gt 1MB)) {
            throw @"
备份目标已存在，且当前 datadir 已有 ibdata1（可能上次 Rebuild 已成功）。
- 若服务已能启动：不要再点重建，直接 -Phase Import
- 若要整轮重做：换一个 -OldDataBackupDir 名称（例如 data_old2）
当前 OldDataBackupDir=$OldDataBackupDir
"@
        }
        $resumeMidRebuild = $true
        Write-Host "检测到未完成的 Rebuild：已存在 $OldDataBackupDir，新 datadir 尚无可用 ibdata1。" -ForegroundColor Yellow
        Write-Host "将续跑：更新 my.ini → 拷回 mysql 系统库 → 启动服务（跳过再次改名）。" -ForegroundColor Yellow
    }

    Write-Host ""
    Write-Host "警告: 本阶段会停止 MySQL，移走整个数据目录内容/目录，并生成新的空 ibdata1。" -ForegroundColor Red
    Write-Host "务必确认: 1) dump 完整  2) OldDataBackupDir 所在盘空间足够  3) 已安排停机" -ForegroundColor Red
    Write-Host "DefaultsFile 必须是 my.ini 文件路径（不要只填到文件夹）。当前: $DefaultsFile" -ForegroundColor Yellow
    if ($Force -and $ConfirmRebuildToken -eq 'REBUILD') {
        Write-Host "[Force] Rebuild 已由 GUI/令牌确认 (service=$ServiceName)" -ForegroundColor Yellow
    }
    else {
        $ans1 = Read-Host "第一次确认：输入 REBUILD 继续"
        if ($ans1 -ne 'REBUILD') { throw "用户取消 Rebuild" }
        $ans2 = Read-Host "第二次确认：输入 $ServiceName 的服务名以继续"
        if ($ans2 -ne $ServiceName) { throw "服务名确认失败，已取消" }
    }

    Stop-MysqlServiceSafe

    if (-not $resumeMidRebuild) {
        Write-Step "备份/移走旧 datadir"
        Ensure-Dir (Split-Path -Parent $OldDataBackupDir)

        $dataParent = Split-Path -Parent $datadir
        $backupParent = Split-Path -Parent $OldDataBackupDir
        $sameParent = ([string]::Compare([IO.Path]::GetFullPath($dataParent), [IO.Path]::GetFullPath($backupParent), $true) -eq 0)

        if ($RenameDatadirInsteadOfCopy) {
            if (-not $sameParent) {
                throw "-RenameDatadirInsteadOfCopy 要求 OldDataBackupDir 与 datadir 在同一父目录（同盘改名）。跨盘请去掉该开关，改用 Move 文件模式。"
            }
            if (-not (Test-Path -LiteralPath $datadir)) {
                throw "datadir 不存在，无法改名: $datadir"
            }
            $leaf = Split-Path -Leaf $OldDataBackupDir
            Write-Host "同目录改名: $datadir -> $leaf"
            Rename-Item -LiteralPath $datadir -NewName $leaf
            Ensure-Dir $datadir
            Write-Host "已改名旧 datadir -> $OldDataBackupDir，并新建空 datadir"
        }
        else {
            Ensure-Dir $OldDataBackupDir
            Write-Host "正在把 datadir 内文件 Move 到备份目录（同盘快；跨盘会实际复制+删除，较久）..."
            Get-ChildItem -LiteralPath $datadir -Force | ForEach-Object {
                $dst = Join-Path $OldDataBackupDir $_.Name
                Write-Host "Move $($_.Name) ..."
                Move-Item -LiteralPath $_.FullName -Destination $dst -Force
            }
            Write-Host "datadir 已清空，旧文件在 $OldDataBackupDir"
        }
    }
    else {
        Ensure-Dir $datadir
        Write-Host "续跑: 跳过移走 datadir（已在 $OldDataBackupDir）"
    }

    Write-Step "更新 my.ini（innodb_file_per_table / data_file_path）"
    Set-IniKey -Path $DefaultsFile -Key 'innodb_file_per_table' -Value '1'
    $dfp = Get-IniValue -Path $DefaultsFile -Key 'innodb_data_file_path'
    if (-not $dfp) {
        Set-IniKey -Path $DefaultsFile -Key 'innodb_data_file_path' -Value 'ibdata1:10M:autoextend'
    }
    else {
        Write-Host "保留现有 innodb_data_file_path=$dfp （如需改成 ibdata1:10M:autoextend 请手工改）"
    }

    # 空 datadir 需要最基本的 mysql 系统库才能启动
    $oldMysql = Join-Path $OldDataBackupDir 'mysql'
    $newMysql = Join-Path $datadir 'mysql'
    if (Test-Path -LiteralPath $oldMysql) {
        Write-Host "从旧备份拷回 mysql 系统库目录（MyISAM 文件，便于启动）..."
        Copy-Item -LiteralPath $oldMysql -Destination $newMysql -Recurse -Force
        Get-ChildItem -LiteralPath $newMysql -Filter '*.ibd' -ErrorAction SilentlyContinue | Remove-Item -Force
    }
    else {
        Write-Host "警告: 旧备份无 mysql 目录，启动可能失败。可改用 mysql_install_db 或重装初始化。" -ForegroundColor Yellow
    }

    try {
        Start-MysqlServiceSafe
    }
    catch {
        throw ("$_`n旧数据仍在: $OldDataBackupDir 。修好 my.ini 后可再次执行 Rebuild（会自动续跑）。")
    }

    $ib = Join-Path $datadir 'ibdata1'
    if (Test-Path -LiteralPath $ib) {
        Write-Host ("新 ibdata1 = {0}" -f (Format-GB (Get-Item $ib).Length)) -ForegroundColor Green
    }

    try {
        Assert-FilePerTableOn 'Rebuild 启动后'
    }
    catch {
        throw ("$_`n服务已启动但 file_per_table 未生效，请勿 Import。检查 DefaultsFile 是否为服务 --defaults-file 指向的同一个 my.ini。")
    }

    $rollback = Join-Path $DumpDir 'ROLLBACK.txt'
    @"
Rebuild at $(Get-Date -Format o)
Service=$ServiceName
Datadir=$datadir
OldDataBackupDir=$OldDataBackupDir
DefaultsFile=$DefaultsFile
ResumeMidRebuild=$resumeMidRebuild

回滚步骤（导入失败且需回到旧库）:
1. Stop-Service $ServiceName
2. 将当前 datadir 改名 data_failed_*
3. 将 OldDataBackupDir 移回/改名为原 datadir
4. 如改过 my.ini，从 .bak_* 恢复
5. Start-Service $ServiceName
"@ | Set-Content -LiteralPath $rollback -Encoding UTF8

    Write-Host ""
    Write-Host "Rebuild 完成（innodb_file_per_table=ON）。下一步: -Phase Import -DumpDir `"$DumpDir`"" -ForegroundColor Green
    Write-Host "回滚说明: $rollback"
}

# -----------------------------------------------------------------------------
# Phase: Import
# -----------------------------------------------------------------------------
function Invoke-PhaseImport {
    Write-Step "Import"
    if ([string]::IsNullOrWhiteSpace($DumpDir)) {
        throw "请指定 -DumpDir"
    }

    $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if (-not $svc -or $svc.Status -ne 'Running') {
        throw "MySQL 服务未运行，请先完成 Rebuild 并启动服务后再 Import"
    }

    # 硬门槛：OFF 时导入会再次撑大共享 ibdata1
    Assert-FilePerTableOn 'Import 开始前'

    Confirm-OrExit "即将把 dump 导入当前空/新实例（请确认 Rebuild 已成功且 file_per_table=ON）"

    $latest = Join-Path $DumpDir 'LATEST_MANIFEST.txt'
    $files = @()
    if (Test-Path -LiteralPath $latest) {
        foreach ($line in Get-Content -LiteralPath $latest) {
            $t = "$line".Trim()
            if ($t -and (Test-Path -LiteralPath $t) -and $t.EndsWith('.sql')) {
                $files += $t
            }
        }
    }
    if ($files.Count -eq 0) {
        $files = @(Get-ChildItem -LiteralPath $DumpDir -Filter '*.sql' | Sort-Object Name | Select-Object -ExpandProperty FullName)
    }
    if ($files.Count -eq 0) { throw "DumpDir 中没有 .sql 文件" }

    $mysql = Get-MysqlExe 'mysql.exe'
    $auth = Get-MysqlAuthArgs
    $importLog = Join-Path $DumpDir ("import_{0}.log" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))

    foreach ($f in $files) {
        Write-Host "Importing $f ..."
        $errFile = "$f.import.err"
        $outFile = "$f.import.out"
        $mysqlArgs = @()
        $mysqlArgs += $auth
        $mysqlArgs += @('--default-character-set=utf8', '--max_allowed_packet=512M')
        if (Test-Path -LiteralPath $errFile) { Remove-Item -LiteralPath $errFile -Force }
        if (Test-Path -LiteralPath $outFile) { Remove-Item -LiteralPath $outFile -Force }
        $p = Start-Process -FilePath $mysql -ArgumentList $mysqlArgs `
            -RedirectStandardInput $f `
            -RedirectStandardOutput $outFile `
            -RedirectStandardError $errFile `
            -NoNewWindow -PassThru -Wait
        if (Test-Path -LiteralPath $outFile) {
            Get-Content -LiteralPath $outFile -ErrorAction SilentlyContinue | Add-Content -LiteralPath $importLog
        }
        if ($p.ExitCode -ne 0) {
            throw "导入失败 $f exit=$($p.ExitCode) 见 $errFile"
        }
        if ((Test-Path $errFile) -and ((Get-Item $errFile).Length -gt 0)) {
            Write-Host "注意: 有 stderr 输出，请检查 $errFile" -ForegroundColor Yellow
        }
        Write-Host "  OK"
    }

    Write-Step "导入后快速校验"
    try {
        Assert-FilePerTableOn 'Import 结束后'
        & $mysql @auth -e "SELECT VERSION(); SHOW VARIABLES LIKE 'innodb_file_per_table'; SELECT table_schema, COUNT(*) tables FROM information_schema.tables GROUP BY table_schema;"

        $datadir = Get-DatadirFromServer
        $ibdTotal = 0
        Get-ChildItem -LiteralPath $datadir -Directory -ErrorAction SilentlyContinue | Where-Object {
            $_.Name -notin @('mysql', 'performance_schema')
        } | ForEach-Object {
            $n = @(Get-ChildItem -LiteralPath $_.FullName -Filter '*.ibd' -ErrorAction SilentlyContinue).Count
            $ibdTotal += $n
            Write-Host ("  {0}: {1} .ibd" -f $_.Name, $n)
        }
        if ($ibdTotal -eq 0) {
            Write-Host "警告: 未发现任何 .ibd。若业务表是 InnoDB，说明导入时可能仍进了共享 ibdata1，请立即核对 innodb_file_per_table 与 my.ini。" -ForegroundColor Red
        }
        else {
            Write-Host ("合计 {0} 个 .ibd（file_per_table 生效）" -f $ibdTotal) -ForegroundColor Green
        }

        $ib = Join-Path $datadir 'ibdata1'
        if (Test-Path -LiteralPath $ib) {
            Write-Host ("当前 ibdata1 = {0}" -f (Format-GB (Get-Item $ib).Length))
        }
    }
    catch {
        Write-Host "校验查询失败: $_" -ForegroundColor Yellow
    }

    Write-Host ""
    Write-Host "请人工核对: 表数量、抽查行数、应用连库。" -ForegroundColor Green
    Write-Host "确认无误后，再删除 OldDataBackupDir 以永久释放磁盘。" -ForegroundColor Yellow
    Write-Host "之后划出 100GB 日志盘，执行 -Phase MoveLogs -LogRoot L:\MySQL" -ForegroundColor Green
}

# -----------------------------------------------------------------------------
# Phase: MoveLogs
# -----------------------------------------------------------------------------
function Invoke-PhaseMoveLogs {
    Write-Step "MoveLogs（日志盘就绪后执行）"
    if ([string]::IsNullOrWhiteSpace($LogRoot)) {
        throw "请指定 -LogRoot，例如 L:\MySQL"
    }
    if ([string]::IsNullOrWhiteSpace($RedoDir)) { $RedoDir = Join-Path $LogRoot 'Redo' }
    if ([string]::IsNullOrWhiteSpace($BinlogPrefix)) { $BinlogPrefix = Join-Path $LogRoot 'Binlog\mysql-bin' }
    if ([string]::IsNullOrWhiteSpace($ErrorLogPath)) { $ErrorLogPath = Join-Path $LogRoot 'Logs\error.log' }
    if ([string]::IsNullOrWhiteSpace($SlowLogPath)) { $SlowLogPath = Join-Path $LogRoot 'Logs\slow.log' }

    Write-Host "RedoDir      = $RedoDir"
    Write-Host "BinlogPrefix = $BinlogPrefix"
    Write-Host "ErrorLog     = $ErrorLogPath"
    Write-Host "SlowLog      = $SlowLogPath"

    Confirm-OrExit "将停止 MySQL，修改 my.ini，并在日志盘创建目录（不拷贝旧 redo，让 5.5 重建）"
    Assert-Administrator 'MoveLogs 需停服务并改 my.ini'

    Ensure-Dir $RedoDir
    Ensure-Dir (Split-Path -Parent $BinlogPrefix)
    Ensure-Dir (Split-Path -Parent $ErrorLogPath)
    Ensure-Dir (Split-Path -Parent $SlowLogPath)

    Stop-MysqlServiceSafe

    # 删除 datadir 内旧 redo，避免仍指向旧路径
    $datadir = Get-IniValue -Path $DefaultsFile -Key 'datadir'
    if (-not $datadir) { throw "my.ini 无 datadir" }
    $datadir = $datadir.TrimEnd('\', '/')
    Get-ChildItem -LiteralPath $datadir -Filter 'ib_logfile*' -ErrorAction SilentlyContinue | ForEach-Object {
        Write-Host "删除旧 redo: $($_.FullName)"
        Remove-Item -LiteralPath $_.FullName -Force
    }

    function To-IniPath([string]$p) { return ($p -replace '\\', '/') }
    Set-IniKey -Path $DefaultsFile -Key 'innodb_log_group_home_dir' -Value (To-IniPath $RedoDir)
    Set-IniKey -Path $DefaultsFile -Key 'log-bin' -Value (To-IniPath $BinlogPrefix)
    Set-IniKey -Path $DefaultsFile -Key 'log-error' -Value (To-IniPath $ErrorLogPath)
    Set-IniKey -Path $DefaultsFile -Key 'slow_query_log_file' -Value (To-IniPath $SlowLogPath)
    Set-IniKey -Path $DefaultsFile -Key 'expire_logs_days' -Value "$ExpireLogsDays"

    Start-MysqlServiceSafe

    Write-Host "MoveLogs 完成。请确认日志盘上已生成 ib_logfile* / binlog / error.log" -ForegroundColor Green
    Write-Host "旧 datadir 下的 mysql-bin.* / *.err 可在确认后归档删除。" -ForegroundColor Yellow
}

# -----------------------------------------------------------------------------
# Phase: Verify
# -----------------------------------------------------------------------------
function Invoke-PhaseVerify {
    Write-Step "Verify"
    $datadir = Get-DatadirFromServer
    $ib = Join-Path $datadir 'ibdata1'
    if (Test-Path $ib) {
        Write-Host ("ibdata1 = {0}" -f (Format-GB (Get-Item $ib).Length))
    }
    $mysql = Get-MysqlExe 'mysql.exe'
    $auth = Get-MysqlAuthArgs
    & $mysql @auth -e @"
SHOW VARIABLES LIKE 'innodb_file_per_table';
SHOW VARIABLES LIKE 'innodb_log_group_home_dir';
SHOW VARIABLES LIKE 'log_bin';
SHOW VARIABLES LIKE 'log_error';
SHOW VARIABLES LIKE 'datadir';
SELECT table_schema, ROUND(SUM(data_length+index_length)/1024/1024/1024,2) gb
FROM information_schema.tables GROUP BY table_schema ORDER BY gb DESC;
"@
    Write-Host "抽查业务库是否生成独立 .ibd（file_per_table）..."
    $ibdTotal = 0
    Get-ChildItem -LiteralPath $datadir -Directory | Where-Object {
        $_.Name -notin @('mysql', 'performance_schema')
    } | ForEach-Object {
        $ibd = @(Get-ChildItem -LiteralPath $_.FullName -Filter '*.ibd' -ErrorAction SilentlyContinue).Count
        $ibdTotal += $ibd
        Write-Host ("  {0}: {1} .ibd files" -f $_.Name, $ibd)
    }
    $fpt = Get-MysqlVariableValue 'innodb_file_per_table'
    if ($fpt -and ($fpt.ToUpperInvariant() -in @('ON', '1', 'TRUE')) -and $ibdTotal -eq 0) {
        Write-Host "警告: 变量为 ON 但无 .ibd —— 现有表可能仍在共享 ibdata1（导入时曾为 OFF）。新建表会走 .ibd；旧表需再做一轮 Dump→Rebuild→Import 才能拆出。" -ForegroundColor Yellow
    }
}

# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------
Write-Host "MySQL55 ibdata1 reclaim / log split  Phase=$Phase" -ForegroundColor Cyan
Write-Host "时间: $(Get-Date -Format o)"

# 统一解析 my.ini：允许用户误填目录，自动补 \my.ini；拒绝把目录当文件读写
$DefaultsFile = Resolve-DefaultsFilePath $DefaultsFile
Write-Host "Resolved defaults-file: $DefaultsFile"

switch ($Phase) {
    'Diagnose' { Invoke-PhaseDiagnose }
    'Dump'     { Invoke-PhaseDump }
    'Rebuild'  { Invoke-PhaseRebuild }
    'Import'   { Invoke-PhaseImport }
    'MoveLogs' { Invoke-PhaseMoveLogs }
    'Verify'   { Invoke-PhaseVerify }
    default    { throw "未知 Phase" }
}

Write-Host ""
Write-Host "Phase $Phase 结束" -ForegroundColor Green
