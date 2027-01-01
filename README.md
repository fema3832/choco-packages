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

`update.ps1` (what the scheduled task `ChocoPackages-AutoUpdate` runs daily at 03:30 and at logon as the
current user with highest privileges — interactive on purpose, because Bitdefender's product setup needs the
user session — and catches up after a missed run):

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
   installed (packages that are not installed are skipped — they are picked up automatically once installed);
4. sweeps unwanted Bitdefender extras when Bitdefender Antivirus Free is installed:
   `packages\bitdefender-free\tools\cleanup-bitdefender-extras.ps1` uninstalls every Bitdefender product that
   is not Antivirus Free / Agent (e.g. Bitdefender VPN, which Bitdefender's Agent keeps pushing) and tries to
   remove the embedded SafePay module (see the Bitdefender note below).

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
  (or allow the task another way) so the scheduled updater can download; otherwise the task log will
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

Runs Bitdefender's official online kit with `/silent`, then automatically removes the extras Bitdefender
bundles next to Antivirus Free. Keep Bitdefender's behaviour in mind:

* The kit installs **Bitdefender Agent** silently and then starts the **Bitdefender Antivirus Free** product
  setup (`Bitdefender Install Window`) in the logged-on user's session. The kit returns before that setup
  has finished (it takes a few minutes and downloads the current engine/definitions), so on a fresh install
  the package waits for the product setup (up to 12 minutes) before it continues. If Antivirus Free is still
  not installed after that wait, the package FAILS with an error (it never reports success with only the
  Agent installed).
* **Reboot before reinstalling**: after `choco uninstall bitdefender-free` Bitdefender leaves pending file
  renames/drivers behind, and the Agent defers the product setup until a reboot. Reinstalling before that
  reboot ends with "only the Bitdefender Agent is installed" and a failed package install — reboot first,
  then `choco install bitdefender-free -y --force`.
* Bitdefender's Agent pushes extra products, most notably **Bitdefender VPN** (and possibly others such as
  Parental Control). The package's `cleanup-bitdefender-extras.ps1` removes **every Bitdefender product
  except Antivirus Free and the Agent** right after the install (after a short grace period) and again on
  every daily auto-update run — i.e. if Bitdefender brings VPN back with an update, the next sweep removes
  it again.
* **SafePay**: not a separate product, but a browser module embedded in the Bitdefender Security App
  (`C:\Program Files\Bitdefender\Bitdefender Security App\Safepay`, service `BDSafepaySrv`, several hundred
  MB). The cleanup script tries to remove it too, but Bitdefender's self-protection denies the deletion
  (and re-creates the service) while self-protection is on. A blocked attempt is recorded in
  `C:\ProgramData\bitdefender-free\cleanup-state.json` and not retried for 7 days, so the running antivirus
  is not disturbed on every daily sweep. To remove SafePay: switch self-protection off in Bitdefender
  (Settings → Protection), then run `packages\bitdefender-free\tools\cleanup-bitdefender-extras.ps1` from an
  elevated PowerShell (or wait for the weekly retry).
* Cleanup safety: the sweep only deletes leftover folders that live below Program Files and are not a
  Bitdefender base folder (never `C:\Program Files\Bitdefender` itself, `Bitdefender Security`,
  `Bitdefender Security App` or `Bitdefender Agent`).
* The Agent may ask you to sign in to (or create) a **Bitdefender Central** account to finish activation of
  the free licence. A reboot is recommended after the first installation so all Bitdefender services start
  cleanly.
* Silent uninstall (`choco uninstall bitdefender-free -y`) uses Bitdefender's own uninstaller with
  `/uninstall /silent` — the Antivirus Free product first (if it is still listed afterwards the script fails
  and leaves the Agent in place), then the Agent. Only Antivirus Free and the Agent are ever touched, never
  a paid Bitdefender edition or other Bitdefender product.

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
2. store the key **once**, encrypted, with Chocolatey's own key store (elevated prompt; Chocolatey encrypts
   it with DPAPI into `chocolatey.config`, and `choco apikey add` does not write it to `chocolatey.log`):

```powershell
choco apikey add -s https://push.chocolatey.org/ -k '<API key>'
```

3. publish with the helper script (elevated if you pass `-ApiKey`; `choco push` itself runs **without** a key
   on its command line, so the key never shows up in process lists or in `chocolatey.log`):

```powershell
powershell -ExecutionPolicy Bypass -File .\publish-community.ps1
# only the packages whose ids are new / that you own (comma list is split by the script):
powershell -ExecutionPolicy Bypass -File .\publish-community.ps1 -Id bitdefender-free,universal-audio-volt-driver
# store the key + publish in one go, with a hidden prompt (nothing in PSReadLine history):
powershell -ExecutionPolicy Bypass -File .\publish-community.ps1 -PromptKey -Id bitdefender-free,universal-audio-volt-driver
```

Do **not** pass the key to `choco push --key` directly: Chocolatey records full command lines in
`C:\ProgramData\chocolatey\logs\chocolatey.log`. `-ApiKey '<key>'` also works (stored encrypted via
`choco apikey add` before publishing) but stays in the PowerShell history file in plain text — prefer a
prior `choco apikey add` or `-PromptKey`. Never commit the key; if it was ever shared or pasted somewhere,
regenerate it on your chocolatey.org account page after publishing.

Manual equivalent: `choco push feed\<id>.<version>.nupkg --source https://push.chocolatey.org/` (uses the
stored key).

Community review rules to be aware of: packages must be verified (pinned checksums — done), must not embed
vendor binaries without distribution rights (these packages download from the vendor — fine), and a **new
version of an existing package id can only be pushed by the package's current maintainers**. `tinywall`
already exists on the community repository under another maintainer, so pushing a new `tinywall` version
requires that maintainer's cooperation (or publishing under a new id, e.g. `tinywall-firewall`);
`bitdefender-free` and `universal-audio-volt-driver` are new ids.
