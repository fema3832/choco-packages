$ErrorActionPreference = 'Stop'

#region PACKAGE-METADATA (maintained by update.ps1; do not edit by hand)
$packageVersion = '2026.12.18'
$packageUrl     = 'https://download.bitdefender.com/windows/installer/en-us/bitdefender_avfree.exe'
$packageSha256  = '3D730DDE89E94CA5A218B87401396EB825172FBFBAF52587E264432EA7D1A465'
#endregion

$packageArgs = @{
    packageName    = $env:ChocolateyPackageName
    fileType       = 'exe'
    url            = $packageUrl
    checksum       = $packageSha256
    checksumType   = 'sha256'
    softwareName   = 'Bitdefender Antivirus Free*'
    silentArgs     = '/silent'
    validExitCodes = @(0, 3010, 1641)
}
Install-ChocolateyPackage @packageArgs
