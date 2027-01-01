$ErrorActionPreference = 'Stop'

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
            if ([string]$props.Publisher -ne 'Bitdefender') { continue }
            $name = [string]$props.DisplayName
            if ($name -notmatch '^Bitdefender (Antivirus Free|Total Security|Internet Security|Antivirus Plus|Security)\b' -and $name -ne 'Bitdefender Agent') { continue }
            $entries += [pscustomobject]@{
                DisplayName = $name
                IsAgent     = ($name -eq 'Bitdefender Agent')
                Uninstall   = [string]$props.UninstallString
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

    # Bitdefender's installer.exe understands /uninstall /silent (same switches its own ARP entry uses plus /silent).
    $arguments = ($existingArgs + ' /uninstall /silent').Trim()
    Write-Host "Uninstalling '$($Entry.DisplayName)': `"$exe`" $arguments"
    Start-ChocolateyProcessAsAdmin -Statements $arguments -ExeToRun $exe -ValidExitCodes @(0, 3010, 1641)
}

$entries = @(Get-BitdefenderUninstallEntries)
if ($entries.Count -eq 0) {
    Write-Host 'No Bitdefender Antivirus Free / Agent uninstall entries found - nothing to do.'
    return
}

# Uninstall the antivirus product first, then the Bitdefender Agent (the agent manages the product).
foreach ($entry in @($entries | Where-Object { -not $_.IsAgent })) {
    Invoke-BitdefenderUninstaller -Entry $entry
}

# Bitdefender's uninstallers can finish asynchronously (a helper process does the real work); wait until the
# product entry is really gone (max 3 minutes) before touching the agent.
$deadline = (Get-Date).AddMinutes(3)
while ((Get-Date) -lt $deadline) {
    $remaining = @(Get-BitdefenderUninstallEntries | Where-Object { -not $_.IsAgent })
    if ($remaining.Count -eq 0) { break }
    Start-Sleep -Seconds 5
}
$stillThere = @(Get-BitdefenderUninstallEntries | Where-Object { -not $_.IsAgent })
if ($stillThere.Count -gt 0) {
    Write-Warning ("Bitdefender uninstall still in progress or incomplete for: " + (($stillThere | ForEach-Object { $_.DisplayName }) -join ', '))
}

foreach ($entry in @($entries | Where-Object { $_.IsAgent })) {
    Invoke-BitdefenderUninstaller -Entry $entry
}

Write-Host 'Bitdefender Antivirus Free uninstall finished. A reboot may be required to release Bitdefender drivers.'
