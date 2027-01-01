$ErrorActionPreference = 'Stop'

$extractRoot = Join-Path $env:ProgramData 'UAVoltDriver'
$stateFile   = Join-Path $extractRoot 'state.json'

if (Test-Path -LiteralPath $stateFile) {
    $state = $null
    try { $state = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json } catch { $state = $null }
    if ($state -and $state.installedByPackage -eq $true -and $state.driverProductCode) {
        $productCode = [string]$state.driverProductCode
        if ($productCode -match '^\{[0-9A-Fa-f\-]+\}$') {
            Write-Host "Removing $($state.driverProductName) ($productCode) - it was installed by this package."
            $msiLog = Join-Path $env:TEMP "$($env:ChocolateyPackageName).driver.uninstall.log"
            Start-ChocolateyProcessAsAdmin -Statements "/x $productCode /qn /norestart /l*v `"$msiLog`"" `
                -ExeToRun 'msiexec' -ValidExitCodes @(0, 1605, 3010, 1641)
        } else {
            Write-Warning "Unexpected product code '$productCode' in state.json - driver not removed."
        }
    } elseif ($state) {
        Write-Host "Universal Audio Volt Driver was not installed by this package - leaving the driver in place."
    }
}

if (Test-Path -LiteralPath $extractRoot) {
    Remove-Item -LiteralPath $extractRoot -Recurse -Force
    Write-Host "Removed extracted driver package folder '$extractRoot'."
}
