#Requires -Version 5.1
<#
.SYNOPSIS
Pushes the built packages from .\feed to the Chocolatey community repository (chocolatey.org).

.DESCRIPTION
Needs a chocolatey.org account and its API key (https://community.chocolatey.org/account). The key is only
passed to `choco push --key` and is never written to this repository.

Notes for moderation:
* `bitdefender-free` and `universal-audio-volt-driver` are new package ids.
* `tinywall` already exists on the community repository under another maintainer, and a new version of an
  existing id can only be pushed by that package's maintainers. Use -Id to push only the packages you own:
      .\publish-community.ps1 -ApiKey '<key>' -Id bitdefender-free,universal-audio-volt-driver

.EXAMPLE
.\publish-community.ps1 -ApiKey '<key from chocolatey.org/account>'
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$ApiKey,
    [string]$Source = 'https://push.chocolatey.org/',
    [string[]]$Id = @(),
    [string]$Feed = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$root = $PSScriptRoot
if (-not $Feed) { $Feed = Join-Path $root 'feed' }
$choco = Join-Path $env:ChocolateyInstall 'bin\choco.exe'
if (-not (Test-Path -LiteralPath $choco)) { $choco = 'choco.exe' }
if (-not (Test-Path -LiteralPath $Feed)) { throw "Feed folder not found: '$Feed' (run build.ps1 first)." }

$all = @(Get-ChildItem -LiteralPath $Feed -Filter '*.nupkg' -File | Sort-Object Name)
$packages = @()
foreach ($pkg in $all) {
    if ($Id.Count -eq 0) { $packages += $pkg; continue }
    foreach ($one in $Id) {
        if ($pkg.Name -like "$one.*") { $packages += $pkg; break }
    }
}
if ($packages.Count -eq 0) { throw "No matching .nupkg files found in '$Feed'." }

$failed = @()
foreach ($pkg in $packages) {
    Write-Host "Pushing $($pkg.Name) -> $Source ..."
    $out = & $choco push $pkg.FullName --source $Source --key $ApiKey --execution-timeout 600 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        $failed += $pkg.Name
        Write-Host $out
        Write-Warning "Push failed for $($pkg.Name) (exit $LASTEXITCODE)"
    } else {
        Write-Host "  pushed $($pkg.Name)"
    }
}
if ($failed.Count -gt 0) { throw ("Push failed for: " + ($failed -join ', ')) }
Write-Host 'All selected packages pushed. Validation/moderation results arrive by email and on the package pages.'
