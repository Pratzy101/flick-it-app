# Windows receiver (V2): plan

**Status:** plan approved by the owner (23 Nov 2026), milestones W0 to W5 below. The network part changed on 8 Dec 2026 (D46): the PC receives over the shared Wi-Fi network, and the PC-hosted hotspot (D37) and the phone's internet switch (D40) are dropped. W0, W1 and W2a are done on this Mac with a repository-local .NET 11 SDK (`Tools/dotnet.sh`, D38, D39, D41). W2b runs on the Windows PC. A WinUI 3 tray and desk shell (a Gemini draft, reviewed and fixed) is in `windows/Flickit.App` and `windows/Flickit.Windows`. It hasn't been built or run yet: see "WinUI shell draft" below (D43, D44).

**Current status (4 Dec 2026): working end to end** on the local network (D45), with the iPhone app unchanged: pairing, photo transfer, a card on the desk, the file saved to `Downloads\Flick-it`. Checked on Windows 10.0.26300 with .NET SDK 11.0.100: `Flickit.slnx` and `Flickit.App` build with 0 warnings, 226 protocol vectors match, 73/73 unit tests pass. Windows has no direct link, so the shared network is the only route (D46).

**14 Dec 2026:** W4 built on the PC from Index mark 2 and working with the Mac and iPhone (owner's report, item 34 in `PROGRESS.md`). The per-item checks in `PC_BRIEF.md` haven't been reported yet, so the table below keeps "not yet built" wording until they are.

Open items:

| # | Item | Effect | Where |
|---|---|---|---|
| 1 | Offer prompt when auto-accept is off: `OfferWindow`, declines after 60 s like the Mac (8 Dec 2026) | Not yet built | `Flickit.App/OfferWindow.xaml(.cs)`, `ReceiverHost.DecideOfferAsync` |
| 2 | One startup crash (`0xc0000374`, heap corruption) in about 70 launches, before the DNS-SD lifetime fixes; two later stops on 4 Dec left nothing in the log | Likely cause found in review (8 Dec 2026): WinUI ends an app when its last window closes (the default since Windows App SDK 1.5), and this app has no main window, so closing Settings or Pairing, or removing the last card, quit it silently. Now only Quit ends it (`DispatcherShutdownMode.OnExplicitShutdown`). The log also records an unclean previous end (a marker file), session end, sleep and wake, Explorer restarts and a 10-minute heartbeat; a second copy exits at start. Not yet built | `AppLog.cs`, `TrayIcon.cs`, `App.xaml.cs` |
| 3 | A new card took keyboard focus | Cards now show without activating (8 Dec 2026). Not yet built | `DeskOverlayManager` |
| 4 | Clicking a notification did nothing | It now shows the desk (8 Dec 2026). Not yet built | `TrayIcon`, `App.xaml.cs` |
| 5 | Tray used the generic application icon | The app icon is embedded in the exe and used for the tray (8 Dec 2026). Not yet built | `TrayIcon.cs`, `Assets/Flickit.ico` |
| 6 | Not code-signed; no installer or start at login | SmartScreen warning; started by hand | Release process (W5) |
| 7 | ARM64 configured but never built; WindowsAppSDK pinned at 1.6 | Unknown on ARM64; upgrade needs a retest | `Flickit.App.csproj` |

Owner's choice (23 Nov 2026): **.NET with WinUI 3, using only the platform's crypto and APIs.** The iPhone stays the sender; Windows needs a receiver: tray icon, pairing, see-through desk. Protocol v1 stays exactly as it is, so the iPhone app works with a Windows PC unchanged apart from wording. The .NET protocol core is meant to be reused by the Linux receiver (V3).

## Mapping the Mac receiver to Windows

| Part | Mac (today) | Windows (V2) | Notes |
|---|---|---|---|
| Discovery | Bonjour via `NWListener`, `_flickit._tcp`, TXT `v` and `fp` | Windows' built-in DNS-SD (`DnsServiceRegister`) through P/Invoke | Same service type and TXT keys; add `os=windows` so the phone can show a PC icon. Advertised on all interfaces (D45, D46) |
| Transport | TCP, `UInt32` big-endian length-prefixed records, 300,000-byte cap, fixed port 8765 with fallback | `System.Net.Sockets` with the same framing and limits | Listens on every adapter, port 8765 (D45, D46). Windows Firewall should allow it on Private networks only |
| Key exchange | X25519 (CryptoKit) | `X25519DiffieHellman`, built into .NET from .NET 11 | Confirmed in .NET 11.0.0 (released 10 Nov 2026), on macOS as well as Windows: raw keys through `ImportPrivateKey`, `ExportPublicKey`, `DeriveRawSecretAgreement` (D38). Never hand-roll |
| Key derivation | HKDF-SHA256, salted with the transcript hash | `System.Security.Cryptography.HKDF`, `SHA256` | |
| Records | ChaCha20-Poly1305, counter nonces | `ChaCha20Poly1305` | Supported on current Windows 10/11, and on macOS, so W1 runs on the build Mac |
| Identity and pins | Keychain (file fallback) | Identity key and trusted peers protected with DPAPI (`ProtectedData`, current user) | Same trust rules: pin on pair, refuse unknown keys |
| Received files | Downloads/Flick-it, quarantine attribute, code-running types revealed, not opened | Downloads\Flick-it, Mark of the Web (`Zone.Identifier`), the same rule for executables, scripts and installers | |
| Desk | One borderless, non-activating `NSPanel` per card, click-through empty space | One borderless top-most window per card; empty space is simply not a window | WinUI 3 has no built-in click-through transparency; layered windows via `AppWindow` and Win32 interop. A WPF overlay is the fallback if that fights us |
| Menu bar | `MenuBarExtra` | Notification-area icon (`Shell_NotifyIcon` through P/Invoke) | WinUI 3 has no tray API |
| Direct link | AWDL (D29), raced against the Wi-Fi network | None: Windows has no AWDL, so flicks go over the shared Wi-Fi network through the router | A PC-hosted hotspot was planned under D37 and dropped by D46. The protocol and the phone's Wi-Fi route don't change |

## Connection: the shared local network (D46)

Owner's choice (8 Dec 2026): **a Windows PC receives over the shared local network, as the Mac's Wi-Fi route does.** The PC-hosted hotspot planned under D37 and the phone's internet switch planned under D40 are dropped. The phone stays on its own Wi-Fi network and nothing about joining changes.

How it works:
- The receiver listens on every adapter, port 8765, and advertises `_flickit._tcp` through DNS-SD on all interfaces (`ListenScope.LocalNetwork`, D45). It is the only scope. The scope type stays, so a narrower one could be added later without changing `ReceiverHost`.
- The phone's existing Wi-Fi route (IPv4, Wi-Fi interface only, D19) reaches the PC through the router, and Bonjour finds it there. Nothing changes on the wire, and the iPhone app needs no new permission.

**Speed.** Windows has no direct link (AWDL is Apple's), so a flick goes through the router and the radio decides the speed. The Mac's direct link is why it is fast: a 13.9 MB video at 23.8 MB/s, against 0.08 MB/s through a weak 2.4 GHz router (D29). The protocol isn't the limit: it moves 3 MB in well under a second on one Mac, and .NET's ChaCha20-Poly1305 and SHA-256 are far faster than any Wi-Fi link.

**Security (D45, D46).**
- Any device on the same network can open a connection to the PC. Only paired devices with a pinned key get past the handshake, and pairing needs the open pairing window and matching 6-digit codes.
- Firewall (D50, 18 Dec 2026): Setup adds two rules in the group "Flick-it", limited to the local subnet, on every profile: the app (TCP) and mDNS (UDP 5353). They survive Windows re-marking the Wi-Fi as Public. The tray shows the network, its profile, the rule state and the port, with "Fix Firewall…" when something is wrong. The portable folder has no Setup: Fix copies the two commands below. Don't run the app on an untrusted network.
- Field finding (17 and 18 Dec 2026): Windows re-identified the home Wi-Fi as a new network ("NIFTY 3") and set it to Public, and the PC had no Flick-it rule left, so the phone neither found nor reached it. Fixed with two rules limited to the local subnet, which work on any profile (admin PowerShell):
  `New-NetFirewallRule -DisplayName "Flick-it" -Direction Inbound -Program "<folder>\Flickit.App.exe" -RemoteAddress LocalSubnet -Action Allow -Profile Any`
  `New-NetFirewallRule -DisplayName "Flick-it discovery" -Direction Inbound -Protocol UDP -LocalPort 5353 -RemoteAddress LocalSubnet -Action Allow -Profile Any`
  The program rule is per path: rerun it if the app folder moves. Setup now creates equivalent rules itself (D50).
- Nothing listens unless the app is running.
- `THREAT_MODEL.md` covers it as R19.

**Receiver speed.** Nothing is allocated per chunk (pooled buffers), one SHA-256 runs over the stream, the partial file is written sequentially with a large buffer, and the ack interval and send window stay as they are. The one unknown is Windows Defender scanning the partial file as it grows; W2b measures it.

**Measuring.** The Windows receiver logs one timing line per item, like the Mac (D32): size, resume offset, free-space check, first data after accept, data bytes and MB/s, verify-and-save, total. Items are sent from `flick-send` on the Mac over the shared Wi-Fi (W2b), then from the iPhone (W3). There is no pass mark: the router and the radio decide the speed, so the numbers are for the record. A result far below what the same router gives another device gets a cause found before W4.

## Proving it matches: test vectors first

1. **W0, export vectors from FlickCore (Swift): done (23 Nov 2026, D36).** `Docs/test-vectors/protocol-v1.json` holds fixed keys, nonces and names, and what comes out of them: both handshakes' messages, transcript hashes and DH results, the HKDF outputs in both directions, the pairing commitment and six-digit code, encrypted records with their counters and nonces (pairConfirm, then a one-chunk file: offer, accept, chunk, complete, ack), the framing of every record, the discovery fingerprint, and inputs that must be refused (malformed messages, tampered or replayed records, low-order keys). Each section says how its values are computed. `TestVectorTests.swift` rebuilds the file and fails if a byte differs. To regenerate it after an intended protocol change, run from the repository root:

   ```zsh
   FLICKIT_WRITE_VECTORS=1 swift test --package-path Packages/FlickCore --filter TestVectorTests
   ```
2. **W1, .NET protocol core: done (23 Nov 2026, D39).** `windows/Flickit.Core` holds messages with strict JSON headers, framing, the handshake crypto and ChaCha20-Poly1305 records. The span-based record and framing paths allocate nothing per chunk. `windows/Flickit.VectorCheck` reproduces every vector byte for byte and refuses every hostile case: 226 checks on macOS with .NET 11.0.0. `windows/Flickit.Core.Tests` adds 43 unit tests for what the vectors can't reach. `Tools/ci.sh` runs it whenever the SDK is present. W2b runs it again on the Windows PC, where the crypto goes through Windows' own libraries.
3. **W2a, headless receiver on this Mac: done (24 Nov 2026, D41).** `Flickit.Core` now holds the receiver: the Swift `Responder` ported (pairing with the commitment, sessions, links, files with resume and acks), validators with Windows' file-name rules on top of Swift's, storage, key and trust stores that fail closed, and a TCP listener. `windows/Flickit.Headless` hosts it on the console. `Tools/e2e-dotnet.sh` has the real `flick-send` pair with it over loopback and send a photo, a PDF, a link, 20 MB, an empty file, a reserved name and a batch of three; every file lands byte-identical, and a stranger is refused (20 of 20 checks). Not in W2a: DNS-SD, DPAPI and Mark of the Web on a real disk, which are Windows-only and come in W2b.
4. **W2b, receiver on the real PC:** DNS-SD advertising, DPAPI-protected stores, Mark of the Web and the firewall rule, with the receiver listening on the shared local network (D45, D46) and the per-item timing log. The vector check and the unit tests pass on Windows with the crypto going through CNG (4 Dec 2026, current status above).
   - The Mac sends from the same Wi-Fi network with `Tools/flick-send`, with the same checks as `Tools/e2e-mac.sh`.
   - Check that DNS-SD advertising works and that the firewall rule is for Private networks only.
   - Record the per-item timings (see "Measuring").
5. **W3, iPhone to Windows:** pair, then photos, a batch, a link and text, over the shared Wi-Fi. Pairing and a photo worked on 4 Dec 2026. Record the timings from the phone.
6. **W4, WinUI app:** tray, pairing window with the code, desk cards (move, open, reveal, copy, remove, clear all). No hotspot switch, band, QR code or internet switch (D46). A first draft of the tray, pairing window, settings and desk cards is in the tree (D43), not yet built.
   - Flicked links open a new tab each time, at most one every 3 s: Windows can't reuse a tab safely (D47).
   - Offer prompt, focus-free cards, notification click and the app icon are written (8 Dec 2026) and wait for a build on the PC.
7. **W5, packaging:** MSIX for sideloading. A signing certificate is needed before anyone else can install it.

## WinUI shell draft (D43, D44)

The owner had Gemini draft the WinUI 3 app. It was reviewed against `windows/` at 4f117d3 and merged with fixes (29 Nov 2026). Nothing in it has been compiled: WinUI and the `net11.0-windows` projects build only on Windows, and their packages would come from nuget.org.

| Project | What it is | State |
|---|---|---|
| `Flickit.Core/Receiving/ItemSafety.cs` | What a desk card may open (D44) | Merged, rewritten; 4 unit tests, run on this Mac |
| `Flickit.Windows` | `WindowsShell` (open, reveal, folders), `WindowsDnsSdAdvertiser` (`DnsServiceRegister`) | Merged with fixes; not compiled |
| `Flickit.App` | Tray (`Shell_NotifyIcon`), pairing and settings windows, one borderless window per desk card, `ReceiverHost` | Merged with fixes; not compiled |
| `Flickit.WindowsApp.slnx` | Solution with the two Windows-only projects | Merged. `Flickit.slnx` stays core-only so `Tools/ci.sh` builds offline on the Mac |
| Gemini's `Trust.cs` (DPAPI) and `StorageTests.cs` | DPAPI through crypt32 P/Invoke | Not merged: 4f117d3's refusal on Windows stands. Kept as input for W2b, see below |

**How the receiver is scoped (D43, D45, D46):**
- **A scope, no default.** The draft listened and advertised on every adapter without being asked. `ReceiverHost.Start` now takes a `ListenScope` (an address and an interface index) from its caller, and there is no default. D45 added `ListenScope.LocalNetwork` (every adapter, port 8765, DNS-SD on all interfaces), and D46 made it the only scope. The app starts it at launch.
- **No hotspot code.** The draft had none, and none was written: the hotspot and the phone's internet switch were dropped (D46).
- **Key storage.** The identity key and trust list are DPAPI-protected on Windows (D45). `FileProtection` in `Flickit.Core/Receiving/Trust.cs` replaced the refusal to run that stood until then.

**Building it needs your yes (online).** `Flickit.App` references `Microsoft.WindowsAppSDK` 1.6.250108002, Microsoft's WinUI 3 platform SDK, which only comes from nuget.org. Gemini's `nuget.config` pointed at nuget.org. It now has no sources, like the rest of `windows/`. On the Windows machine, adding the nuget.org source to `windows/Flickit.App/nuget.config` and restoring is the online step. Building `Flickit.Windows` alone also pulls Windows targeting packs from nuget.org, even on this Mac.

**For W2b, from Gemini's DPAPI draft:** the shape is right (`CryptProtectData` with `CRYPTPROTECT_UI_FORBIDDEN`, current user, fail closed on `CryptographicException`, the decrypted copy zeroed). Fix before using it:
- the plaintext copied into unmanaged memory (`AllocHGlobal`) and the managed `ToArray()` copy aren't zeroed before they're freed;
- nothing handles an existing plain 0600 file from before DPAPI;
- its tests only check that the file doesn't contain the name, not that a tampered blob fails closed.

**Untested, to check on Windows (W2b/W4):**
- whether DNS-SD registration and deregistration work, and whether the callback fires after `Dispose`;
- whether card windows really stay off the taskbar and Alt-Tab;
- dragging cards across displays at mixed DPI;
- Mark of the Web on NTFS, and that a file on exFAT gets revealed rather than opened.

## What V2 needs from you

- **A real Windows 10 or 11 PC on the same Wi-Fi network as the iPhone.** It's needed from W2b on. A Windows virtual machine on this Mac (Parallels or UTM; Windows on Arm) is enough for W1 only. GitHub's Windows runners can build and test, but that's online and can't test the path to the phone.
- **The .NET 11 SDK and the Windows App SDK** on that machine (downloads, so your go first).
- **Signing for distribution** (later): an MSIX code-signing certificate, or source-only like the Apple apps.

## Changes on the iPhone side

- Say "computer" where the text means any receiver, and keep "Mac" where it means a Mac.
- Read `os` from the TXT record to pick the icon.
- Nothing in the protocol changes, so a Windows receiver and a Mac receiver can sit side by side in the picker.
- To decide in W3: when a paired Windows PC isn't found, say "Check that the PC is on the same Wi-Fi network and Flick-it is running" instead of only "not found". That needs the phone to remember which paired devices are Windows, from the `os` key at pairing.
