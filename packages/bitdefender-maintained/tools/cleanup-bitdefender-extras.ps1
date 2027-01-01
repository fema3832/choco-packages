#Requires -Version 5.1
<#
.SYNOPSIS
Removes the Bitdefender extras that Bitdefender's own Agent installs next to Antivirus Free.

.DESCRIPTION
The bitdefender-maintained package only wants "Bitdefender Antivirus Free" + "Bitdefender Agent". Bitdefender's
Agent, however, pushes additional products after the product setup (e.g. Bitdefender VPN), and the embedded
SafePay module of the Bitdefender Security App is not needed either. This script removes them:

* every Programs-and-Features entry published by Bitdefender that is NOT "Bitdefender Antivirus Free*" or
  "Bitdefender Agent" is uninstalled with Bitdefender's own installer (/uninstall /silent); processes and
  services started from its folder (plus the known VPN services/driver) are stopped first and the leftover
  folder is deleted (folder operations only for folders below Program Files that are not one of the
  protected Bitdefender base folders);
* the SafePay module (C:\Program Files\Bitdefender\Bitdefender Security App\Safepay and
  C:\ProgramData\Bitdefender\Bitdefender Safepay) is removed. SafePay is embedded in the Bitdefender
  Security App and guarded by Bitdefender's self-protection: as long as self-protection is on, Bitdefender
  denies the deletion. The script then records the blocked attempt in
  C:\ProgramData\bitdefender-maintained\cleanup-state.json and does NOT touch the SafePay service again for 7 days
  (or until the folder changes), so the running antivirus is not disturbed on every daily run. After
  self-protection is switched off in Bitdefender (Settings > Protection), run this script manually (or wait
  for the retry) to delete SafePay.

The script is idempotent, prints one line per action (normal output, so callers can log it) and can be run
by the package install script, by update.ps1 (daily sweep) or manually in an elevated PowerShell.

.PARAMETER Force
Also retry the SafePay removal within the 7-day back-off window. Use it right after switching Bitdefender's
self-protection off.

.EXAMPLE
powershell -ExecutionPolicy Bypass -File cleanup-bitdefender-extras.ps1

.EXAMPLE
powershell -ExecutionPolicy Bypass -File cleanup-bitdefender-extras.ps1 -Force
#>
[CmdletBinding()]
param(
    [switch]$Force
)

$ErrorActionPreference = 'Stop'

$script:StateDir  = Join-Path $env:ProgramData 'bitdefender-maintained'
$script:StateFile = Join-Path $script:StateDir 'cleanup-state.json'

function Write-CleanupMessage {
    param([Parameter(Mandatory = $true)][string]$Message)
    Write-Output "[bitdefender-cleanup] $Message"
}

function Get-RegistryValue {
    param($Item, [Parameter(Mandatory = $true)][string]$Name)
    if ($null -eq $Item) { return '' }
    $prop = $Item.PSObject.Properties[$Name]
    if ($prop -and $null -ne $prop.Value) { return [string]$prop.Value }
    return ''
}

function Get-CleanupState {
    if (-not (Test-Path -LiteralPath $script:StateFile)) { return $null }
    try { return (Get-Content -LiteralPath $script:StateFile -Raw | ConvertFrom-Json) } catch { return $null }
}

function Save-CleanupState {
    param([Parameter(Mandatory = $true)]$State)
    try {
        if (-not (Test-Path -LiteralPath $script:StateDir)) { New-Item -ItemType Directory -Force -Path $script:StateDir | Out-Null }
        $State | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $script:StateFile -Encoding UTF8
    } catch {
        Write-CleanupMessage "WARNING: could not write cleanup state '$($script:StateFile)': $($_.Exception.Message)"
    }
}

function Get-BitdefenderArpEntries {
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

function Test-KeepBitdefenderEntry {
    param([Parameter(Mandatory = $true)]$Entry)
    # What bitdefender-maintained wants to keep: the antivirus product itself and the Bitdefender Agent.
    return ($Entry.DisplayName -match '^Bitdefender (Antivirus Free|Agent)\b')
}

function Test-SafeToTouchFolder {
    # InstallLocation comes from the registry of an extra product. Only allow folder operations for a folder
    # below Program Files that is NOT a Bitdefender base folder (or an ancestor of one).
    param([string]$Folder)
    if (-not $Folder) { return $false }
    $full = $Folder.TrimEnd('\')
    $programDirs = @($env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ }
    $belowProgramFiles = $false
    foreach ($pf in $programDirs) {
        if ($full.StartsWith($pf.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { $belowProgramFiles = $true }
    }
    if (-not $belowProgramFiles) { return $false }

    $protected = @(
        (Join-Path $env:ProgramFiles 'Bitdefender'),
        (Join-Path $env:ProgramFiles 'Bitdefender\Bitdefender Security'),
        (Join-Path $env:ProgramFiles 'Bitdefender\Bitdefender Security App'),
        (Join-Path $env:ProgramFiles 'Bitdefender Agent'),
        (Join-Path $env:ProgramData 'Bitdefender'),
        (Join-Path $env:ProgramData 'Bitdefender Agent')
    )
    foreach ($p in $protected) {
        if ($full -ieq $p.TrimEnd('\')) { return $false }
        if ($p.StartsWith($full + '\', [StringComparison]::OrdinalIgnoreCase)) { return $false }
    }
    return $true
}

function Get-BitdefenderUninstaller {
    # Bitdefender products ship their uninstaller as <product folder>\installer\installer.exe and register the
    # shared C:\Program Files\Common Files\Bitdefender\SetupInformation\CL-xx-...\installer.exe as ARP entry.
    param([Parameter(Mandatory = $true)]$Entry)
    $candidates = @()
    if ($Entry.InstallLocation) { $candidates += (Join-Path $Entry.InstallLocation 'installer\installer.exe') }
    if ($Entry.UninstallString) {
        $m = [regex]::Match($Entry.UninstallString, '^\s*"([^"]+)"')
        if ($m.Success) {
            $candidates += $m.Groups[1].Value
        } else {
            $candidates += (($Entry.UninstallString.Trim() -split '\s+')[0])
        }
    }
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) { return $c }
    }
    $setupRoot = Join-Path $env:ProgramFiles 'Common Files\Bitdefender\SetupInformation'
    if (Test-Path -LiteralPath $setupRoot) {
        foreach ($dir in @(Get-ChildItem -LiteralPath $setupRoot -Directory -ErrorAction SilentlyContinue)) {
            $candidate = Join-Path $dir.FullName 'installer.exe'
            if (Test-Path -LiteralPath $candidate) { return $candidate }
        }
    }
    return $null
}

function Stop-BitdefenderFolderProcesses {
    param([string]$Folder)
    if (-not $Folder) { return }
    $prefix = $Folder.TrimEnd('\') + '\'
    foreach ($proc in @(Get-Process -ErrorAction SilentlyContinue)) {
        $path = $null
        try { $path = $proc.Path } catch { $path = $null }
        if ($path -and $path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
            Write-CleanupMessage "stopping process $($proc.ProcessName) (pid $($proc.Id))"
            Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        }
    }
}

function Remove-BitdefenderFolderServices {
    param([string]$Folder)
    if (-not $Folder) { return }
    $prefix = $Folder.TrimEnd('\') + '\'
    $services = @(Get-CimInstance Win32_Service -ErrorAction SilentlyContinue | Where-Object {
            $_.PathName -and ($_.PathName -replace '"', '').StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
        })
    foreach ($svc in $services) {
        Write-CleanupMessage "stopping and deleting service $($svc.Name)"
        Stop-Service -Name $svc.Name -Force -ErrorAction SilentlyContinue
        & sc.exe delete $svc.Name 2>$null | Out-Null
    }
}

function Remove-BitdefenderExtraProduct {
    param([Parameter(Mandatory = $true)]$Entry)
    Write-CleanupMessage "uninstalling extra Bitdefender product: $($Entry.DisplayName)"
    $folder = $Entry.InstallLocation
    $safeFolder = $false
    if ($folder -and (Test-SafeToTouchFolder $folder)) {
        $safeFolder = $true
    } elseif ($folder) {
        Write-CleanupMessage "WARNING: refusing folder operations on '$folder' (not a dedicated product folder); only the uninstaller is run."
    }

    # Bitdefender VPN registers a kernel driver + service outside its install folder; stop them first.
    foreach ($svcName in @('bdvpn_callout', 'bdvpnservice')) {
        if (Get-Service -Name $svcName -ErrorAction SilentlyContinue) {
            Write-CleanupMessage "stopping and deleting service $svcName"
            Stop-Service -Name $svcName -Force -ErrorAction SilentlyContinue
            & sc.exe delete $svcName 2>$null | Out-Null
        }
    }
    if ($safeFolder) {
        Remove-BitdefenderFolderServices -Folder $folder
        Stop-BitdefenderFolderProcesses -Folder $folder
    }

    $uninstaller = Get-BitdefenderUninstaller -Entry $Entry
    if (-not $uninstaller) {
        Write-CleanupMessage "WARNING: no Bitdefender uninstaller found for '$($Entry.DisplayName)' - install it manually via Apps & Features."
        return
    }
    $p = Start-Process -FilePath $uninstaller -ArgumentList '/uninstall', '/silent' -Wait -PassThru -ErrorAction SilentlyContinue
    if ($p) { Write-CleanupMessage "uninstaller exit code: $($p.ExitCode)" }

    # The Bitdefender uninstallers can finish asynchronously: wait until the entry is gone (max 90 s).
    $deadline = (Get-Date).AddSeconds(90)
    while ((Get-Date) -lt $deadline) {
        $still = @(Get-BitdefenderArpEntries | Where-Object { $_.DisplayName -eq $Entry.DisplayName })
        if ($still.Count -eq 0) { break }
        Start-Sleep -Seconds 3
    }
    $remaining = @(Get-BitdefenderArpEntries | Where-Object { $_.DisplayName -eq $Entry.DisplayName })
    if ($remaining.Count -gt 0) {
        Write-CleanupMessage "WARNING: '$($Entry.DisplayName)' is still listed after uninstall"
        return
    }

    if ($safeFolder) {
        Start-Sleep -Seconds 2
        Stop-BitdefenderFolderProcesses -Folder $folder
        if (Test-Path -LiteralPath $folder) {
            try {
                Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction Stop
                Write-CleanupMessage "removed leftover folder $folder"
            } catch {
                Write-CleanupMessage "WARNING: could not remove leftover folder '$folder': $($_.Exception.Message)"
            }
        }
    }
    Write-CleanupMessage "removed $($Entry.DisplayName)"
}

function Get-SafepayStamp {
    param([string]$SafepayDir, [string]$DataDir)
    $parts = @()
    foreach ($dir in @($SafepayDir, $DataDir)) {
        if (Test-Path -LiteralPath $dir) {
            $item = Get-Item -LiteralPath $dir -ErrorAction SilentlyContinue
            if ($item) { $parts += ("{0}:{1}" -f $item.Name, $item.LastWriteTimeUtc.Ticks) }
        } else {
            $parts += 'missing'
        }
    }
    return ($parts -join '|')
}

function Remove-BitdefenderSafepay {
    $appDir = Join-Path $env:ProgramFiles 'Bitdefender\Bitdefender Security App'
    $safepayDir = Join-Path $appDir 'Safepay'
    $dataDir = Join-Path $env:ProgramData 'Bitdefender\Bitdefender Safepay'
    if (-not (Test-Path -LiteralPath $safepayDir) -and -not (Test-Path -LiteralPath $dataDir)) { return }

    $stamp = Get-SafepayStamp -SafepayDir $safepayDir -DataDir $dataDir
    $state = Get-CleanupState
    $previous = $null
    if ($state) { $previous = $state.PSObject.Properties['safepay'] }
    if (-not $Force -and $previous -and $previous.Value) {
        $blocked = $previous.Value.PSObject.Properties['blocked']
        $oldStamp = $previous.Value.PSObject.Properties['stamp']
        $lastAttempt = $previous.Value.PSObject.Properties['lastAttempt']
        if ($blocked -and $blocked.Value -eq $true -and $oldStamp -and $oldStamp.Value -eq $stamp -and $lastAttempt -and $lastAttempt.Value) {
            $attempted = [datetime]::MinValue
            if ([datetime]::TryParse([string]$lastAttempt.Value, [ref]$attempted)) {
                if (((Get-Date) - $attempted).TotalDays -lt 7) {
                    Write-CleanupMessage 'SafePay removal is still blocked by Bitdefender self-protection (attempted recently) - skipping to avoid disturbing the antivirus. Switch self-protection off in Bitdefender (Settings > Protection) and run this script manually with -Force, or wait for the weekly retry.'
                    return
                }
            }
        }
    }

    Write-CleanupMessage 'trying to remove the embedded Bitdefender SafePay module'
    $svc = Get-Service -Name 'BDSafepaySrv' -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -ne 'Stopped') {
        # The service binary lives in the SafePay folder, so it has to be stopped before the folder can go.
        Stop-Service -Name 'BDSafepaySrv' -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
    }
    Stop-BitdefenderFolderProcesses -Folder $safepayDir

    $blocked = $false
    foreach ($dir in @($safepayDir, $dataDir)) {
        if (Test-Path -LiteralPath $dir) {
            try {
                Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction Stop
                Write-CleanupMessage "removed $dir"
            } catch {
                $blocked = $true
                Write-CleanupMessage "WARNING: could not remove '$dir': $($_.Exception.Message)"
            }
        }
    }

    if ($blocked) {
        Write-CleanupMessage "SafePay is embedded in the Bitdefender Security App and protected by Bitdefender's self-protection - it can only be removed after switching self-protection off in Bitdefender (Settings > Protection) and running this script again."
        if ($svc) { Start-Service -Name 'BDSafepaySrv' -ErrorAction SilentlyContinue }
    }

    $newState = [ordered]@{}
    if ($state) {
        foreach ($p in $state.PSObject.Properties) { $newState[$p.Name] = $p.Value }
    }
    $newState['safepay'] = [ordered]@{
        blocked     = $blocked
        stamp       = $stamp
        lastAttempt = (Get-Date).ToString('o')
    }
    Save-CleanupState -State $newState
}

$extras = @(Get-BitdefenderArpEntries | Where-Object { -not (Test-KeepBitdefenderEntry $_) })
if ($extras.Count -eq 0) {
    Write-CleanupMessage 'no extra Bitdefender products found.'
} else {
    foreach ($entry in $extras) {
        try {
            Remove-BitdefenderExtraProduct -Entry $entry
        } catch {
            Write-CleanupMessage "WARNING: failed to remove '$($entry.DisplayName)': $($_.Exception.Message)"
        }
    }
}

try {
    Remove-BitdefenderSafepay
} catch {
    Write-CleanupMessage "WARNING: SafePay cleanup failed: $($_.Exception.Message)"
}
