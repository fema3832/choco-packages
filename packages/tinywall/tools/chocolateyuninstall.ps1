$ErrorActionPreference = 'Stop'

$key = Get-UninstallRegistryKey -SoftwareName 'TinyWall*' | Select-Object -First 1
if (-not $key) {
    Write-Host 'TinyWall is not installed (no uninstall registry key found) - nothing to do.'
    return
}

$productCode = [string]$key.PSChildName
if ($productCode -notmatch '^\{[0-9A-Fa-f\-]+\}$') {
    throw "Unexpected TinyWall uninstall registry key '$productCode' (expected an MSI product code)."
}

$msiLog = Join-Path $env:TEMP "$($env:ChocolateyPackageName).$($env:chocolateyPackageVersion).MsiUninstall.log"
Write-Host "Uninstalling TinyWall ($productCode)..."
Start-ChocolateyProcessAsAdmin -Statements "/x $productCode /qn /norestart /l*v `"$msiLog`"" `
    -ExeToRun 'msiexec' -ValidExitCodes @(0, 1605, 3010, 1641)
