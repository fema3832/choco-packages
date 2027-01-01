#Requires -Version 5.1
<#
.SYNOPSIS
Removes the Bitdefender extras that Bitdefender's own Agent installs next to Antivirus Free.

.DESCRIPTION
The bitdefender-free package only wants "Bitdefender Antivirus Free" + "Bitdefender Agent". Bitdefender's
Agent, however, pushes additional products after the product setup (e.g. Bitdefender VPN), and the embedded
SafePay module of the Bitdefender Security App is not needed either. This script removes them:

* every Programs-and-Features entry published by Bitdefender that is NOT "Bitdefender Antivirus Free*" or
  "Bitdefender Agent" is uninstalled with the product's own installer.exe /uninstall /silent; processes and
  services started from its folder (plus the known VPN services/driver) are stopped first and the leftover
  folder is deleted;
* the SafePay module (C:\Program Files\Bitdefender\Bitdefender Security App\Safepay and
  C:\ProgramData\Bitdefender\Bitdefender Safepay) is removed. SafePay is embedded in the Bitdefender
  Security App and guarded by Bitdefender's self-protection: as long as self-protection is on, Bitdefender
  denies the deletion (the script then logs a warning and leaves the service running). After self-protection
  is switched off in Bitdefender (Settings > Protection), the next run (install, daily update or manual)
  removes it.

The script is idempotent, prints one line per action (normal output, so callers can log it) and can be run
by the package install script, by update.ps1 (daily sweep) or manually in an elevated PowerShell.

.EXAMPLE
powershell -ExecutionPolicy Bypass -File cleanup-bitdefender-extras.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Get-RegistryValue {
    param($Item, [Parameter(Mandatory = $true)][string]$Name)
    if ($null -eq $Item) { return '' }
    $prop = $Item.PSObject.Properties[$Name]
    if ($prop -and $null -ne $prop.Value) { return [string]$prop.Value }
    return ''
}
function Write-CleanupMessage {
    param([Parameter(Mandatory = $true)][string]$Message)
    Write-Output "[bitdefender-cleanup] $Message"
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
    # What bitdefender-free wants to keep: the antivirus product itself and the Bitdefender Agent.
    return ($Entry.DisplayName -match '^Bitdefender (Antivirus Free|Agent)\b')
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

    # Bitdefender VPN registers a kernel driver + service outside its install folder; stop them first.
    foreach ($svcName in @('bdvpn_callout', 'bdvpnservice')) {
        if (Get-Service -Name $svcName -ErrorAction SilentlyContinue) {
            Write-CleanupMessage "stopping and deleting service $svcName"
            Stop-Service -Name $svcName -Force -ErrorAction SilentlyContinue
            & sc.exe delete $svcName 2>$null | Out-Null
        }
    }
    Remove-BitdefenderFolderServices -Folder $folder
    Stop-BitdefenderFolderProcesses -Folder $folder

    $uninstaller = $null
    if ($folder) {
        $candidate = Join-Path $folder 'installer\installer.exe'
        if (Test-Path -LiteralPath $candidate) { $uninstaller = $candidate }
    }
    if (-not $uninstaller -and $Entry.UninstallString) {
        $m = [regex]::Match($Entry.UninstallString, '^\s*"([^"]+)"')
        if ($m.Success -and (Test-Path -LiteralPath $m.Groups[1].Value)) { $uninstaller = $m.Groups[1].Value }
    }

    if ($uninstaller) {
        $p = Start-Process -FilePath $uninstaller -ArgumentList '/uninstall', '/silent' -Wait -PassThru -ErrorAction SilentlyContinue
        if ($p) { Write-CleanupMessage "uninstaller exit code: $($p.ExitCode)" }
    } else {
        Write-CleanupMessage "WARNING: no Bitdefender uninstaller found for '$($Entry.DisplayName)'"
    }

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

    Start-Sleep -Seconds 2
    Stop-BitdefenderFolderProcesses -Folder $folder
    if ($folder -and (Test-Path -LiteralPath $folder)) {
        try {
            Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction Stop
            Write-CleanupMessage "removed leftover folder $folder"
        } catch {
            Write-CleanupMessage "WARNING: could not remove leftover folder '$folder': $($_.Exception.Message)"
        }
    }
    Write-CleanupMessage "removed $($Entry.DisplayName)"
}

function Remove-BitdefenderSafepay {
    $appDir = Join-Path $env:ProgramFiles 'Bitdefender\Bitdefender Security App'
    $safepayDir = Join-Path $appDir 'Safepay'
    $dataDir = Join-Path $env:ProgramData 'Bitdefender\Bitdefender Safepay'
    if (-not (Test-Path -LiteralPath $safepayDir) -and -not (Test-Path -LiteralPath $dataDir)) { return }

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
        Write-CleanupMessage "SafePay is embedded in the Bitdefender Security App and protected by Bitdefender's self-protection - it can only be removed after switching self-protection off in Bitdefender (Settings > Protection)."
        if ($svc) { Start-Service -Name 'BDSafepaySrv' -ErrorAction SilentlyContinue }
    }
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
