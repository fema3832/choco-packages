#Requires -Version 5.1
<#
.SYNOPSIS
Publishes the built packages from .\feed to the Chocolatey community repository (chocolatey.org).

.DESCRIPTION
Needs a chocolatey.org account and its API key (https://community.chocolatey.org/account). Key handling:

* Preferred: store the key once, encrypted, with `choco apikey add -s https://push.chocolatey.org/ -k <key>`
  in an elevated prompt (or run this script elevated with -PromptKey and paste it at the hidden prompt), then
  publish without any key argument. `choco push` is called WITHOUT a key on its command line, so the key
  does not show up in process command lines or in chocolatey.log (chocolatey records every command line
  there; `choco apikey add` does not log the key).
* -ApiKey stores the key via `choco apikey add` as well, but a key typed on a PowerShell command line stays
  in the PSReadLine history file in plain text - prefer -PromptKey or a prior `choco apikey add`.
* The key is never written to this repository or to the log files of this script.

Notes for moderation:
* `bitdefender-maintained`, `universal-audio-volt-driver` and `tinywall-maintained` are ids owned by this repository.
* The community id `tinywall` already belongs to another maintainer, so TinyWall is published as
  `tinywall-maintained`. When a pending version failed automated verification, fix the package and push the
  same version again (the resubmission replaces the pending version). Use -Id to publish a subset:
      .\publish-community.ps1 -Id bitdefender-maintained,universal-audio-volt-driver,tinywall-maintained

.EXAMPLE
.\publish-community.ps1 -PromptKey -Id bitdefender-maintained,tinywall-maintained
#>
[CmdletBinding()]
param(
    [string]$ApiKey = '',
    [switch]$PromptKey,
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
foreach ($one in $ids) {
    if ($one -notmatch '^[a-z0-9][a-z0-9._-]*$') { throw "Invalid package id '$one'." }
}

$all = @(Get-ChildItem -LiteralPath $Feed -Filter '*.nupkg' -File | Sort-Object Name)
$packages = @()
foreach ($pkg in $all) {
    if ($ids.Count -eq 0) { $packages += $pkg; continue }
    foreach ($one in $ids) {
        if ($pkg.Name -like ([WildcardPattern]::Escape($one) + '.*')) { $packages += $pkg; break }
    }
}
if ($packages.Count -eq 0) { throw "No matching .nupkg files found in '$Feed'." }

# --- API key: store it encrypted once (never on the choco push command line) ---------------------------------
if ($PromptKey) {
    $secure = Read-Host -Prompt 'Chocolatey API key (input hidden)' -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try {
        $ApiKey = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}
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
