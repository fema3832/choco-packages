$ErrorActionPreference = 'Stop'

#region PACKAGE-METADATA (maintained by update.ps1; do not edit by hand)
$packageVersion = '2026.12.18'
$packageUrl     = 'https://download.bitdefender.com/windows/installer/en-us/bitdefender_avfree.exe'
$packageSha256  = '3D730DDE89E94CA5A218B87401396EB825172FBFBAF52587E264432EA7D1A465'
#endregion

$toolsDir       = Split-Path -Parent $MyInvocation.MyCommand.Definition
$cleanupScript  = Join-Path $toolsDir 'cleanup-bitdefender-extras.ps1'
$uninstallRoots = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
)

function Get-RegistryValue {
    param($Item, [Parameter(Mandatory = $true)][string]$Name)
    if ($null -eq $Item) { return '' }
    $prop = $Item.PSObject.Properties[$Name]
    if ($prop -and $null -ne $prop.Value) { return [string]$prop.Value }
    return ''
}

function Get-BitdefenderArpEntries {
    foreach ($root in $uninstallRoots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        foreach ($key in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            $p = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction SilentlyContinue
            if (-not $p) { continue }
            if ((Get-RegistryValue $p 'Publisher') -notmatch '^Bitdefender') { continue }
            $displayName = Get-RegistryValue $p 'DisplayName'
            if (-not $displayName) { continue }
            [pscustomobject]@{
                DisplayName     = $displayName
                InstallLocation = Get-RegistryValue $p 'InstallLocation'
                UninstallString = Get-RegistryValue $p 'UninstallString'
            }
        }
    }
}

function Test-BitdefenderAvFreeInstalled {
    $entries = @(Get-BitdefenderArpEntries | Where-Object { $_.DisplayName -match '^Bitdefender Antivirus Free\b' })
    return ($entries.Count -gt 0)
}

function Get-BitdefenderSetupProcesses {
    # Bitdefender's kit returns after installing the Agent; the Antivirus Free product setup (installer.exe,
    # window "Bitdefender Install Window") is then started by the Agent in the logged-on user's session and
    # runs for several minutes. (The sign-in window ProductAgentUI is not part of the setup.)
    $found = @()
    $candidates = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '^(installer|agent_launcher|bddeploy|setuppackage)$' })
    foreach ($proc in $candidates) {
        $path = $null
        try { $path = $proc.Path } catch { $path = $null }
        $title = ''
        try { $title = [string]$proc.MainWindowTitle } catch { $title = '' }
        if (($path -and $path -match '\\Bitdefender') -or $title -match '^Bitdefender') { $found += $proc }
    }
    return $found
}

$alreadyInstalled = Test-BitdefenderAvFreeInstalled

$packageArgs = @{
    packageName    = $env:ChocolateyPackageName
    fileType       = 'exe'
    url            = $packageUrl
    checksum       = $packageSha256
    checksumType   = 'sha256'
    silentArgs     = '/silent'
    validExitCodes = @(0, 3010, 1641)
}
Install-ChocolateyPackage @packageArgs

# --- The Bitdefender kit is asynchronous: it silently installs the Bitdefender Agent and then the Antivirus
# --- Free product setup runs in the logged-on user's session (a few minutes) while the Agent may push extra
# --- products (e.g. Bitdefender VPN). Wait for the setup, then remove everything except Antivirus Free + Agent.
$productReady = $alreadyInstalled
if (-not $alreadyInstalled) {
    # Bitdefender Antivirus Free is a consumer product for Windows 10/11 desktops: the product setup needs an
    # interactive desktop session. On Windows Server or in a non-interactive session (e.g. the Chocolatey
    # package verifier's container) the kit's silent part (Bitdefender Agent) installs and the product setup
    # never completes - do not wait for it or fail the install there.
    $productType = 1
    try { $productType = [int](Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).ProductType } catch { $productType = 1 }
    $sessionId = 0
    try { $sessionId = [int](Get-Process -Id $PID).SessionId } catch { $sessionId = 0 }
    $interactive = ([Environment]::UserInteractive -and ($sessionId -ne 0))
    $supportedDesktop = (($productType -eq 1) -and $interactive)

    if (-not $supportedDesktop) {
        Write-Warning ("Bitdefender Antivirus Free supports Windows 10/11 desktops with an interactive session only (Windows ProductType={0}, interactive session={1}). Only the Bitdefender Agent was installed by the kit here; the Antivirus Free product setup is started by Bitdefender asynchronously when such a session is available." -f $productType, $interactive)
    } else {
        Write-Host 'Waiting for the Bitdefender Antivirus Free product setup to finish (it runs in the background of your session and takes a few minutes)...'
        $deadline = (Get-Date).AddMinutes(12)
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 5
            if ((Test-BitdefenderAvFreeInstalled) -and (@(Get-BitdefenderSetupProcesses).Count -eq 0)) {
                $productReady = $true
                break
            }
        }
        if (-not (Test-BitdefenderAvFreeInstalled)) {
            # Only the Agent got installed. After a previous Bitdefender uninstall the Agent defers the product
            # setup until the pending file renames / driver state are cleared by a reboot. Fail loudly instead of
            # letting Chocolatey report a successful install without the antivirus product.
            throw ('Bitdefender Antivirus Free product setup did not finish within 12 minutes - only the Bitdefender Agent is installed. ' +
                   'After a previous Bitdefender uninstall a reboot is usually required before reinstalling: reboot, then run "choco install bitdefender-maintained -y --force".')
        }
        Write-Host 'Bitdefender Antivirus Free product setup finished.'
        Start-Sleep -Seconds 45   # short grace period for the Agent's extra-product pushes
    }
}

if (Test-Path -LiteralPath $cleanupScript) {
    & $cleanupScript | ForEach-Object { Write-Host $_ }
    if ($productReady) {
        # Second pass after a short settle window, in case the Agent pushed an extra product late.
        Start-Sleep -Seconds 45
        & $cleanupScript | ForEach-Object { Write-Host $_ }
    }
} else {
    Write-Warning "Bitdefender extras cleanup script not found: $cleanupScript"
}
