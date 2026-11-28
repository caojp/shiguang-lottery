#Requires -Version 5.1
<#
注册「时光选彩 · 官方数据同步」计划任务（在本机执行，本机是国内出口 IP）。

为什么在本机跑：服务器 IP 与 GitHub runner 均被官方站点 WAF 拦截，
只有国内出口的机器能取到官方数据；本脚本把同步脚本挂到本机计划任务上，每天定时执行。

用法：
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File ops\register-sync-task.ps1
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File ops\register-sync-task.ps1 -Time "22:30" -RunNow
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File ops\register-sync-task.ps1 -Remove

说明：
    - 任务以当前用户身份运行，仅在用户登录时执行（LogonType=Interactive）；
    - 勾选 StartWhenAvailable：电脑当天关机/休眠错过 22:05，下次开机登录后会自动补跑一次；
    - 同步脚本本身幂等（取最近 60 期 upsert），补跑不会重复写脏数据。
#>
[CmdletBinding()]
param(
    [string]$TaskName = "Shiguang-Lottery-DataSync",
    [string]$Time = "22:05",
    [switch]$RunNow,
    [switch]$Remove
)

$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path -Parent $PSScriptRoot
$SyncScript = Join-Path $RepoRoot "ops\sync-official-data.ps1"
$PowerShellExe = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"

if ($Remove) {
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        "已删除计划任务：$TaskName"
    }
    else {
        "计划任务不存在：$TaskName"
    }
    exit 0
}

if (-not (Test-Path -LiteralPath $SyncScript)) {
    throw "找不到同步脚本：$SyncScript"
}

$action = New-ScheduledTaskAction -Execute $PowerShellExe `
    -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$SyncScript`"" `
    -WorkingDirectory $RepoRoot

$trigger = New-ScheduledTaskTrigger -Daily -At $Time

$settings = New-ScheduledTaskSettingsSet `
    -StartWhenAvailable `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 30) `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries

$principal = New-ScheduledTaskPrincipal `
    -UserId "$env:USERDOMAIN\$env:USERNAME" `
    -LogonType Interactive `
    -RunLevel Limited

Register-ScheduledTask `
    -TaskName $TaskName `
    -Action $action `
    -Trigger $trigger `
    -Settings $settings `
    -Principal $principal `
    -Description "时光选彩：每日从官方接口拉取开奖数据并同步到生产服务器（幂等导入）。服务器与 GitHub runner 出口 IP 被 WAF 拦截，故在本机执行。" `
    -Force | Out-Null

$task = Get-ScheduledTask -TaskName $TaskName
"已注册计划任务：$($task.TaskName)  状态=$($task.State)"
"执行程序：$PowerShellExe"
"脚本：$SyncScript"
"计划：每天 $Time（错过则下次登录后补跑）"

if ($RunNow) {
    "立即触发一次..."
    Start-ScheduledTask -TaskName $TaskName
    Start-Sleep -Seconds 3
    Get-ScheduledTaskInfo -TaskName $TaskName | Select-Object LastRunTime, LastTaskResult
}
