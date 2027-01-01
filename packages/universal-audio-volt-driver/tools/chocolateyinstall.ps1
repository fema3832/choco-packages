$ErrorActionPreference = 'Stop'

#region PACKAGE-METADATA (maintained by update.ps1; do not edit by hand)
$packageVersion   = '1.4.0.90'
$packageUrl       = 'https://builds.uaudio.com/apps/Volt_Control/Volt_Control_1_4_0_89_Win.zip'
$packageSha256    = 'EDA55EB40A0205E33D18342A77BDE49BE364E5F7C89CD72E240AD436D9D4EE04'
$packageSourceUrl = 'https://www.uaudio.com/apps/volt-control/win/installer'
#endregion

$extractRoot = Join-Path $env:ProgramData 'UAVoltDriver'
$stateFile   = Join-Path $extractRoot 'state.json'
$chocoHome   = $env:ChocolateyInstall
if (-not $chocoHome) { $chocoHome = 'C:\ProgramData\chocolatey' }
$sevenZip    = Join-Path $chocoHome 'tools\7z.exe'
if (-not (Test-Path -LiteralPath $sevenZip)) { throw "7-Zip not found at '$sevenZip' (shipped with Chocolatey)." }

function Get-MsiProperties {
    param([Parameter(Mandatory = $true)][string]$MsiPath)
    $installer = New-Object -ComObject WindowsInstaller.Installer
    $db = $installer.OpenDatabase($MsiPath, 0)
    $view = $db.OpenView('SELECT Property, Value FROM Property')
    [void]$view.Execute()
    $map = @{}
    while ($null -ne ($rec = $view.Fetch())) {
        $map[$rec.StringData(1)] = $rec.StringData(2)
    }
    [void]$view.Close()
    foreach ($com in @($view, $db, $installer)) {
        [void][Runtime.InteropServices.Marshal]::ReleaseComObject($com)
    }
    return $map
}

function Get-RegistryValue {
    param($Item, [Parameter(Mandatory = $true)][string]$Name)
    if ($null -eq $Item) { return '' }
    $prop = $Item.PSObject.Properties[$Name]
    if ($prop -and $null -ne $prop.Value) { return [string]$prop.Value }
    return ''
}

function Get-InstalledMsiVersion {
    param([Parameter(Mandatory = $true)][string]$ProductCode)
    foreach ($root in @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
                        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall')) {
        $key = Join-Path $root $ProductCode
        if (Test-Path -LiteralPath $key) {
            $props = Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue
            $displayVersion = Get-RegistryValue $props 'DisplayVersion'
            if ($displayVersion) { return $displayVersion }
        }
    }
    return $null
}

function Get-InstalledVoltDriverInfo {
    # Fallback for the case that a driver release uses a different MSI ProductCode than this MSI.
    $root = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    if (-not (Test-Path -LiteralPath $root)) { return $null }
    foreach ($key in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
        $p = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction SilentlyContinue
        if (-not $p) { continue }
        if ((Get-RegistryValue $p 'Publisher') -notmatch '^Universal Audio') { continue }
        if ((Get-RegistryValue $p 'DisplayName') -notmatch '^Universal Audio Volt Driver') { continue }
        return [pscustomobject]@{ ProductCode = [string]$key.PSChildName; Version = (Get-RegistryValue $p 'DisplayVersion') }
    }
    return $null
}

function Invoke-SevenZip {
    param([Parameter(Mandatory = $true)][string[]]$Arguments)
    & $sevenZip @Arguments | Out-Null
    if ($LASTEXITCODE -gt 1) { throw "7-Zip failed (exit code $LASTEXITCODE): $($Arguments -join ' ')" }
}

$isArm64 = ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') -or ($env:PROCESSOR_ARCHITEW6432 -eq 'ARM64')
$arch = 'x64'
if ($isArm64) { $arch = 'arm64' }

$tmp = Join-Path $env:TEMP ("UAVoltDriver-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
try {
    $zipName = Split-Path -Leaf $packageUrl
    $zipPath = Join-Path $tmp $zipName

    Write-Host "Downloading official Universal Audio Volt driver package: $packageUrl"
    Get-ChocolateyWebFile -PackageName $env:ChocolateyPackageName -FileFullPath $zipPath `
        -Url $packageUrl -Checksum $packageSha256 -ChecksumType 'sha256'

    $prevState = $null
    if (Test-Path -LiteralPath $stateFile) {
        try { $prevState = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json } catch { $prevState = $null }
    }

    # Rebuild our own extraction folder from scratch on every install/upgrade.
    if (Test-Path -LiteralPath $extractRoot) { Remove-Item -LiteralPath $extractRoot -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $extractRoot | Out-Null

    # 1) Official zip -> Volt_Control_<ver>_Win.exe (7z SFX)
    Invoke-SevenZip -Arguments @('x', "-o$extractRoot", '-y', $zipPath)
    Copy-Item -LiteralPath $zipPath -Destination (Join-Path $extractRoot $zipName) -Force
    $sfx = Get-ChildItem -LiteralPath $extractRoot -Filter 'Volt_Control_*.exe' -File | Select-Object -First 1
    if (-not $sfx) { throw "Volt_Control_*.exe not found in '$zipName'." }

    # 2) SFX -> <arch>\UniversalAudio_UsbAudio_v<ver>_<date>.msi (+ the other architecture)
    Invoke-SevenZip -Arguments @('x', "-o$extractRoot", '-y', $sfx.FullName)
    $msi = Get-ChildItem -LiteralPath (Join-Path $extractRoot $arch) -Filter '*.msi' -File -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $msi) { throw "No driver MSI found for architecture '$arch' inside '$($sfx.Name)'." }

    # 3) Extract the raw driver payload from the MSI (SetupFX packages its files as Binary streams listed
    #    in the PCK_EXTRACT_LIST property, plus three SetupFX configuration XMLs).
    $props = Get-MsiProperties -MsiPath $msi.FullName
    foreach ($required in @('ProductCode', 'ProductVersion', 'ProductName', 'PCK_EXTRACT_LIST', 'PCK_SETUP_LIST')) {
        if (-not $props.ContainsKey($required) -or [string]::IsNullOrWhiteSpace($props[$required])) {
            throw "MSI property '$required' missing in '$($msi.Name)' - unsupported driver package layout."
        }
    }
    $productCode = $props['ProductCode']
    $msiVersion  = $props['ProductVersion']
    $productName = $props['ProductName']

    # SetupFX property format: "K_NAME=value{::TLICAKVPDLMTR::}K_NAME2=value2{::TLICAKVPDLMTR::}..."
    $sep = '{::TLICAKVPDLMTR::}'
    $runtimePrefix = $null
    foreach ($token in ($props['PCK_SETUP_LIST'] -split [regex]::Escape($sep))) {
        if ($token -match '^K_PCK_TMPRPATH=(.+)$') { $runtimePrefix = $Matches[1] }
    }
    if (-not $runtimePrefix) { throw 'Could not determine runtime path prefix from PCK_SETUP_LIST.' }

    $binMap = @{}
    $binId = $null
    foreach ($token in ($props['PCK_EXTRACT_LIST'] -split [regex]::Escape($sep))) {
        if ($token -match '^K_BIN_ID=(pckfi_[A-Za-z0-9]+)$') {
            $binId = $Matches[1]
        } elseif ($token -match '^K_BIN_DST=(.+)$' -and $binId) {
            $dst = $Matches[1]
            if ($dst.StartsWith($runtimePrefix + '\')) {
                $relative = $dst.Substring($runtimePrefix.Length + 1)
                if ($relative -notmatch '(^|\\)\.\.(\\|$)') { $binMap[$binId] = $relative }
            }
            $binId = $null
        }
    }
    if ($binMap.Count -eq 0) { throw 'No driver files listed in PCK_EXTRACT_LIST.' }

    $msiDump = Join-Path $tmp 'msi'
    Invoke-SevenZip -Arguments @('x', "-o$msiDump", '-y', $msi.FullName)

    $driverRoot = Join-Path $extractRoot 'driver'
    foreach ($id in $binMap.Keys) {
        $src = Join-Path $msiDump ("Binary." + $id)
        if (-not (Test-Path -LiteralPath $src)) { throw "Binary stream '$id' missing from extracted MSI." }
        $dst = Join-Path $driverRoot $binMap[$id]
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dst) | Out-Null
        Copy-Item -LiteralPath $src -Destination $dst -Force
    }
    foreach ($xml in Get-ChildItem -LiteralPath $msiDump -Filter 'Binary.setup_*' -File) {
        $text = Get-Content -LiteralPath $xml.FullName -Raw -Encoding UTF8
        $name = 'tlsetupfx_apps.xml'
        if ($text -match 'ConfigFile="xml_files\.drv"' -and $text -match 'ConfigFile="xml_files\.apps"') { $name = 'tlsetupfx_main.xml' }
        elseif ($text -match 'ExecuteLegacyUninstall') { $name = 'tlsetupfx_drv.xml' }
        Copy-Item -LiteralPath $xml.FullName -Destination (Join-Path $driverRoot (Join-Path $arch $name)) -Force
    }

    $inf = Join-Path $driverRoot (Join-Path $arch 'UniversalAudioUsbAudio.inf')
    if (-not (Test-Path -LiteralPath $inf)) { throw "Extraction incomplete: '$inf' missing." }
    Write-Host "Extracted $($binMap.Count) driver files + setup XMLs to '$driverRoot\$arch'."

    # 4) Install the driver MSI only when needed (same MSI UA Connect installs).
    $installedVersion = Get-InstalledMsiVersion -ProductCode $productCode
    $sameProductInstalled = [bool]$installedVersion
    if (-not $installedVersion) {
        $other = Get-InstalledVoltDriverInfo
        if ($other) { $installedVersion = $other.Version }
    }
    $wasInstalledByPackage = [bool]($prevState -and $prevState.installedByPackage -eq $true)
    $installedByPackage = $false
    $needInstall = $true
    if ($installedVersion) {
        try {
            if ([version]$installedVersion -ge [version]$msiVersion) { $needInstall = $false }
        } catch {
            Write-Warning "Could not compare installed driver version '$installedVersion' with '$msiVersion': $($_.Exception.Message)"
        }
    }

    if ($needInstall) {
        Write-Host "Installing $productName $msiVersion (currently installed: $(if ($installedVersion) { $installedVersion } else { 'none' }))"
        $msiLog = Join-Path $env:TEMP "$($env:ChocolateyPackageName).driver.install.log"
        $msiArgs = "/qn /norestart /l*v `"$msiLog`""
        if ($sameProductInstalled) {
            # Same MSI ProductCode is already installed with an older version: this is a minor-upgrade style
            # reinstall, otherwise msiexec refuses with 1638 (another version is already installed).
            $msiArgs = "/qn /norestart REINSTALLMODE=vomus REINSTALL=ALL /l*v `"$msiLog`""
        }
        Install-ChocolateyInstallPackage -PackageName $env:ChocolateyPackageName -FileType 'msi' -File $msi.FullName `
            -SilentArgs $msiArgs -ValidExitCodes @(0, 3010, 1641)
        $installedByPackage = $true
    } else {
        Write-Host "$productName $installedVersion is already installed (package MSI version: $msiVersion) - driver installation skipped."
        if ($wasInstalledByPackage) { $installedByPackage = $true }
    }

    # 5) Persist state (used by the uninstall script and by update.ps1)
    $state = [ordered]@{
        packageVersion     = $packageVersion
        packageUrl         = $packageUrl
        packageSourceUrl   = $packageSourceUrl
        driverMsi          = $msi.Name
        driverMsiVersion   = $msiVersion
        driverProductCode  = $productCode
        driverProductName  = $productName
        installedByPackage = $installedByPackage
        extractedAt        = (Get-Date).ToString('o')
    }
    $state | ConvertTo-Json | Set-Content -LiteralPath $stateFile -Encoding UTF8

    Write-Host "Universal Audio Volt driver package extracted to '$extractRoot'."
    Write-Host "  Installer MSI : $arch\$($msi.Name)"
    Write-Host "  Raw driver    : driver\$arch\ (INF, CAT, SYS, DLL, CPL, setup XML)"
} finally {
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
}
