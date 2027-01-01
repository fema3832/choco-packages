# choco-packages

Three self-maintaining [Chocolatey](https://chocolatey.org/) packages in one repository, built and kept
up to date straight from the vendors' official download sources:

| Package id | Software | Vendor artefact | Version source |
|---|---|---|---|
| `bitdefender-free` | Bitdefender Antivirus Free | `download.bitdefender.com/windows/installer/en-us/bitdefender_avfree.exe` | HTTP `Last-Modified` date (`yyyy.M.d`) + SHA256 |
| `universal-audio-volt-driver` | Universal Audio Volt USB audio driver (extraction + conditional install) | `uaudio.com/apps/volt-control/win/installer` → `builds.uaudio.com/apps/Volt_Control/Volt_Control_<v>_Win.zip` | version in the file name + SHA256 |
| `tinywall` | TinyWall firewall | `tinywall.pados.hu/files/TinyWall_x86.msi` (+ `TinyWall_arm64.msi`) | MSI `ProductVersion` + SHA256 |

No binaries are stored in this repository: every package downloads the vendor's official file at install
time with a pinned URL and SHA256 checksum.

## Repository layout

```
packages/<id>/<id>.nuspec            package manifest (version is bumped by update.ps1)
packages/<id>/tools/chocolateyinstall.ps1   install logic + PACKAGE-METADATA block (url / checksum / version)
packages/<id>/tools/chocolateyuninstall.ps1 clean uninstall
packages/bitdefender-free/state.json        ETag / Last-Modified cache for the online kit
build.ps1                            packs every package into feed\ (local Chocolatey source)
update.ps1                           checks vendors for new versions, rewrites metadata, re-packs, optionally upgrades
install-schedule.ps1                 registers the local Chocolatey source + the daily auto-update task (elevated)
feed/                                built .nupkg files (git-ignored)
logs/                                update logs, newest 30 kept (git-ignored)
```

## Install / use

Requirements: Windows 10/11, PowerShell 5.1+, Chocolatey 2.x (`choco`), an elevated prompt for
`install-schedule.ps1` and `choco install`.

```powershell
# 1. clone (or copy) the repository, e.g. to %USERPROFILE%\choco-packages
# 2. register local source + daily auto-update task (elevated)
powershell -ExecutionPolicy Bypass -File .\install-schedule.ps1

# 3. install packages from the local feed
choco install universal-audio-volt-driver -y
choco install tinywall -y                    # read the TinyWall note below first!
choco install bitdefender-free -y            # read the Bitdefender note below first!
```

`install-schedule.ps1` adds the Chocolatey source `choco-packages` → `.\feed`, so `choco install <id>` /
`choco upgrade <id>` find the packages without `--source`. Remove everything again with
`.\install-schedule.ps1 -Uninstall` (elevated).

## Auto-update

`update.ps1` (what the scheduled task `ChocoPackages-AutoUpdate` runs daily at 03:30 as `SYSTEM`, and
catches up after a missed run):

1. resolves the latest vendor artefact for each package:
   - `bitdefender-free`: `HEAD` on the kit URL → `ETag`/`Last-Modified`; only when they changed it downloads
     the kit and compares the SHA256; a new hash produces a new date version (`yyyy.M.d`, or `.1`, `.2`, …
     when the same date changes again);
   - `tinywall`: downloads both MSIs, reads the MSI `ProductVersion` (package version `x.y.z`) and hashes them;
   - `universal-audio-volt-driver`: resolves the redirect chain of the official installer link to
     `Volt_Control_<a_b_c_d>_Win.zip`, version `a.b.c.d`, downloads it and hashes it when it changed;
2. on any change rewrites the nuspec `<version>` and the `PACKAGE-METADATA` block of `tools\chocolateyinstall.ps1`
   and re-packs all packages into `feed\` (`build.ps1`, also called directly to (re)build the feed);
3. with `-InstallUpdates` runs `choco upgrade <id> -y --source .\feed` for every managed package that is
   installed (packages that are not installed are skipped — they are picked up automatically once installed).

Manual runs:

```powershell
powershell -ExecutionPolicy Bypass -File .\update.ps1 -CheckOnly          # report only, change nothing
powershell -ExecutionPolicy Bypass -File .\update.ps1 -Force              # re-download / re-hash vendors
powershell -ExecutionPolicy Bypass -File .\update.ps1 -InstallUpdates     # refresh + upgrade installed packages (elevated)
```

Logs land in `logs\update-<timestamp>.log`. Inspect / trigger the task (elevated):
`Get-ScheduledTask ChocoPackages-AutoUpdate`, `Get-ScheduledTaskInfo ChocoPackages-AutoUpdate`,
`Start-ScheduledTask ChocoPackages-AutoUpdate`.

Notes:

- The updater needs internet access. If **TinyWall** is installed, whitelist `powershell.exe` in TinyWall
  (or allow the task another way) so the SYSTEM-scheduled updater can download; otherwise the task log will
  show the failed downloads.
- `choco upgrade` only ever installs a higher version than the installed one; the feed keeps only the newest
  `.nupkg` per package id.

## Package notes

### universal-audio-volt-driver (extraction)

Downloads the official Volt installer package (the same `Volt_Control_<ver>_Win.zip` UA Connect downloads),
verifies its SHA256 and extracts it into `C:\ProgramData\UAVoltDriver`:

```
C:\ProgramData\UAVoltDriver\
  state.json                          package / driver state (used by upgrade + uninstall)
  Volt_Control_<ver>_Win.zip          official download
  Volt_Control_<ver>_Win.exe          official UniversalAudio_UsbAudio self-extracting installer
  x64\UniversalAudio_UsbAudio_v<...>.msi   driver MSI (SetupFX package)
  arm64\UniversalAudio_UsbAudio_v<...>.msi
  driver\x64\                         raw driver payload extracted from the MSI:
                                      INF / CAT / SYS / DLL / CPL / strings / custom.ini / tlsetupfx_*.xml
```

* If the driver MSI (`Universal Audio Volt Driver`, product code read from the MSI) is missing or older than
  the extracted MSI, the MSI is installed silently with `msiexec /qn /norestart` — the same package UA
  Connect installs. If the same or a newer driver is already present (e.g. installed by UA Connect), only
  the extraction is done.
* `choco uninstall universal-audio-volt-driver` removes `C:\ProgramData\UAVoltDriver` and uninstalls the
  driver **only if** this package installed it (`state.json` → `installedByPackage`). A driver installed by
  UA Connect is left untouched.
* UA Connect itself is neither required nor installed.

### bitdefender-free

Runs Bitdefender's official online kit with `/silent`. Keep Bitdefender's behaviour in mind:

* The kit first installs **Bitdefender Agent** silently and then starts the **Bitdefender Antivirus Free**
  product setup (`Bitdefender Install Window`) in the logged-on user's session; the kit returns before the
  product setup has finished (it takes a few minutes and downloads the current engine/definitions).
* The Agent may ask you to sign in to (or create) a **Bitdefender Central** account to finish activation of
  the free licence, and it can auto-install **Bitdefender VPN** (a Bitdefender promotion, not part of this
  package). To remove that extra product: `"C:\Program Files\Bitdefender\Bitdefender VPN\installer\installer.exe" /uninstall /silent`.
* After the first install a reboot is recommended so all Bitdefender services/drivers start cleanly.
* Silent uninstall (`choco uninstall bitdefender-free -y`) uses each Bitdefender entry's own uninstaller with
  `/uninstall /silent` — the antivirus product first, then the Agent.

### tinywall

* Official MSI, architecture-aware (`TinyWall_x86.msi` on x86/x64, `TinyWall_arm64.msi` on Windows on ARM),
  installed with `/qn /norestart`. MSI major upgrade support means `choco upgrade tinywall` upgrades silently.
* **TinyWall blocks network access by default** for every application that is not whitelisted (it
  auto-whitelists a set of well-known applications on install). Do not install it over a remote session and
  whitelist what you need (browser, games, `powershell.exe` for the auto-updater, …) in the TinyWall tray menu.
* Silent uninstall (`choco uninstall tinywall -y`) runs `msiexec /x <product code> /qn /norestart`.

## Publishing to the Chocolatey community repository

The built packages in `feed\` are standard `.nupkg` files. To push them to
[community.chocolatey.org](https://community.chocolatey.org/):

1. create/sign in to a Chocolatey account and copy the API key from
   <https://community.chocolatey.org/account>;
2. push with the helper script (the key is only passed to `choco push --key`, never stored here):

```powershell
powershell -ExecutionPolicy Bypass -File .\publish-community.ps1 -ApiKey '<API key>'
# or only the packages whose ids you own / that are new:
powershell -ExecutionPolicy Bypass -File .\publish-community.ps1 -ApiKey '<API key>' -Id bitdefender-free,universal-audio-volt-driver
```

Manual equivalent: `choco push feed\<id>.<version>.nupkg --source https://push.chocolatey.org/ --key <API key>`.

Community review rules to be aware of: packages must be verified (pinned checksums — done), must not embed
vendor binaries without distribution rights (these packages download from the vendor — fine), and a **new
version of an existing package id can only be pushed by the package's current maintainers**. `tinywall`
already exists on the community repository under another maintainer, so pushing a new `tinywall` version
requires that maintainer's cooperation (or publishing under a new id, e.g. `tinywall-firewall`);
`bitdefender-free` and `universal-audio-volt-driver` are new ids.
