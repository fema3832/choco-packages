#Requires -Version 5.1
<#
.SYNOPSIS
Registers the local Chocolatey source and the daily auto-update scheduled task (must run elevated).

.DESCRIPTION
1. Adds (or refreshes) the Chocolatey source "choco-packages" pointing at .\feed, so that
   `choco install <id>` and `choco upgrade <id>` find the local packages.
2. Registers the scheduled task "ChocoPackages-AutoUpdate" for the current user (highest privileges, runs
   only while the user is logged on, daily at 03:30 + at logon, starts when available after a missed run).
   The task executes:
       powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File .\sync-local.ps1
   sync-local.ps1 does NOT poll the vendors: the vendor version / checksum checks run in GitHub Actions
   (.github/workflows/update-packages.yml) which commits refreshed definitions to the repository; the task
   only pulls those definitions (git fetch + merge --ff-only), re-packs the local feed and upgrades the
   installed managed packages from it.
   It runs in the user's own session on purpose: Bitdefender's product setup needs the interactive session
   when `choco upgrade bitdefender-free` runs.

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
$syncScript = Join-Path $root 'sync-local.ps1'
$choco = 'choco.exe'
if ($env:ChocolateyInstall) {
    $candidate = Join-Path $env:ChocolateyInstall 'bin\choco.exe'
    if (Test-Path -LiteralPath $candidate) { $choco = $candidate }
}

function Get-ChocoSources {
    $map = @{}
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $choco source list --limit-output 2>$null
    } finally {
        $ErrorActionPreference = $previous
    }
    foreach ($line in @($output)) {
        $parts = ([string]$line).Trim() -split '\|'
        if ($parts.Count -ge 2 -and $parts[0]) { $map[$parts[0]] = $parts[1] }
    }
    return $map
}

function Invoke-ChocoSource {
    param([Parameter(Mandatory = $true)][string[]]$Arguments)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $choco @Arguments | Out-Host
        return $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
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
        [void](Invoke-ChocoSource -Arguments @('source', 'remove', '-n', $SourceName))
        Write-Host "Removed Chocolatey source '$SourceName'."
    }
    return
}

if (-not (Test-Path -LiteralPath $syncScript)) { throw "sync-local.ps1 not found at '$syncScript'." }
if (-not (Test-Path -LiteralPath $feed)) { New-Item -ItemType Directory -Force -Path $feed | Out-Null }

# 1) Local Chocolatey source
$sources = Get-ChocoSources
if ($sources.ContainsKey($SourceName)) {
    if ($sources[$SourceName] -ne $feed) {
        Write-Host "Updating Chocolatey source '$SourceName' ($($sources[$SourceName]) -> $feed)..."
        [void](Invoke-ChocoSource -Arguments @('source', 'remove', '-n', $SourceName))
        $code = Invoke-ChocoSource -Arguments @('source', 'add', '-n', $SourceName, '-s', $feed)
    } else {
        Write-Host "Chocolatey source '$SourceName' already points to '$feed'."
        $code = 0
    }
} else {
    Write-Host "Adding Chocolatey source '$SourceName' -> '$feed'..."
    $code = Invoke-ChocoSource -Arguments @('source', 'add', '-n', $SourceName, '-s', $feed)
}
if ($code -ne 0) { throw "choco source add failed (exit $code)." }

# 2) Scheduled task in the current user's session (highest privileges), daily + at logon, catches up missed runs
$currentUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$syncScript`""
$action = New-ScheduledTaskAction -Execute $psExe -Argument $arguments -WorkingDirectory $root
$daily = New-ScheduledTaskTrigger -Daily -At $At
$atLogon = New-ScheduledTaskTrigger -AtLogOn -User $currentUser
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -ExecutionTimeLimit (New-TimeSpan -Hours 2) -MultipleInstances IgnoreNew
$taskPrincipal = New-ScheduledTaskPrincipal -UserId $currentUser -LogonType Interactive -RunLevel Highest
$description = "Pulls the GitHub-refreshed Chocolatey package definitions in $root, re-packs the local feed, sweeps Bitdefender extras and upgrades installed managed packages (bitdefender-free, tinywall, universal-audio-volt-driver)."

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($daily, $atLogon) -Settings $settings `
    -Principal $taskPrincipal -Description $description -Force | Out-Host
Write-Host "Registered scheduled task '$TaskName' for $currentUser (daily at $At + at logon, highest privileges, StartWhenAvailable)."

$task = Get-ScheduledTask -TaskName $TaskName
$info = Get-ScheduledTaskInfo -TaskName $TaskName
Write-Host ("Task state     : {0}" -f $task.State)
Write-Host ("Run as         : {0} ({1}, {2})" -f $task.Principal.UserId, $task.Principal.LogonType, $task.Principal.RunLevel)
Write-Host ("Next run time  : {0}" -f $info.NextRunTime)
Write-Host ("Last run time  : {0}" -f $info.LastRunTime)
Write-Host ("Last result    : {0}" -f $info.LastTaskResult)
