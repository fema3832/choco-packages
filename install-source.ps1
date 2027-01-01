#Requires -Version 5.1
<#
.SYNOPSIS
Registers the local Chocolatey source "choco-packages" -> .\feed (must run elevated).

.DESCRIPTION
The .nupkg files in .\feed are built by GitHub Actions (.github/workflows/update-packages.yml) and committed
to this repository together with the refreshed package definitions. Nothing is built, re-packed or checked
against the vendors on this PC: after `git pull` the feed folder simply contains the latest packages, and
`choco install <id>` / `choco upgrade <id>` find them through this source.

The script also removes the legacy scheduled task "ChocoPackages-AutoUpdate" that older versions of this
repository registered for local repacking.

.PARAMETER Uninstall
Removes the Chocolatey source and the legacy scheduled task again.
#>
[CmdletBinding()]
param(
    [switch]$Uninstall,
    [string]$SourceName = 'choco-packages',
    [string]$LegacyTaskName = 'ChocoPackages-AutoUpdate'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'This script must be run from an elevated (Administrator) PowerShell session.'
}

$root = $PSScriptRoot
$feed = Join-Path $root 'feed'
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

function Remove-LegacyTask {
    if (Get-ScheduledTask -TaskName $LegacyTaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $LegacyTaskName -Confirm:$false
        Write-Host "Removed legacy scheduled task '$LegacyTaskName'."
    }
}

if ($Uninstall) {
    Remove-LegacyTask
    $sources = Get-ChocoSources
    if ($sources.ContainsKey($SourceName)) {
        [void](Invoke-ChocoSource -Arguments @('source', 'remove', '-n', $SourceName))
        Write-Host "Removed Chocolatey source '$SourceName'."
    } else {
        Write-Host "Chocolatey source '$SourceName' is not registered."
    }
    return
}

if (-not (Test-Path -LiteralPath $feed)) { New-Item -ItemType Directory -Force -Path $feed | Out-Null }
$nupkgs = @(Get-ChildItem -LiteralPath $feed -Filter '*.nupkg' -File -ErrorAction SilentlyContinue)
if ($nupkgs.Count -eq 0) {
    Write-Warning "No .nupkg files in '$feed' yet - run 'git pull' first (the feed is built by GitHub Actions and committed to the repository)."
}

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

Remove-LegacyTask

Write-Host ("Local packages visible to Chocolatey: {0}" -f (($nupkgs | ForEach-Object { $_.Name }) -join ', '))
