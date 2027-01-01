#Requires -Version 5.1
<#
.SYNOPSIS
Applies the package definitions that GitHub Actions refreshed to this machine.

.DESCRIPTION
Runs on this PC (scheduled task "ChocoPackages-AutoUpdate", registered by install-schedule.ps1). It does NOT
ask the vendors whether a newer version exists - that happens in GitHub Actions
(.github/workflows/update-packages.yml), which refreshes and commits the package definitions in this
repository. This script only:

  1. pulls the latest package definitions from GitHub (git fetch + merge --ff-only of the current branch;
     when git or the remote is unavailable the local definitions are used and a warning is logged),
  2. re-packs the local feed from the current definitions (build.ps1),
  3. upgrades every installed managed package from the local feed (choco upgrade <id> -y --source .\feed),
  4. sweeps unwanted Bitdefender extras (cleanup-bitdefender-extras.ps1) when Antivirus Free is installed.

Logs: logs\local-sync-<timestamp>.log (newest 30 kept). Exit code 0 on success, 1 when any step failed.

.PARAMETER SkipPull
Do not contact GitHub; use the definitions that are already on disk.

.EXAMPLE
powershell -ExecutionPolicy Bypass -File .\sync-local.ps1
#>
[CmdletBinding()]
param(
    [switch]$SkipPull
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$Root     = $PSScriptRoot
$Feed     = Join-Path $Root 'feed'
$Packages = Join-Path $Root 'packages'
$Logs     = Join-Path $Root 'logs'
$ChocoExe = 'choco.exe'
if ($env:ChocolateyInstall) {
    $candidate = Join-Path $env:ChocolateyInstall 'bin\choco.exe'
    if (Test-Path -LiteralPath $candidate) { $ChocoExe = $candidate }
}
foreach ($d in @($Feed, $Logs)) {
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
}
$script:LogFile  = Join-Path $Logs ("local-sync-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + ".log")
$script:Failures = @()

$Managed = @(
    'bitdefender-free',
    'tinywall',
    'universal-audio-volt-driver'
)

function Write-Log {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )
    $line = "{0} [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Host $line
    Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8
}

function Invoke-Choco {
    # Native command wrapper: choco writes progress/warnings to stderr, which must not become a terminating
    # NativeCommandError under $ErrorActionPreference = 'Stop' (Windows PowerShell 5.1).
    param([Parameter(Mandatory = $true)][string[]]$Arguments)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $ChocoExe @Arguments 2>&1 | Out-String
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
    return [pscustomobject]@{ Output = [string]$output; ExitCode = [int]$code }
}

function Invoke-Git {
    param([Parameter(Mandatory = $true)][string[]]$Arguments)
    $git = Get-Command git.exe -ErrorAction SilentlyContinue
    if (-not $git) { return [pscustomobject]@{ Output = ''; ExitCode = 127 } }
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $git.Source -C $Root @Arguments 2>&1 | Out-String
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
    return [pscustomobject]@{ Output = [string]$output; ExitCode = [int]$code }
}

function Get-RegistryValue {
    param($Item, [Parameter(Mandatory = $true)][string]$Name)
    if ($null -eq $Item) { return '' }
    $prop = $Item.PSObject.Properties[$Name]
    if ($prop -and $null -ne $prop.Value) { return [string]$prop.Value }
    return ''
}

function Test-BitdefenderAvFreeInstalled {
    $roots = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        foreach ($key in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            $p = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction SilentlyContinue
            if (-not $p) { continue }
            if ((Get-RegistryValue $p 'Publisher') -notmatch '^Bitdefender') { continue }
            if ((Get-RegistryValue $p 'DisplayName') -match '^Bitdefender Antivirus Free\b') { return $true }
        }
    }
    return $false
}

Write-Log ("=== sync-local.ps1 start (SkipPull={0}) ===" -f $SkipPull)

# 1) Pull refreshed package definitions from GitHub (read-only fetch of the public repository) ----------------
if ($SkipPull) {
    Write-Log 'pulling definitions skipped (-SkipPull).'
} elseif (-not (Test-Path -LiteralPath (Join-Path $Root '.git'))) {
    Write-Log 'this folder is not a git checkout - using the local definitions.' 'WARN'
} else {
    try {
        $branchResult = Invoke-Git -Arguments @('rev-parse', '--abbrev-ref', 'HEAD')
        $branch = @($branchResult.Output -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -First 1
        $remoteResult = Invoke-Git -Arguments @('remote')
        $remote = @($remoteResult.Output -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -First 1
        if ($branchResult.ExitCode -ne 0 -or -not $branch -or $branch -eq 'HEAD' -or -not $remote) {
            Write-Log 'no git branch/remote available - using the local definitions.' 'WARN'
        } else {
            $remote = $remote.Trim()
            $branch = $branch.Trim()
            $fetch = Invoke-Git -Arguments @('fetch', $remote)
            if ($fetch.ExitCode -ne 0) {
                $script:Failures += 'git-fetch'
                Write-Log ("git fetch {0} failed (exit {1}): {2}" -f $remote, $fetch.ExitCode, (($fetch.Output -replace '\s+', ' ').Trim())) 'ERROR'
            } else {
                $merge = Invoke-Git -Arguments @('merge', '--ff-only', "$remote/$branch")
                $summary = (($merge.Output -replace '\s+', ' ').Trim())
                if ($merge.ExitCode -ne 0) {
                    $script:Failures += 'git-merge'
                    Write-Log ("git merge --ff-only {0}/{1} failed (exit {2}): {3}" -f $remote, $branch, $merge.ExitCode, $summary) 'ERROR'
                } else {
                    Write-Log ("definitions synced from {0}/{1}: {2}" -f $remote, $branch, $summary)
                }
            }
        }
    } catch {
        $script:Failures += 'git'
        Write-Log ("git sync failed: {0}" -f $_.Exception.Message) 'ERROR'
    }
}

# 2) Re-pack the local feed from the current definitions (no vendor network access) -------------------------
# Runs even when the pull failed: then the previously available definitions are used.
try {
    $packed = & (Join-Path $Root 'build.ps1') -OutputDirectory $Feed
    foreach ($p in @($packed)) { Write-Log ("packed {0} {1} -> {2}" -f $p.Id, $p.Version, $p.Package) }
} catch {
    $script:Failures += 'build'
    Write-Log ("build.ps1 failed: {0}" -f $_.Exception.Message) 'ERROR'
}

# 3) Upgrade the installed managed packages from the local feed ----------------------------------------------
$installed = @{}
$list = Invoke-Choco -Arguments @('list', '--limit-output')
if ($list.ExitCode -eq 0) {
    foreach ($line in @($list.Output -split "`r?`n")) {
        $parts = $line.Trim() -split '\|'
        if ($parts.Count -ge 2 -and $parts[0]) { $installed[$parts[0].ToLowerInvariant()] = $parts[1] }
    }
} else {
    $script:Failures += 'choco-list'
    Write-Log ("choco list failed (exit {0}): {1}" -f $list.ExitCode, ($list.Output -replace '\s+', ' ')) 'ERROR'
}

foreach ($id in $Managed) {
    if (-not $installed.ContainsKey($id)) {
        Write-Log "$id : not installed - upgrade skipped (it is managed as soon as it gets installed)."
        continue
    }
    Write-Log ("{0} : choco upgrade (installed {1}, source {2})..." -f $id, $installed[$id], $Feed)
    try {
        $up = Invoke-Choco -Arguments @('upgrade', $id, '-y', '--source', $Feed, '--no-progress', '--limit-output')
        if ($up.ExitCode -eq 0 -or $up.ExitCode -eq 1641 -or $up.ExitCode -eq 3010) {
            $summary = ((@($up.Output -split "`r?`n") | Where-Object { $_.Trim() }) | Select-Object -Last 1)
            Write-Log ("{0} : choco upgrade finished (exit {1}) {2}" -f $id, $up.ExitCode, ([string]$summary).Trim())
        } else {
            $script:Failures += "upgrade:$id"
            Write-Log ("{0} : choco upgrade FAILED (exit {1}): {2}" -f $id, $up.ExitCode, (($up.Output -replace '\s+', ' ').Trim())) 'ERROR'
        }
    } catch {
        $script:Failures += "upgrade:$id"
        Write-Log ("{0} : choco upgrade crashed: {1}" -f $id, $_.Exception.Message) 'ERROR'
    }
}

# 4) Sweep unwanted Bitdefender extras (local maintenance, no vendor network access) -------------------------
$cleanup = Join-Path $Packages 'bitdefender-free\tools\cleanup-bitdefender-extras.ps1'
if ((Test-Path -LiteralPath $cleanup) -and (Test-BitdefenderAvFreeInstalled)) {
    Write-Log 'bitdefender-cleanup : sweeping unwanted Bitdefender extras (VPN, SafePay, ...)'
    try {
        foreach ($line in @(& $cleanup)) {
            $text = [string]$line
            if ($text -match '^WARNING') { Write-Log ("bitdefender-cleanup : " + $text) 'WARN' }
            else { Write-Log ("bitdefender-cleanup : " + $text) }
        }
    } catch {
        $script:Failures += 'bitdefender-cleanup'
        Write-Log ("bitdefender-cleanup failed: " + $_.Exception.Message) 'ERROR'
    }
}

# Keep the log folder small (newest 30 runs).
try {
    $oldLogs = @(Get-ChildItem -LiteralPath $Logs -Filter 'local-sync-*.log' -File | Sort-Object Name -Descending | Select-Object -Skip 30)
    foreach ($l in $oldLogs) { Remove-Item -LiteralPath $l.FullName -Force }
} catch {
    Write-Log "log pruning failed: $($_.Exception.Message)" 'WARN'
}

if ($script:Failures.Count -gt 0) {
    Write-Log ("=== sync-local.ps1 finished with failures: {0} ===" -f ($script:Failures -join ', ')) 'ERROR'
    exit 1
}
Write-Log '=== sync-local.ps1 finished OK ==='
exit 0
