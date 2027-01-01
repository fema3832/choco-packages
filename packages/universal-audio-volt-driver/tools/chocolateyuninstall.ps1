$ErrorActionPreference = 'Stop'

$extractRoot = Join-Path $env:ProgramData 'UAVoltDriver'
$stateFile   = Join-Path $extractRoot 'state.json'

function Get-OptionalProperty {
    param($Object, [Parameter(Mandatory = $true)][string]$Name)
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $null
}

function Get-InstalledMsiVersion {
    param([Parameter(Mandatory = $true)][string]$ProductCode)
    foreach ($root in @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
                        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall')) {
        $key = Join-Path $root $ProductCode
        if (Test-Path -LiteralPath $key) {
            $props = Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue
            $version = Get-OptionalProperty $props 'DisplayVersion'
            if ($version) { return [string]$version }
        }
    }
    return $null
}

if (Test-Path -LiteralPath $stateFile) {
    $state = $null
    try { $state = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json } catch { $state = $null }
    if ($state -and (Get-OptionalProperty $state 'installedByPackage') -eq $true -and (Get-OptionalProperty $state 'driverProductCode')) {
        $productCode = [string](Get-OptionalProperty $state 'driverProductCode')
        $stateVersion = [string](Get-OptionalProperty $state 'driverMsiVersion')
        if ($productCode -match '^\{[0-9A-Fa-f\-]+\}$') {
            # Only remove the driver this package installed. If UA Connect (or the user) upgraded it since then
            # (installed version newer than the one we installed), leave the newer driver in place.
            $installedVersion = Get-InstalledMsiVersion -ProductCode $productCode
            $removeDriver = $true
            if (-not $installedVersion) {
                $removeDriver = $false
                Write-Host "Universal Audio Volt Driver ($productCode) is not installed - nothing to remove."
            } elseif ($stateVersion) {
                try {
                    if ([version]$installedVersion -gt [version]$stateVersion) {
                        $removeDriver = $false
                        Write-Host "Installed Volt driver $installedVersion is newer than the version this package installed ($stateVersion) - leaving it in place."
                    }
                } catch {
                    Write-Warning "Could not compare driver versions '$installedVersion' / '$stateVersion': $($_.Exception.Message)"
                }
            }
            if ($removeDriver) {
                Write-Host "Removing $($state.driverProductName) $installedVersion ($productCode) - it was installed by this package."
                $msiLog = Join-Path $env:TEMP "$($env:ChocolateyPackageName).driver.uninstall.log"
                Start-ChocolateyProcessAsAdmin -Statements "/x $productCode /qn /norestart /l*v `"$msiLog`"" `
                    -ExeToRun 'msiexec' -ValidExitCodes @(0, 1605, 3010, 1641)
            }
        } else {
            Write-Warning "Unexpected product code '$productCode' in state.json - driver not removed."
        }
    } elseif ($state) {
        Write-Host 'Universal Audio Volt Driver was not installed by this package - leaving the driver in place.'
    }
}

if (Test-Path -LiteralPath $extractRoot) {
    Remove-Item -LiteralPath $extractRoot -Recurse -Force
    Write-Host "Removed extracted driver package folder '$extractRoot'."
}
