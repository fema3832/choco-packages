#Requires -Version 5.1
<#
.SYNOPSIS
Publishes the built packages from .\feed to the Chocolatey community repository (chocolatey.org).

.DESCRIPTION
Needs a chocolatey.org account and its API key (https://community.chocolatey.org/account). Key handling:

* With -ApiKey the key is stored by `choco apikey add` (encrypted with DPAPI in chocolatey.config, admin-only
  write - run this script elevated). `choco push` is then called WITHOUT any key on its command line, so the
  key does not show up in process command lines or in chocolatey.log (chocolatey records every command line
  there; `choco apikey add` does not log the key).
* Without -ApiKey the key that is already stored for the source is used (store it once with
  `choco apikey add -s https://push.chocolatey.org/ -k <key>` in an elevated prompt).
* The key is never written to this repository or to the log files of this script.

Notes for moderation:
* `bitdefender-free` and `universal-audio-volt-driver` are new package ids.
* `tinywall` already exists on the community repository under another maintainer, and a new version of an
  existing id can only be pushed by that package's maintainers. Use -Id to publish only the packages you own:
      .\publish-community.ps1 -ApiKey '<key>' -Id bitdefender-free,universal-audio-volt-driver

.EXAMPLE
.\publish-community.ps1 -ApiKey '<key from chocolatey.org/account>'
#>
[CmdletBinding()]
param(
    [string]$ApiKey = '',
    [string]$Source = 'https://push.chocolatey.org/',
    [string[]]$Id = @(),
    [string]$Feed = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$root = $PSScriptRoot
if (-not $Feed) { $Feed = Join-Path $root 'feed' }
$choco = 'choco.exe'
if ($env:ChocolateyInstall) {
    $candidate = Join-Path $env:ChocolateyInstall 'bin\choco.exe'
    if (Test-Path -LiteralPath $candidate) { $choco = $candidate }
}
if (-not (Test-Path -LiteralPath $Feed)) { throw "Feed folder not found: '$Feed' (run build.ps1 first)." }

function Invoke-Choco {
    # Native command wrapper: choco writes progress/warnings to stderr, which must not become a terminating
    # NativeCommandError under $ErrorActionPreference = 'Stop' (Windows PowerShell 5.1).
    param([Parameter(Mandatory = $true)][string[]]$Arguments)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $choco @Arguments 2>&1 | Out-String
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
    return [pscustomobject]@{ Output = [string]$output; ExitCode = [int]$code }
}

# -Id accepts both an array (-Id a,b from PowerShell) and a comma separated string (-Id a,b through -File).
$ids = @($Id | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

$all = @(Get-ChildItem -LiteralPath $Feed -Filter '*.nupkg' -File | Sort-Object Name)
$packages = @()
foreach ($pkg in $all) {
    if ($ids.Count -eq 0) { $packages += $pkg; continue }
    foreach ($one in $ids) {
        if ($pkg.Name -like "$one.*") { $packages += $pkg; break }
    }
}
if ($packages.Count -eq 0) { throw "No matching .nupkg files found in '$Feed'." }

# --- API key: store it encrypted once (never on the choco push command line) ---------------------------------
$stored = Invoke-Choco -Arguments @('apikey', 'list', '-s', $Source)
$hasStoredKey = ($stored.Output -match '\(Authenticated\)')
if ($ApiKey) {
    Write-Host "Storing the API key encrypted for $Source (choco apikey add)..."
    $add = Invoke-Choco -Arguments @('apikey', 'add', '-s', $Source, '-k', $ApiKey)
    if ($add.ExitCode -ne 0) {
        throw "Could not store the API key (choco apikey add exit $($add.ExitCode)). Run this script from an elevated PowerShell prompt. Details: $($add.Output.Trim())"
    }
    $hasStoredKey = $true
}
if (-not $hasStoredKey) {
    throw "No Chocolatey API key stored for $Source. Run once in an elevated prompt: choco apikey add -s $Source -k <key>  (or pass -ApiKey '<key>' to this script)."
}

$failed = @()
foreach ($pkg in $packages) {
    Write-Host "Publishing $($pkg.Name) -> $Source ..."
    $res = Invoke-Choco -Arguments @('push', $pkg.FullName, '--source', $Source, '--execution-timeout', '600')
    if ($res.ExitCode -ne 0) {
        $failed += $pkg.Name
        Write-Host ($res.Output.Trim())
        Write-Warning "Publishing failed for $($pkg.Name) (exit $($res.ExitCode))"
    } else {
        Write-Host "  published $($pkg.Name)"
    }
}
if ($failed.Count -gt 0) { throw ("Publishing failed for: " + ($failed -join ', ')) }
Write-Host 'All selected packages published. Validation/moderation results arrive by email and on the package pages.'
