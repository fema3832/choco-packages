#Requires -Version 5.1
<#
.SYNOPSIS
Registers the local Chocolatey source and the daily auto-update scheduled task (must run elevated).

.DESCRIPTION
1. Adds (or refreshes) the Chocolatey source "choco-packages" pointing at .\feed, so that
   `choco install <id>` and `choco upgrade <id>` find the local packages.
2. Registers the scheduled task "ChocoPackages-AutoUpdate" (runs as SYSTEM, daily at 03:30, starts when
   available after a missed run) which executes:
       powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File .\update.ps1 -InstallUpdates

.PARAMETER Uninstall
Removes the scheduled task and the local Chocolatey source again.

.PARAMETER At
Time of day for the daily run (default 03:30).
#>
[CmdletBinding()]
param(
    [switch]$Uninstall,
    [string]$At = '03:30',
    [string]$TaskName = 'ChocoPackages-AutoUpdate',
    [string]$SourceName = 'choco-packages'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'This script must be run from an elevated (Administrator) PowerShell session.'
}

$root = $PSScriptRoot
$feed = Join-Path $root 'feed'
$updateScript = Join-Path $root 'update.ps1'
$choco = Join-Path $env:ChocolateyInstall 'bin\choco.exe'
if (-not (Test-Path -LiteralPath $choco)) { throw "choco.exe not found at '$choco'." }

function Get-ChocoSources {
    $map = @{}
    foreach ($line in @(& $choco source list --limit-output 2>$null)) {
        $parts = ([string]$line).Trim() -split '\|'
        if ($parts.Count -ge 2 -and $parts[0]) { $map[$parts[0]] = $parts[1] }
    }
    return $map
}

if ($Uninstall) {
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Host "Removed scheduled task '$TaskName'."
    } else {
        Write-Host "Scheduled task '$TaskName' is not registered."
    }
    $sources = Get-ChocoSources
    if ($sources.ContainsKey($SourceName)) {
        & $choco source remove -n $SourceName | Out-Host
        Write-Host "Removed Chocolatey source '$SourceName'."
    }
    return
}

if (-not (Test-Path -LiteralPath $updateScript)) { throw "update.ps1 not found at '$updateScript'." }
if (-not (Test-Path -LiteralPath $feed)) { New-Item -ItemType Directory -Force -Path $feed | Out-Null }

# 1) Local Chocolatey source
$sources = Get-ChocoSources
if ($sources.ContainsKey($SourceName)) {
    if ($sources[$SourceName] -ne $feed) {
        Write-Host "Updating Chocolatey source '$SourceName' ($($sources[$SourceName]) -> $feed)..."
        & $choco source remove -n $SourceName | Out-Host
        & $choco source add -n $SourceName -s $feed | Out-Host
    } else {
        Write-Host "Chocolatey source '$SourceName' already points to '$feed'."
    }
} else {
    Write-Host "Adding Chocolatey source '$SourceName' -> '$feed'..."
    & $choco source add -n $SourceName -s $feed | Out-Host
}
if ($LASTEXITCODE -ne 0) { throw "choco source add failed (exit $LASTEXITCODE)." }

# 2) Scheduled task (SYSTEM, daily, catches up missed runs)
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$updateScript`" -InstallUpdates"
$action = New-ScheduledTaskAction -Execute $psExe -Argument $arguments -WorkingDirectory $root
$trigger = New-ScheduledTaskTrigger -Daily -At $At
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -ExecutionTimeLimit (New-TimeSpan -Hours 2) -MultipleInstances IgnoreNew
$taskPrincipal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$description = "Refreshes the local Chocolatey packages in $root and upgrades installed managed packages (bitdefender-free, tinywall, universal-audio-volt-driver)."

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings `
    -Principal $taskPrincipal -Description $description -Force | Out-Host
Write-Host "Registered scheduled task '$TaskName' (daily at $At, SYSTEM, StartWhenAvailable)."

$task = Get-ScheduledTask -TaskName $TaskName
$info = Get-ScheduledTaskInfo -TaskName $TaskName
Write-Host ("Task state     : {0}" -f $task.State)
Write-Host ("Next run time  : {0}" -f $info.NextRunTime)
Write-Host ("Last run time  : {0}" -f $info.LastRunTime)
Write-Host ("Last result    : {0}" -f $info.LastTaskResult)
