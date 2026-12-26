# Flick-it for Windows (V2)

The Windows receiver, in .NET 11 with platform crypto only. Plan and milestones: [`Docs/WINDOWS.md`](../Docs/WINDOWS.md). How it fits with the Mac and iPhone apps: [`Docs/OVERVIEW.md`](../Docs/OVERVIEW.md).

| Project | What it is |
|---|---|
| `Flickit.Core` | Protocol v1 (messages, strict JSON headers, framing, handshake crypto, records) and the receiver: the responder, validators, storage with resume, key and trust stores, a TCP listener. No UI, no discovery. |
| `Flickit.Headless` | `flickit-headless`: the receiver on the console, one line per event. `--bind 127.0.0.1` by default; `--accept-pairing` is for tests only. |
| `Flickit.Core.Tests` | Unit tests for what the vectors can't reach: limits, strict JSON, tampering and counters, framing edge cases, key-agreement properties, DPAPI-protected stores on Windows. A plain program with its own runner, since test packages would come from NuGet. |
| `Flickit.VectorCheck` | Checks `Flickit.Core` against [`Docs/test-vectors/protocol-v1.json`](../Docs/test-vectors/protocol-v1.json), which the Swift implementation exports. Every output must match byte for byte, and every hostile case must be refused. |
| `Flickit.Windows` | Windows platform services through Win32 P/Invoke: DNS-SD advertisement (`DnsServiceRegister` in `dnsapi.dll`, `_flickit._tcp` with TXT `v`, `fp`, `os=windows`), safe shell open/reveal, and the standard folders. No NuGet packages. |
| `Flickit.App` | The WinUI 3 desktop app: notification-area icon and menu, pairing and settings windows, and one always-on-top card per received item. The one project that needs a package: `Microsoft.WindowsAppSDK` from nuget.org, allowed only by its own `Flickit.App/nuget.config`. |

## Solutions

| Solution | Contains | Builds on | Network |
|---|---|---|---|
| `Flickit.slnx` | Core, Core.Tests, Headless, VectorCheck, Windows | Windows, macOS, Linux | None: `windows/nuget.config` has no package sources |
| `Flickit.WindowsApp.slnx` | The above, plus App | Windows only (x64, ARM64) | Restores `Microsoft.WindowsAppSDK` from nuget.org |

## Build and check on Windows

In PowerShell, from the repository root:

```powershell
$env:DOTNET_CLI_TELEMETRY_OPTOUT = "1"
dotnet build windows\Flickit.slnx -c Release
dotnet run --project windows\Flickit.VectorCheck -c Release --no-build -- Docs\test-vectors\protocol-v1.json
dotnet run --project windows\Flickit.Core.Tests -c Release --no-build

# The desktop app (downloads WindowsAppSDK from nuget.org). Build the project, not the .slnx:
# the solution declares no x64/ARM64 platform, so "-p:Platform=x64" on it fails (MSB4126).
# The app is self-contained (WindowsAppSDKSelfContained), which needs a runtime identifier.
dotnet build windows\Flickit.App\Flickit.App.csproj -c Release -p:Platform=x64 -p:RuntimeIdentifier=win-x64
# Output: windows\Flickit.App\bin\x64\Release\net11.0-windows10.0.19041.0\win-x64\Flickit.App.exe
```

`Flickit.App` carries its own copy of the Windows App Runtime (about 90 MB of output), so it needs no runtime installed on the PC. It does need the .NET 11 runtime. Without self-contained, an unpackaged app needs the runtime's Main and DDLM packages for exactly its major.minor version (1.6), and having only the framework package, or another version such as 2.x, fails at launch with "This application requires the Windows App Runtime Version 1.6".

The vector check tests Windows' own crypto (CNG) against the Swift implementation. On Windows, the identity key and the trust list are encrypted with DPAPI for the current user (`FileProtection` in `Flickit.Core/Receiving/Trust.cs`), and `StorageTests` checks that neither is stored in the clear. On macOS and Linux they are plain files with mode 0600.

## Portable app (no install)

One folder with the app, .NET and the Windows App Runtime inside: copy it anywhere on a 64-bit Windows 10 or 11 PC and run `Flickit.App.exe`. Nothing needs to be installed. Builds offline from the local NuGet cache once the packages are there.

```powershell
dotnet restore windows\Flickit.App\Flickit.App.csproj -p:Platform=x64 -p:RuntimeIdentifier=win-x64 -p:SelfContained=true
dotnet publish windows\Flickit.App\Flickit.App.csproj -c Release -p:Platform=x64 -p:RuntimeIdentifier=win-x64 -p:SelfContained=true -p:DebugType=none --no-restore -o windows\dist\Flick-it
Compress-Archive -Path windows\dist\Flick-it -DestinationPath windows\dist\Flick-it-portable-win-x64.zip -Force
```

About 170 MB unpacked (450 files). `windows/dist/` is not committed.

A single-file exe (`PublishSingleFile`) does not work: it starts, then fails with `COMException 0x80040111` ("ClassFactory cannot supply requested class") in `Application.Start`. A self-contained WinUI app finds its WinRT classes through the exe's manifest, which names DLLs in the exe's own folder, and single-file puts them in a temporary folder instead.

The exe isn't code-signed, so on another PC Windows SmartScreen may say "Windows protected your PC" (More info → Run anyway), and Windows Firewall asks once for each folder the app runs from.

## Build and check on macOS or Linux

Everything except `Flickit.App` builds on macOS and Linux with the .NET 11 SDK. With `dotnet` on your `PATH`, run the PowerShell commands above with `/` paths. On a Mac, the helper scripts do the same with a repository-local SDK:

```zsh
Tools/dotnet.sh build windows/Flickit.slnx -c Release
Tools/dotnet.sh run --project windows/Flickit.VectorCheck -c Release --no-build -- Docs/test-vectors/protocol-v1.json
Tools/dotnet.sh run --project windows/Flickit.Core.Tests -c Release --no-build
Tools/e2e-dotnet.sh   # flick-send pairs with and sends to the headless receiver over loopback
```

`Tools/dotnet.sh` runs the SDK unpacked in `.dotnet/sdk` (gitignored), with telemetry off and its state kept in the repository (D38). Unpack the .NET 11 SDK there first, or use your installed `dotnet` instead.

## Where the app keeps things

| What | Where |
|---|---|
| Settings, `trusted-peers.json`, `identity.key`, partial transfers (`Partials\`) | `%LOCALAPPDATA%\Flick-it\` |
| Received files | `%USERPROFILE%\Downloads\Flick-it\` |
| Diagnostic log: startup steps, receiver events, unhandled errors (moves to `flickit.old.log` at 1 MB) | `%LOCALAPPDATA%\Flick-it\flickit.log` |

`flickit-headless` uses `--data DIR` instead (default `.\flickit-data`), with `Received\` and `Partials\` inside it.

## Notes

All projects except `Flickit.App` build offline, and warnings fail the build (`Directory.Build.props`).
