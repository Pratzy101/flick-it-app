# Windows installer: plan

Written 14 Dec 2026. Status: **approved by the owner (14 Dec 2026).** I1 (D48), I2 (D49) and I3 (`windows/build-setup.ps1`, 18 Dec 2026) written on the Mac, not yet run on the PC; I4 is in the PC brief with Round 2 A1 (D50: Setup also adds firewall rules, with one UAC prompt).

## Owner's choices (14 Dec 2026)

| Question | Choice |
|---|---|
| Kind | Our own `Setup.exe`, built from this repo, no third-party tools |
| Start at sign-in | On by default, with a switch in Settings |
| Code signing | Not now: SmartScreen's "More info › Run anyway" stays, once per new Setup |

## What the owner gets

One file, `Flick-it-Setup-<version>.exe` (about 70 MB, it carries the app). Double-click it:

1. One dialog: "Install Flick-it <version> for <user>?" OK / Cancel. No admin prompt.
2. It installs, adds Flick-it to the Start menu and to start at sign-in, and starts it. The tray icon appears.
3. Running a newer Setup later updates in place: it quits the running copy cleanly, replaces the files and starts it again. Pairings and settings are kept.
4. Settings › Apps › Flick-it › Uninstall removes it.

## Design

| Part | How | Why |
|---|---|---|
| Install folder | `%LOCALAPPDATA%\Programs\Flick-it\` | Per user, no admin, where Windows expects per-user apps |
| Setup program | New project `windows/Flickit.Setup`: a small .NET app published as one self-contained file, with the app's publish folder embedded as a zip resource | Only .NET and Win32, so no third-party code. Single-file works for a plain .NET app (not for WinUI, which is why the app itself stays a folder) |
| Dialogs | Win32 message boxes through P/Invoke (D49) | No UI framework in Setup |
| Start menu | `.lnk` in `%APPDATA%\Microsoft\Windows\Start Menu\Programs` via the `IShellLink` COM interface | Standard, no admin |
| Start at sign-in | `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`, value `Flick-it` = `"<install>\Flickit.App.exe" --startup` | Per user; Windows lists it in Task Manager › Startup apps, where it can also be turned off |
| Settings switch | New "Start Flick-it when I sign in" toggle in the app's Settings, writing or removing that same value | One source of truth: the registry value |
| Uninstall entry | `HKCU\...\Uninstall\Flick-it` (name, version, publisher, icon, size, `UninstallString` = the installed copy of Setup with `--uninstall`) | Shows in Settings › Apps |
| Clean quit for updates | The app listens on a named event `Local\Flickit.App.Quit` and quits as Quit from the tray does (logs "---- end: quit"); Setup signals it and waits up to 10 s for the single-instance mutex to free | No killed process, no "ended without a clean quit" in the log |
| Uninstall | Quits the app, removes the install folder, shortcut, Run value and Uninstall key. Keeps `%LOCALAPPDATA%\Flick-it` (keys, pairings, log) unless the owner answers Yes to "Also remove your pairings and settings?" (default No). `Downloads\Flick-it` is always kept | Received files are the owner's; reinstalling keeps the PC paired |

## Safety

The payload is our own build, but Setup still treats it as untrusted input:

- Setup checks the payload's SHA-256 against the value baked in at build time, before writing anything.
- Every zip entry's path is resolved and must stay inside the install folder (no `..`, no absolute paths, no reparse points). Anything else aborts the install.
- Files go to a temporary folder next to the install folder first, then swap in, so a failed update leaves the old version working.
- Setup runs `asInvoker` (no admin). It writes only the paths in the table above.
- Setup runs `asInvoker` except for one elevated step that adds the firewall rules (D50); declining it leaves the install working.

## Phases

| Phase | Work | Where it's built | Gate |
|---|---|---|---|
| I1 | App: start-at-login switch, `--startup` (start to tray quietly), the named quit event | Mac writes, PC builds | Builds with 0 warnings; switch adds and removes the Run value |
| I2 | `Flickit.Setup`: install, update, uninstall, payload check, zip path guard. The path guard and payload check live in a plain class with unit tests that also run on the Mac | Mac writes and tests the logic; PC builds | Unit tests pass (bad paths, bad hash, truncated zip); QA review |
| I3 | `windows/build-setup.ps1`: publish the app, zip it, hash it, publish Setup with both baked in, into `windows\dist\Flick-it-Setup-<version>.exe`. Playbook 1.5 and PC brief updated | Mac writes, PC runs | One command makes the Setup on a clean checkout |
| I4 | On the PC: fresh install, sign out and in (starts), update over a running copy, uninstall with and without "remove my data". Then attach the Setup to a GitHub release (owner's yes) | PC | All pass, logs attached |

QA (`qa-security-lead`) reviews I2 before the PC build. A decision record (D48) goes in `DECISIONS.md` with I1.

## Not in this round

Code signing, automatic update checks (the LAN-only rule stays: no calls home), ARM64 Setup (x64 only, as today), an MSIX package.
