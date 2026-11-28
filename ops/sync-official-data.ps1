#Requires -Version 5.1
<#
时光选彩 · 官方开奖数据同步（国内节点执行版）

为什么需要这个脚本：
    生产服务器（154.219.122.205）出口 IP 被中国福彩网（网宿 WAF）与中国体彩网（腾讯云 EO）
    按 IP 段拦截，容器内直接请求官网必然返回 403 / 567；GitHub Actions runner 属境外机房 IP，
    同样被拦。因此取数动作必须放在**国内出口 IP**的机器上执行，本脚本就是这台机器的执行入口：
    本地拉官方数据 → 生成 CSV → scp 到服务器 → 容器内 import_history.py 做幂等 upsert。

用法（在项目根目录或任意位置执行均可）：
    powershell.exe -File ops\sync-official-data.ps1                 # 正常同步（每彩种 2 页 60 期）
    powershell.exe -File ops\sync-official-data.ps1 -Pages 3        # 首次铺量
    powershell.exe -File ops\sync-official-data.ps1 -WhatIfFetch    # 只拉取、不推送不改库

计划任务（每天 22:05 自动跑，错过则开机后补跑）：
   见 docs/DATA-SYNC.md，或直接执行 ops/register-sync-task.ps1

退出码：
    0 = 同步成功且线上期号与官方一致
    1 = 失败（日志在 logs/data-sync/yyyy-MM-dd.log）
#>
[CmdletBinding()]
param(
    [int]$Pages = 2,
    [string]$SshHost = "aldus",
    [int]$Retries = 3,
    [int]$RetryDelaySeconds = 60,
    [switch]$WhatIfFetch
)

$ErrorActionPreference = "Stop"

# 让 ssh / scp / python 的 UTF-8 输出在本进程内正确解码。
# 计划任务环境下没有控制台，默认按 ANSI 代码页解码，会把中文输出写成乱码。
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }
# Python 子进程同样按 UTF-8 输出，与上面的控制台编码一致，否则中文日志会被写成乱码
$env:PYTHONIOENCODING = "utf-8"

$RepoRoot = Split-Path -Parent $PSScriptRoot
$Python = Join-Path $RepoRoot "backend\.venv\Scripts\python.exe"
$BackendDir = Join-Path $RepoRoot "backend"
$CsvPath = Join-Path $RepoRoot "data\history_sync.csv"
$SshExe = Join-Path $env:SystemRoot "System32\OpenSSH\ssh.exe"
$ScpExe = Join-Path $env:SystemRoot "System32\OpenSSH\scp.exe"
$RemoteDir = "/opt/shiguang/deploy/sync"
$RemoteCsv = "$RemoteDir/history_sync.csv"
$LogDir = Join-Path $RepoRoot "logs\data-sync"
$LogFile = Join-Path $LogDir ((Get-Date -Format "yyyy-MM-dd") + ".log")

New-Item -ItemType Directory -Force -Path $LogDir | Out-Null

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $line = "[{0}] [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message
    Write-Host $line
    Add-Content -LiteralPath $LogFile -Value $line -Encoding utf8
}

# 任何未捕获的终止错误都落到日志里再退出，避免计划任务里"静默失败只留一个 exit 1"
trap {
    Write-Log ("异常终止：{0} | {1}" -f $_.Exception.Message, $_.InvocationInfo.PositionMessage) "ERROR"
    exit 1
}

function Test-Prerequisite {
    if (-not (Test-Path -LiteralPath $Python)) {
        throw "找不到 Python 虚拟环境：$Python（先在 backend 目录创建 .venv 并 pip install -r requirements.txt）"
    }
    if (-not (Test-Path -LiteralPath $SshExe)) {
        throw "找不到 ssh：$SshExe"
    }
}

function Invoke-Remote {
    param([string]$Command)
    $raw = & $SshExe -o BatchMode=yes -o ConnectTimeout=15 $SshHost $Command 2>&1
    [pscustomobject]@{
        ExitCode = $LASTEXITCODE
        Output = ($raw -join "`n")
    }
}

function Get-CsvLatestIssues {
    param([string]$Path)
    $rows = Import-Csv -LiteralPath $Path
    $result = @{}
    foreach ($group in ($rows | Group-Object -Property game_code)) {
        # 以期号排序（同期号为定长字符串，字典序即时间序），避免依赖 CSV 行顺序
        $max = $group.Group | Sort-Object -Property issue | Select-Object -Last 1
        $result[$group.Name] = $max.issue
    }
    return $result
}

function Invoke-FetchOnce {
    Push-Location -LiteralPath $BackendDir
    try {
        $raw = & $Python "scripts\fetch_to_csv.py" "--pages" $Pages "--out" "..\data\history_sync.csv" 2>&1
        $rc = $LASTEXITCODE
    }
    finally {
        Pop-Location
    }
    ($raw | ForEach-Object { Write-Log "  $_" })
    return $rc
}

function Invoke-SyncOnce {
    Write-Log "① 拉取官方数据（每彩种 $Pages 页）"
    $rc = Invoke-FetchOnce
    if ($rc -ne 0) {
        Write-Log "拉取失败（exit $rc），本次不推送、不改库。" "ERROR"
        return $false
    }
    if (-not (Test-Path -LiteralPath $CsvPath)) {
        Write-Log "未生成 CSV：$CsvPath" "ERROR"
        return $false
    }

    if ($WhatIfFetch) {
        Write-Log "-WhatIfFetch 已指定，跳过上传与导入。CSV：$CsvPath" "WARN"
        return $true
    }

    Write-Log "② 上传 CSV 到服务器 $RemoteCsv"
    $r = Invoke-Remote "mkdir -p $RemoteDir"
    if ($r.ExitCode -ne 0) {
        Write-Log "远端创建目录失败：$($r.Output)" "ERROR"
        return $false
    }
    & $ScpExe -o BatchMode=yes -o ConnectTimeout=15 $CsvPath "${SshHost}:${RemoteCsv}" 2>&1 |
        ForEach-Object { if ($_ -and $_.ToString().Trim()) { Write-Log "  $_" } }
    if ($LASTEXITCODE -ne 0) {
        Write-Log "scp 上传失败（exit $LASTEXITCODE）" "ERROR"
        return $false
    }

    Write-Log "③ 容器内幂等导入"
    $script = @"
cd /opt/shiguang/deploy && docker cp sync/history_sync.csv shiguang-backend:/tmp/history_sync.csv && docker exec shiguang-backend python scripts/import_history.py --csv /tmp/history_sync.csv
"@
    $r = Invoke-Remote $script
    ($r.Output -split "`n") | ForEach-Object { if ($_.Trim()) { Write-Log "  $_" } }
    if ($r.ExitCode -ne 0) {
        Write-Log "导入失败（exit $($r.ExitCode)）" "ERROR"
        return $false
    }
    return $true
}

function Test-DataConsistency {
    $expect = Get-CsvLatestIssues -Path $CsvPath
    $r = Invoke-Remote "curl -s -m 10 http://127.0.0.1:8080/api/data/status"
    if ($r.ExitCode -ne 0 -or -not $r.Output.Trim()) {
        Write-Log "读取线上数据状态失败：$($r.Output)" "ERROR"
        return $false
    }
    $online = $r.Output.Trim() | ConvertFrom-Json
    $mismatch = @()
    foreach ($item in $online) {
        $code = $item.game_code
        if (-not $expect.ContainsKey($code)) { continue }
        if ($expect[$code] -ne $item.latest_issue) {
            $mismatch += "$code：CSV=$($expect[$code]) 线上=$($item.latest_issue)"
        }
    }
    if ($mismatch.Count -gt 0) {
        Write-Log ("期号不一致：" + ($mismatch -join "；")) "ERROR"
        return $false
    }
    $summary = ($online | ForEach-Object { "$($_.game_code)=$($_.latest_issue)" }) -join " "
    Write-Log "④ 校验通过：$summary"
    return $true
}

# ---------------- 主流程 ----------------
Write-Log "===== 开始同步（host=$SshHost pages=$Pages）====="
try {
    Test-Prerequisite
}
catch {
    Write-Log $_.Exception.Message "ERROR"
    exit 1
}

$ok = $false
for ($attempt = 1; $attempt -le $Retries; $attempt++) {
    Write-Log "----- 第 $attempt/$Retries 次尝试 -----"
    if (Invoke-SyncOnce) {
        $ok = $true
        break
    }
    if ($attempt -lt $Retries) {
        Write-Log "等待 $RetryDelaySeconds 秒后重试。" "WARN"
        Start-Sleep -Seconds $RetryDelaySeconds
    }
}

if (-not $ok) {
    Write-Log "同步失败：$Retries 次尝试均未成功。" "ERROR"
    exit 1
}

if ($WhatIfFetch) {
    Write-Log "===== 结束（仅拉取模式）====="
    exit 0
}

if (-not (Test-DataConsistency)) {
    Write-Log "同步已执行但校验未通过，请检查线上库。" "ERROR"
    exit 1
}

Write-Log "===== 同步完成 ====="
exit 0
