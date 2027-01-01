$ErrorActionPreference = 'Stop'

function Get-RegistryValue {
    param($Item, [Parameter(Mandatory = $true)][string]$Name)
    if ($null -eq $Item) { return '' }
    $prop = $Item.PSObject.Properties[$Name]
    if ($prop -and $null -ne $prop.Value) { return [string]$prop.Value }
    return ''
}
function Get-BitdefenderUninstallEntries {
    $roots = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    $entries = @()
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        foreach ($key in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            $props = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction SilentlyContinue
            if (-not $props) { continue }
            if ((Get-RegistryValue $props 'Publisher') -notmatch '^Bitdefender') { continue }
            $name = Get-RegistryValue $props 'DisplayName'
            # Only what this package installs: Bitdefender Antivirus Free + the Bitdefender Agent. Other
            # Bitdefender products (paid editions, VPN, ...) are never touched here.
            if ($name -notmatch '^Bitdefender Antivirus Free\b' -and $name -ne 'Bitdefender Agent') { continue }
            $entries += [pscustomobject]@{
                DisplayName = $name
                IsAgent     = ($name -eq 'Bitdefender Agent')
                Uninstall   = Get-RegistryValue $props 'UninstallString'
            }
        }
    }
    return $entries
}

function Invoke-BitdefenderUninstaller {
    param([Parameter(Mandatory = $true)]$Entry)
    $uninstall = $Entry.Uninstall.Trim()
    if (-not $uninstall) { throw "No UninstallString recorded for '$($Entry.DisplayName)'." }

    $m = [regex]::Match($uninstall, '^\s*"([^"]+)"\s*(.*)$')
    if ($m.Success) {
        $exe = $m.Groups[1].Value
        $existingArgs = $m.Groups[2].Value.Trim()
    } else {
        $parts = $uninstall -split '\s+', 2
        $exe = $parts[0]
        $existingArgs = ''
        if ($parts.Count -gt 1) { $existingArgs = $parts[1].Trim() }
    }
    if (-not (Test-Path -LiteralPath $exe)) { throw "Bitdefender uninstaller not found: '$exe'" }

    # Bitdefender's installer.exe understands /uninstall /silent. The Agent entry already carries /uninstall,
    # the product entry carries /setup-folder:"CL-27-..." - add only what is missing.
    $extra = '/uninstall /silent'
    if ($existingArgs -match '(?i)(^|\s)/uninstall(\s|$)') { $extra = '/silent' }
    $arguments = ($existingArgs + ' ' + $extra).Trim()
    Write-Host "Uninstalling '$($Entry.DisplayName)': `"$exe`" $arguments"
    Start-ChocolateyProcessAsAdmin -Statements $arguments -ExeToRun $exe -ValidExitCodes @(0, 3010, 1641)
}

$entries = @(Get-BitdefenderUninstallEntries)
if ($entries.Count -eq 0) {
    Write-Host 'No Bitdefender Antivirus Free / Agent uninstall entries found - nothing to do.'
    return
}

# 1) Antivirus Free product first.
foreach ($entry in @($entries | Where-Object { -not $_.IsAgent })) {
    Invoke-BitdefenderUninstaller -Entry $entry
}

# Bitdefender's uninstaller can finish asynchronously (a helper process does the real work): wait until the
# product entry is gone (max 3 minutes). If it is still there, fail before touching the Agent - a half
# removed product without its Agent would be unmanaged.
$deadline = (Get-Date).AddMinutes(3)
while ((Get-Date) -lt $deadline) {
    $remaining = @(Get-BitdefenderUninstallEntries | Where-Object { -not $_.IsAgent })
    if ($remaining.Count -eq 0) { break }
    Start-Sleep -Seconds 5
}
$stillThere = @(Get-BitdefenderUninstallEntries | Where-Object { -not $_.IsAgent })
if ($stillThere.Count -gt 0) {
    throw ("Bitdefender Antivirus Free is still installed after the uninstall attempt (" + (($stillThere | ForEach-Object { $_.DisplayName }) -join ', ') + '); the Bitdefender Agent was left in place.')
}

# 2) Bitdefender Agent (manages the product) - only after the product is gone.
foreach ($entry in @($entries | Where-Object { $_.IsAgent })) {
    Invoke-BitdefenderUninstaller -Entry $entry
}

Write-Host 'Bitdefender Antivirus Free uninstall finished. A reboot may be required to release Bitdefender drivers.'
