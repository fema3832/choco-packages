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
$choco = 'choco.exe'
if ($env:ChocolateyInstall) {
    $candidate = Join-Path $env:ChocolateyInstall 'bin\choco.exe'
    if (Test-Path -LiteralPath $candidate) { $choco = $candidate }
}
if (-not (Test-Path -LiteralPath $OutputDirectory)) {
    New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
}

$packagesDir = Join-Path $root 'packages'
if (-not (Test-Path -LiteralPath $packagesDir)) { throw "Packages folder not found: $packagesDir" }

function ConvertTo-NuGetVersion {
    # NuGet normalises version numbers in file names: 2026.12.01 -> 2026.12.1, 1.2.3.0 -> 1.2.3.
    param([Parameter(Mandatory = $true)][string]$Version)
    if ($Version -notmatch '^\d+(\.\d+){1,3}$') { return $Version }
    $parts = @($Version -split '\.' | ForEach-Object { [string][int]$_ })
    if ($parts.Count -eq 4 -and $parts[3] -eq '0') { $parts = @($parts[0], $parts[1], $parts[2]) }
    return ($parts -join '.')
}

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

    $expected = Join-Path $OutputDirectory ("{0}.{1}.nupkg" -f $id, (ConvertTo-NuGetVersion $version))
    $packStart = (Get-Date).AddSeconds(-5)
    $previousEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $choco pack $nuspecPath --outputdirectory $OutputDirectory 2>&1 | Out-String
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousEap
    }
    if ($code -ne 0) { throw "choco pack failed for '$id' (exit $code):`n$output" }

    $packagePath = $null
    if (Test-Path -LiteralPath $expected) {
        $packagePath = $expected
    } else {
        # Fallback: whatever choco wrote during this run (e.g. unusual prerelease normalisation).
        $produced = @(Get-ChildItem -LiteralPath $OutputDirectory -Filter "$id.*.nupkg" -File |
                Where-Object { $_.LastWriteTime -ge $packStart } | Sort-Object LastWriteTime -Descending)
        if ($produced.Count -gt 0) { $packagePath = $produced[0].FullName }
    }
    if (-not $packagePath) { throw "choco pack did not produce a .nupkg for '$id' (expected '$expected'):`n$output" }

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
