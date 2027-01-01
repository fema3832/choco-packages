#Requires -Version 5.1
<#
.SYNOPSIS
Packs every package under .\packages into the local Chocolatey feed folder.

.DESCRIPTION
Runs `choco pack` for each packages\<id>\<id>.nuspec, verifies the expected <id>.<version>.nupkg was
produced and (unless -IncludeAllVersions) removes older .nupkg files of the same package id from the
feed so the local source only exposes the current version.

Returns one object per packed package: Id, Version, Package.
#>
[CmdletBinding()]
param(
    [string]$OutputDirectory = '',
    [switch]$IncludeAllVersions
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$root = $PSScriptRoot
if (-not $OutputDirectory) { $OutputDirectory = Join-Path $root 'feed' }
$choco = Join-Path $env:ChocolateyInstall 'bin\choco.exe'
if (-not (Test-Path -LiteralPath $choco)) { $choco = 'choco.exe' }
if (-not (Test-Path -LiteralPath $OutputDirectory)) {
    New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
}

$packagesDir = Join-Path $root 'packages'
if (-not (Test-Path -LiteralPath $packagesDir)) { throw "Packages folder not found: $packagesDir" }

$results = @()
foreach ($dir in @(Get-ChildItem -LiteralPath $packagesDir -Directory | Sort-Object Name)) {
    $nuspec = @(Get-ChildItem -LiteralPath $dir.FullName -Filter '*.nuspec' -File)
    if ($nuspec.Count -ne 1) {
        throw "Expected exactly one .nuspec file in '$($dir.FullName)' but found $($nuspec.Count)."
    }
    $nuspecPath = $nuspec[0].FullName
    $meta = ([xml](Get-Content -LiteralPath $nuspecPath -Raw)).package.metadata
    $id = [string]$meta.id
    $version = [string]$meta.version
    if ($id -notmatch '^[a-z0-9][a-z0-9._-]*$') { throw "Invalid package id '$id' in '$nuspecPath'." }
    if ($version -notmatch '^\d+(\.\d+){1,3}(-[0-9A-Za-z.-]+)?$') { throw "Invalid package version '$version' in '$nuspecPath'." }

    # NuGet normalises version numbers in file names (2026.12.01 -> 2026.12.1), so identify the produced
    # package by what choco actually wrote instead of guessing the file name.
    $packStart = (Get-Date).AddSeconds(-5)
    $output = & $choco pack $nuspecPath --outputdirectory $OutputDirectory 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "choco pack failed for '$id' (exit $LASTEXITCODE):`n$output" }
    $produced = @(Get-ChildItem -LiteralPath $OutputDirectory -Filter "$id.*.nupkg" -File |
            Where-Object { $_.LastWriteTime -ge $packStart } | Sort-Object LastWriteTime -Descending)
    if ($produced.Count -eq 0) {
        throw "choco pack did not produce a .nupkg for '$id':`n$output"
    }
    $packagePath = $produced[0].FullName

    if (-not $IncludeAllVersions) {
        foreach ($old in @(Get-ChildItem -LiteralPath $OutputDirectory -Filter "$id.*.nupkg" -File |
                Where-Object { $_.FullName -ne $packagePath })) {
            Remove-Item -LiteralPath $old.FullName -Force
        }
    }

    Write-Host ("packed {0} {1} -> {2}" -f $id, $version, $packagePath)
    $results += [pscustomobject]@{ Id = $id; Version = $version; Package = $packagePath }
}

return $results
