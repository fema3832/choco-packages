$ErrorActionPreference = 'Stop'

#region PACKAGE-METADATA (maintained by update.ps1; do not edit by hand)
$packageVersion     = '3.6.1'
$packageUrl         = 'https://tinywall.pados.hu/files/TinyWall_x86.msi'
$packageSha256      = '3F3BBDF2AEF4CDA3F18BD1EE7F4357A96B995FD78D98E8FD0889FD3BB592B453'
$packageUrlArm64    = 'https://tinywall.pados.hu/files/TinyWall_arm64.msi'
$packageSha256Arm64 = '3CC40D26CEF85340584A647F387E615D7066738EBC8743DADB0908897721663A'
#endregion

$isArm64 = ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') -or ($env:PROCESSOR_ARCHITEW6432 -eq 'ARM64')
$url = $packageUrl
$checksum = $packageSha256
if ($isArm64) {
    $url = $packageUrlArm64
    $checksum = $packageSha256Arm64
}

# The vendor MSI enforces two launch conditions: Windows 10 version 21H2 (build 19044) or newer, and
# .NET Framework 4.8 or later. Check the OS build first so unsupported systems (e.g. Windows Server 2019,
# build 17763, which the Chocolatey package verifier runs on) get an actionable message instead of a generic
# Windows Installer error 1603 from the MSI launch condition.
$osBuild = [Environment]::OSVersion.Version.Build
if ($osBuild -lt 19044) {
    throw ("TinyWall $packageVersion requires Windows 10 version 21H2 (build 19044) or newer (and .NET Framework 4.8); " +
           "this system is Windows build $osBuild, which the vendor MSI does not support.")
}

$packageArgs = @{
    packageName    = $env:ChocolateyPackageName
    fileType       = 'msi'
    url            = $url
    checksum       = $checksum
    checksumType   = 'sha256'
    silentArgs     = "/qn /norestart /l*v `"$env:TEMP\$($env:ChocolateyPackageName).$($env:chocolateyPackageVersion).MsiInstall.log`""
    validExitCodes = @(0, 3010, 1641)
}
Install-ChocolateyPackage @packageArgs
