#Requires -Version 5.1
<#
.SYNOPSIS
Refreshes the local Chocolatey package definitions from the vendors' latest artefacts, removes unwanted
Bitdefender extras and optionally upgrades the installed managed packages.

.DESCRIPTION
For every managed package the latest vendor artefact is resolved (version, URL, SHA256):

  bitdefender-maintained             download.bitdefender.com online kit (ETag/Last-Modified + SHA256, date version)
  tinywall-maintained            tinywall.pados.hu MSI (x86/x64 + arm64: MSI ProductVersion + SHA256)
  universal-audio-volt-driver  uaudio.com/apps/volt-control/win/installer redirect (Volt_Control_<ver>_Win.zip)

When something changed, the package metadata is rewritten (nuspec <version> / <releaseNotes> and the
PACKAGE-METADATA block of tools\chocolateyinstall.ps1) and all packages are re-packed into .\feed
(build.ps1).

Every run also sweeps the Bitdefender extras (Bitdefender VPN and any other product that Bitdefender's Agent
pushes next to Antivirus Free, plus the embedded SafePay module) with
packages\bitdefender-maintained\tools\cleanup-bitdefender-extras.ps1 - only when Bitdefender Antivirus Free is
installed.

With -InstallUpdates every managed package that is currently installed is upgraded from the local feed with
`choco upgrade <id> -y --source .\feed` (packages that are not installed are left alone).

Re-running the script without -Force is cheap and idempotent. It is run by GitHub Actions
(.github/workflows/update-packages.yml), which builds the packages into feed\ and commits both the refreshed
definitions and the built .nupkg files to the repository. Nothing is polled, built or re-packed on the PC:
there you only `git pull` and `choco upgrade <id>` from the committed feed. Running update.ps1 manually still
works for maintainers (e.g. -CheckOnly or to test a change).

.PARAMETER InstallUpdates
After refreshing the definitions, run `choco upgrade` for each installed managed package.

.PARAMETER Force
Re-download / re-hash vendor artefacts even when the metadata says nothing changed.

.PARAMETER CheckOnly
Report what would change without modifying any file, packing, cleaning up or upgrading.
#>
[CmdletBinding()]
param(
    [switch]$InstallUpdates,
    [switch]$Force,
    [switch]$CheckOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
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

$script:LogFile  = Join-Path $Logs ("update-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + ".log")
$script:Failures = @()

# ---------------------------------------------------------------------------------------------------------
# Generic helpers
# ---------------------------------------------------------------------------------------------------------

function Write-Log {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )
    $line = "{0} [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Host $line
    Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8
}

function Write-Utf8NoBom {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Content)
    [IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-OptionalProperty {
    param($Object, [Parameter(Mandatory = $true)][string]$Name)
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $null
}

function Get-RegistryValue {
    param($Item, [Parameter(Mandatory = $true)][string]$Name)
    if ($null -eq $Item) { return '' }
    $prop = $Item.PSObject.Properties[$Name]
    if ($prop -and $null -ne $prop.Value) { return [string]$prop.Value }
    return ''
}

function ConvertTo-CompareVersion {
    param([Parameter(Mandatory = $true)][string]$Version)
    $v = $null
    if (-not [version]::TryParse($Version, [ref]$v)) { throw "Unsupported version format '$Version'." }
    return $v
}

function Get-NextRevisionVersion {
    param([Parameter(Mandatory = $true)][string]$Version)
    $v = ConvertTo-CompareVersion $Version
    if ($v.Revision -ge 0) { return (New-Object System.Version($v.Major, $v.Minor, $v.Build, ($v.Revision + 1))).ToString() }
    return (New-Object System.Version($v.Major, $v.Minor, $v.Build, 1)).ToString()
}

function Get-NuspecVersion {
    param([Parameter(Mandatory = $true)][string]$NuspecPath)
    return [string](([xml](Get-Content -LiteralPath $NuspecPath -Raw)).package.metadata.version)
}

function Set-NuspecVersion {
    param([Parameter(Mandatory = $true)][string]$NuspecPath, [Parameter(Mandatory = $true)][string]$Version)
    $content = [IO.File]::ReadAllText($NuspecPath)
    $m = [regex]::Match($content, '(?s)(<version>)[^<]*(</version>)')
    if (-not $m.Success) { throw "No <version> element found in '$NuspecPath'." }
    $new = $content.Substring(0, $m.Index) + $m.Groups[1].Value + $Version + $m.Groups[2].Value + $content.Substring($m.Index + $m.Length)
    Write-Utf8NoBom -Path $NuspecPath -Content $new
}

function Set-NuspecReleaseNotes {
    param([Parameter(Mandatory = $true)][string]$NuspecPath, [Parameter(Mandatory = $true)][string]$Text)
    if ($Text -match '[<>&]') { throw 'Release notes text must not contain XML markup characters.' }
    $content = [IO.File]::ReadAllText($NuspecPath)
    $element = '<releaseNotes>' + $Text + '</releaseNotes>'
    $m = [regex]::Match($content, '(?s)<releaseNotes>.*?</releaseNotes>')
    if ($m.Success) {
        $updated = $content.Substring(0, $m.Index) + $element + $content.Substring($m.Index + $m.Length)
    } else {
        $anchor = [regex]::Match($content, '(?s)</description>')
        if (-not $anchor.Success) { throw "No </description> element found in '$NuspecPath'." }
        $cut = $anchor.Index + $anchor.Length
        $updated = $content.Substring(0, $cut) + "`n    " + $element + $content.Substring($cut)
    }
    Write-Utf8NoBom -Path $NuspecPath -Content $updated
}

function Get-MetadataValue {
    param([Parameter(Mandatory = $true)][string]$File, [Parameter(Mandatory = $true)][string]$Name)
    $content = [IO.File]::ReadAllText($File)
    $m = [regex]::Match($content, "(?m)^\s*\$" + [regex]::Escape($Name) + "\s*=\s*'([^']*)'")
    if (-not $m.Success) { throw "Metadata variable '$Name' not found in '$File'." }
    return $m.Groups[1].Value
}

function Set-MetadataValue {
    param(
        [Parameter(Mandatory = $true)][string]$File,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Value
    )
    if ($Value.Contains("'")) { throw "Metadata value for '$Name' must not contain a single quote." }
    $content = [IO.File]::ReadAllText($File)
    $m = [regex]::Match($content, "(?m)^(\s*\$" + [regex]::Escape($Name) + "\s*=\s*')[^']*'")
    if (-not $m.Success) { throw "Metadata variable '$Name' not found in '$File'." }
    $new = $content.Substring(0, $m.Index) + $m.Groups[1].Value + $Value + "'" + $content.Substring($m.Index + $m.Length)
    Write-Utf8NoBom -Path $File -Content $new
}

function Save-JsonFile {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)]$Data)
    Write-Utf8NoBom -Path $Path -Content (($Data | ConvertTo-Json -Depth 5) + "`n")
}

function Test-FeedHasPackage {
    param([Parameter(Mandatory = $true)][string]$Id, [Parameter(Mandatory = $true)][string]$Version)
    # NuGet normalises versions in file names (2026.12.01 -> 2026.12.1), so compare as versions.
    $wanted = ConvertTo-CompareVersion $Version
    foreach ($f in @(Get-ChildItem -LiteralPath $Feed -Filter "$Id.*.nupkg" -File -ErrorAction SilentlyContinue)) {
        if ($f.Name -match ('^' + [regex]::Escape($Id) + '\.(.+)\.nupkg$')) {
            $v = $null
            if ([version]::TryParse($Matches[1], [ref]$v) -and $v -eq $wanted) { return $true }
        }
    }
    return $false
}

function Get-WebHead {
    param([Parameter(Mandatory = $true)][string]$Uri)
    $r = Invoke-WebRequest -Uri $Uri -Method Head -MaximumRedirection 10 -UseBasicParsing -TimeoutSec 60 -ErrorAction Stop
    $finalUri = [string]$r.BaseResponse.ResponseUri
    $headers = $r.Headers
    $lastModified = ''
    $etag = ''
    if ($headers) {
        if ($headers.ContainsKey('Last-Modified')) { $lastModified = [string]@($headers['Last-Modified'])[0] }
        if ($headers.ContainsKey('ETag')) { $etag = [string]@($headers['ETag'])[0] }
    }
    return [pscustomobject]@{
        FinalUri     = $finalUri
        LastModified = $lastModified
        ETag         = $etag
    }
}

function Get-RemoteSha256 {
    param([Parameter(Mandatory = $true)][string]$Uri)
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("chocopkg-" + [guid]::NewGuid().ToString('N') + ".tmp")
    try {
        Invoke-WebRequest -Uri $Uri -OutFile $tmp -UseBasicParsing -TimeoutSec 900 -ErrorAction Stop
        return (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
    }
}

function Get-MsiProductVersion {
    param([Parameter(Mandatory = $true)][string]$MsiPath)
    $installer = New-Object -ComObject WindowsInstaller.Installer
    $db = $installer.OpenDatabase($MsiPath, 0)
    $view = $db.OpenView("SELECT Value FROM Property WHERE Property='ProductVersion'")
    [void]$view.Execute()
    $rec = $view.Fetch()
    $version = $null
    if ($rec) { $version = [string]$rec.StringData(1) }
    [void]$view.Close()
    foreach ($com in @($view, $db, $installer)) { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($com) }
    if (-not $version) { throw "ProductVersion not found in MSI '$MsiPath'." }
    return $version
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

function Invoke-BitdefenderExtrasCleanup {
    # Bitdefender's Agent can push extra products (VPN, ...) at any time; sweep them on every run.
    $cleanup = Join-Path $Packages 'bitdefender-maintained\tools\cleanup-bitdefender-extras.ps1'
    if (-not (Test-Path -LiteralPath $cleanup)) { return }
    if (-not (Test-BitdefenderAvFreeInstalled)) {
        Write-Log 'bitdefender-cleanup : Bitdefender Antivirus Free is not installed - nothing to sweep.'
        return
    }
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

# ---------------------------------------------------------------------------------------------------------
# Package refresh: bitdefender-maintained
# ---------------------------------------------------------------------------------------------------------

function Update-BitdefenderMaintained {
    $id = 'bitdefender-maintained'
    $pkgDir = Join-Path $Packages $id
    $ps1 = Join-Path $pkgDir 'tools\chocolateyinstall.ps1'
    $nuspec = Join-Path $pkgDir "$id.nuspec"
    $stateFile = Join-Path $pkgDir 'state.json'
    $url = 'https://download.bitdefender.com/windows/installer/en-us/bitdefender_avfree.exe'

    $curVer = Get-NuspecVersion $nuspec
    $curSha = Get-MetadataValue $ps1 'packageSha256'
    $state = $null
    if (Test-Path -LiteralPath $stateFile) {
        try { $state = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json } catch { $state = $null }
    }

    $head = Get-WebHead -Uri $url
    $stamp = "{0}|{1}" -f $head.ETag, $head.LastModified
    if (-not $Force -and $stamp -ne '|' -and $state -and (Get-OptionalProperty $state 'remoteStamp') -eq $stamp -and (Get-OptionalProperty $state 'checksum') -eq $curSha) {
        Write-Log "$id : up to date ($curVer) - installer unchanged since last check (ETag/Last-Modified match)."
        return [pscustomobject]@{ Id = $id; Version = $curVer; Changed = $false }
    }

    Write-Log "$id : downloading installer to verify SHA256: $url"
    $sha = Get-RemoteSha256 -Uri $url

    $lm = [datetime]::MinValue
    if ($head.LastModified) {
        $parsed = [datetime]::MinValue
        if ([datetime]::TryParseExact($head.LastModified, "ddd, dd MMM yyyy HH:mm:ss 'GMT'", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsed)) {
            $lm = $parsed
        } elseif ([datetime]::TryParse($head.LastModified, [Globalization.CultureInfo]::InvariantCulture, ([Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal), [ref]$parsed)) {
            $lm = $parsed
        }
    }
    if ($lm -eq [datetime]::MinValue) { $lm = (Get-Date).ToUniversalTime() }
    # No leading zeros: NuGet normalises 2026.12.01 to 2026.12.1 anyway.
    $datedVersion = $lm.ToString('yyyy.M.d', [Globalization.CultureInfo]::InvariantCulture)

    $changed = $false
    $newVer = $curVer
    if ($sha -ne $curSha) {
        $changed = $true
        $newVer = $datedVersion
        if ((ConvertTo-CompareVersion $newVer) -le (ConvertTo-CompareVersion $curVer)) { $newVer = Get-NextRevisionVersion $curVer }
        Write-Log "$id : installer changed (sha256 $sha) -> version $curVer => $newVer"
    } else {
        Write-Log "$id : installer content unchanged (sha256 matches $curSha)."
    }

    if ($changed -and -not $CheckOnly) {
        Set-NuspecVersion -NuspecPath $nuspec -Version $newVer
        Set-NuspecReleaseNotes -NuspecPath $nuspec -Text ("Auto-generated by update.ps1: installer $url (Last-Modified: $($head.LastModified)), sha256 $sha.")
        Set-MetadataValue -File $ps1 -Name 'packageVersion' -Value $newVer
        Set-MetadataValue -File $ps1 -Name 'packageSha256' -Value $sha
    }
    if (-not $CheckOnly -and ($changed -or $stamp -ne (Get-OptionalProperty $state 'remoteStamp') -or $sha -ne (Get-OptionalProperty $state 'checksum'))) {
        Save-JsonFile -Path $stateFile -Data ([ordered]@{
            package      = $id
            version      = $newVer
            url          = $url
            checksum     = $sha
            etag         = $head.ETag
            lastModified = $head.LastModified
            remoteStamp  = $stamp
            checkedAt    = (Get-Date).ToString('o')
        })
    }
    return [pscustomobject]@{ Id = $id; Version = $newVer; Changed = $changed }
}

# ---------------------------------------------------------------------------------------------------------
# Package refresh: tinywall-maintained (id differs from the software name: the community id "tinywall" is owned
# by another maintainer)
# ---------------------------------------------------------------------------------------------------------

function Update-TinyWall {
    $id = 'tinywall-maintained'
    $pkgDir = Join-Path $Packages $id
    $ps1 = Join-Path $pkgDir 'tools\chocolateyinstall.ps1'
    $nuspec = Join-Path $pkgDir "$id.nuspec"
    $stateFile = Join-Path $pkgDir 'state.json'
    $urlCross = 'https://tinywall.pados.hu/files/TinyWall_x86.msi'
    $urlArm = 'https://tinywall.pados.hu/files/TinyWall_arm64.msi'

    $curVer = Get-NuspecVersion $nuspec
    $curSha = Get-MetadataValue $ps1 'packageSha256'
    $curShaArm = Get-MetadataValue $ps1 'packageSha256Arm64'
    $curUrl = Get-MetadataValue $ps1 'packageUrl'
    $curUrlArm = Get-MetadataValue $ps1 'packageUrlArm64'
    $state = $null
    if (Test-Path -LiteralPath $stateFile) {
        try { $state = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json } catch { $state = $null }
    }

    $headCross = Get-WebHead -Uri $urlCross
    $headArm = Get-WebHead -Uri $urlArm
    $stamp = "{0}|{1}|{2}|{3}" -f $headCross.ETag, $headCross.LastModified, $headArm.ETag, $headArm.LastModified
    if (-not $Force -and $stamp -ne '|||' -and $state -and (Get-OptionalProperty $state 'remoteStamp') -eq $stamp -and
        (Get-OptionalProperty $state 'checksum') -eq $curSha -and (Get-OptionalProperty $state 'checksumArm64') -eq $curShaArm) {
        Write-Log "$id : up to date ($curVer) - MSIs unchanged since last check (ETag/Last-Modified match)."
        return [pscustomobject]@{ Id = $id; Version = $curVer; Changed = $false }
    }

    $tmpDir = Join-Path ([IO.Path]::GetTempPath()) ("chocopkg-tw-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
    try {
        $cross = Join-Path $tmpDir 'TinyWall_x86.msi'
        $arm = Join-Path $tmpDir 'TinyWall_arm64.msi'
        Invoke-WebRequest -Uri $urlCross -OutFile $cross -UseBasicParsing -TimeoutSec 300 -ErrorAction Stop
        Invoke-WebRequest -Uri $urlArm -OutFile $arm -UseBasicParsing -TimeoutSec 300 -ErrorAction Stop
        $sha = (Get-FileHash -LiteralPath $cross -Algorithm SHA256).Hash
        $shaArm = (Get-FileHash -LiteralPath $arm -Algorithm SHA256).Hash
        $msiVer = Get-MsiProductVersion -MsiPath $cross
    } finally {
        if (Test-Path -LiteralPath $tmpDir) { Remove-Item -LiteralPath $tmpDir -Recurse -Force }
    }

    $v = ConvertTo-CompareVersion $msiVer
    $newVer = $v.ToString()
    if ($v.Revision -eq 0) { $newVer = "{0}.{1}.{2}" -f $v.Major, $v.Minor, $v.Build }

    # "changed" is decided by the artefacts themselves (checksums / URLs), never by comparing the MSI version
    # with the package version: the package version can legitimately be higher after a metadata-only bump
    # (e.g. adding an iconUrl), and GitHub Actions has no persisted state cache to short-circuit on.
    $changed = ($sha -ne $curSha) -or ($shaArm -ne $curShaArm) -or ($urlCross -ne $curUrl) -or ($urlArm -ne $curUrlArm)
    if ($changed -and (ConvertTo-CompareVersion $newVer) -le (ConvertTo-CompareVersion $curVer)) {
        $newVer = Get-NextRevisionVersion $curVer
        Write-Log "$id : artefact changed without an MSI version bump (MSI $msiVer) -> package revision $newVer" 'WARN'
    }

    if ($changed -and -not $CheckOnly) {
        Set-NuspecVersion -NuspecPath $nuspec -Version $newVer
        Set-NuspecReleaseNotes -NuspecPath $nuspec -Text ("Auto-generated by update.ps1: TinyWall MSI ProductVersion $msiVer, x86/x64 sha256 $sha, arm64 sha256 $shaArm.")
        Set-MetadataValue -File $ps1 -Name 'packageVersion' -Value $newVer
        Set-MetadataValue -File $ps1 -Name 'packageUrl' -Value $urlCross
        Set-MetadataValue -File $ps1 -Name 'packageSha256' -Value $sha
        Set-MetadataValue -File $ps1 -Name 'packageUrlArm64' -Value $urlArm
        Set-MetadataValue -File $ps1 -Name 'packageSha256Arm64' -Value $shaArm
    }
    if (-not $CheckOnly -and ($changed -or $stamp -ne (Get-OptionalProperty $state 'remoteStamp') -or $sha -ne (Get-OptionalProperty $state 'checksum') -or $shaArm -ne (Get-OptionalProperty $state 'checksumArm64'))) {
        Save-JsonFile -Path $stateFile -Data ([ordered]@{
            package          = $id
            version          = $newVer
            msiVersion       = $msiVer
            checksum         = $sha
            checksumArm64    = $shaArm
            remoteStamp      = $stamp
            checkedAt        = (Get-Date).ToString('o')
        })
    }

    if ($changed) {
        Write-Log "$id : update $curVer => $newVer (MSI $msiVer, sha256 $sha / arm64 $shaArm)"
    } else {
        Write-Log "$id : up to date ($curVer, MSI $msiVer, checksums unchanged)."
    }
    return [pscustomobject]@{ Id = $id; Version = $newVer; Changed = $changed }
}

# ---------------------------------------------------------------------------------------------------------
# Package refresh: universal-audio-volt-driver
# ---------------------------------------------------------------------------------------------------------

function Update-VoltDriver {
    $id = 'universal-audio-volt-driver'
    $pkgDir = Join-Path $Packages $id
    $ps1 = Join-Path $pkgDir 'tools\chocolateyinstall.ps1'
    $nuspec = Join-Path $pkgDir "$id.nuspec"
    $stateFile = Join-Path $pkgDir 'state.json'
    $sourceUrl = 'https://www.uaudio.com/apps/volt-control/win/installer'

    $curVer = Get-NuspecVersion $nuspec
    $curSha = Get-MetadataValue $ps1 'packageSha256'
    $curUrl = Get-MetadataValue $ps1 'packageUrl'
    $state = $null
    if (Test-Path -LiteralPath $stateFile) {
        try { $state = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json } catch { $state = $null }
    }

    $head = Get-WebHead -Uri $sourceUrl
    $finalUri = $head.FinalUri
    $m = [regex]::Match($finalUri, '/Volt_Control_(\d+)_(\d+)_(\d+)_(\d+)_Win\.zip$')
    if (-not $m.Success) { throw "Unexpected Volt installer location after redirect: $finalUri" }
    $newVer = "{0}.{1}.{2}.{3}" -f $m.Groups[1].Value, $m.Groups[2].Value, $m.Groups[3].Value, $m.Groups[4].Value
    $stamp = "{0}|{1}" -f $head.ETag, $head.LastModified
    if (-not $Force -and $stamp -ne '|' -and $state -and (Get-OptionalProperty $state 'remoteStamp') -eq $stamp -and
        (Get-OptionalProperty $state 'checksum') -eq $curSha -and (Get-OptionalProperty $state 'url') -eq $curUrl) {
        Write-Log "$id : up to date ($curVer) - installer unchanged since last check (ETag/Last-Modified match)."
        return [pscustomobject]@{ Id = $id; Version = $curVer; Changed = $false }
    }

    Write-Log "$id : downloading $finalUri to verify SHA256..."
    $newSha = Get-RemoteSha256 -Uri $finalUri
    # "changed" is decided by the artefact itself (checksum / URL), never by comparing the vendor version
    # with the package version: the package version can legitimately be higher after a metadata-only bump
    # (e.g. adding an iconUrl), and GitHub Actions has no persisted state cache to short-circuit on.
    $changed = ($newSha -ne $curSha) -or ($finalUri -ne $curUrl)

    if ($changed -and (ConvertTo-CompareVersion $newVer) -le (ConvertTo-CompareVersion $curVer)) {
        $newVer = Get-NextRevisionVersion $curVer
        Write-Log "$id : artefact changed without a version bump -> package revision $newVer" 'WARN'
    }

    if ($changed -and -not $CheckOnly) {
        Set-NuspecVersion -NuspecPath $nuspec -Version $newVer
        Set-NuspecReleaseNotes -NuspecPath $nuspec -Text ("Auto-generated by update.ps1: $finalUri (sha256 $newSha).")
        Set-MetadataValue -File $ps1 -Name 'packageVersion' -Value $newVer
        Set-MetadataValue -File $ps1 -Name 'packageUrl' -Value $finalUri
        Set-MetadataValue -File $ps1 -Name 'packageSha256' -Value $newSha
    }
    if (-not $CheckOnly -and ($changed -or $stamp -ne (Get-OptionalProperty $state 'remoteStamp') -or $newSha -ne (Get-OptionalProperty $state 'checksum') -or $finalUri -ne (Get-OptionalProperty $state 'url'))) {
        Save-JsonFile -Path $stateFile -Data ([ordered]@{
            package      = $id
            version      = $newVer
            url          = $finalUri
            checksum     = $newSha
            etag         = $head.ETag
            lastModified = $head.LastModified
            remoteStamp  = $stamp
            checkedAt    = (Get-Date).ToString('o')
        })
    }

    if ($changed) {
        Write-Log "$id : update $curVer => $newVer ($finalUri, sha256 $newSha)"
    } else {
        Write-Log "$id : up to date ($curVer, $finalUri, checksum unchanged)."
    }
    return [pscustomobject]@{ Id = $id; Version = $newVer; Changed = $changed }
}

# ---------------------------------------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------------------------------------

Write-Log ("=== update.ps1 start (InstallUpdates={0}, Force={1}, CheckOnly={2}) ===" -f $InstallUpdates, $Force, $CheckOnly)

$managed = @(
    [pscustomobject]@{ Id = 'bitdefender-maintained';            Fn = 'Update-BitdefenderMaintained' },
    [pscustomobject]@{ Id = 'tinywall-maintained';           Fn = 'Update-TinyWall' },
    [pscustomobject]@{ Id = 'universal-audio-volt-driver'; Fn = 'Update-VoltDriver' }
)

$changedIds = @()
foreach ($c in $managed) {
    try {
        $res = & $c.Fn
        if ($res.Changed) { $changedIds += $res.Id }
    } catch {
        $script:Failures += $c.Id
        Write-Log ("{0} : refresh failed: {1} @ {2}" -f $c.Id, $_.Exception.Message, (($_.InvocationInfo.PositionMessage -replace '\s+', ' ').Trim())) 'ERROR'
    }
}

function Invoke-Build {
    try {
        $packed = & (Join-Path $Root 'build.ps1') -OutputDirectory $Feed
        foreach ($p in @($packed)) { Write-Log ("packed {0} {1} -> {2}" -f $p.Id, $p.Version, $p.Package) }
    } catch {
        $script:Failures += 'build'
        Write-Log ("build.ps1 failed: {0}" -f $_.Exception.Message) 'ERROR'
    }
}

if (-not $CheckOnly) {
    if ($changedIds.Count -gt 0) {
        Write-Log ("definition(s) changed: {0} - re-packing packages into {1}" -f ($changedIds -join ', '), $Feed)
        Invoke-Build
    } else {
        # Keep the feed consistent with the definitions (fresh clone / missing nupkg / first run).
        $missing = $false
        foreach ($dir in @(Get-ChildItem -LiteralPath $Packages -Directory)) {
            $nuspecFile = @(Get-ChildItem -LiteralPath $dir.FullName -Filter '*.nuspec' -File)[0]
            $meta = ([xml](Get-Content -LiteralPath $nuspecFile.FullName -Raw)).package.metadata
            if (-not (Test-FeedHasPackage -Id ([string]$meta.id) -Version ([string]$meta.version))) { $missing = $true }
        }
        if ($missing) {
            Write-Log 'feed is missing a current package build - running build.ps1'
            Invoke-Build
        }
    }
}

if ($InstallUpdates -and -not $CheckOnly) {
    $installed = @{}
    $list = Invoke-Choco -Arguments @('list', '--limit-output')
    if ($list.ExitCode -eq 0) {
        foreach ($line in @($list.Output -split "`r?`n")) {
            $parts = $line.Trim() -split '\|'
            if ($parts.Count -ge 2 -and $parts[0]) { $installed[$parts[0].ToLowerInvariant()] = $parts[1] }
        }
    } else {
        Write-Log ("choco list failed (exit {0}): {1}" -f $list.ExitCode, ($list.Output -replace '\s+', ' ')) 'ERROR'
        $script:Failures += 'choco-list'
    }

    foreach ($c in $managed) {
        $id = $c.Id
        if (-not $installed.ContainsKey($id)) {
            Write-Log "$id : not installed - auto-upgrade skipped (it is managed as soon as it gets installed)."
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
}

if (-not $CheckOnly) {
    Invoke-BitdefenderExtrasCleanup
}

# Keep the log folder small (newest 30 runs).
try {
    $oldLogs = @(Get-ChildItem -LiteralPath $Logs -Filter 'update-*.log' -File | Sort-Object Name -Descending | Select-Object -Skip 30)
    foreach ($l in $oldLogs) { Remove-Item -LiteralPath $l.FullName -Force }
} catch {
    Write-Log "log pruning failed: $($_.Exception.Message)" 'WARN'
}

if ($script:Failures.Count -gt 0) {
    Write-Log ("=== update.ps1 finished with failures: {0} ===" -f ($script:Failures -join ', ')) 'ERROR'
    exit 1
}
Write-Log '=== update.ps1 finished OK ==='
exit 0
