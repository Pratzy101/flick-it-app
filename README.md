# Flick-it

Hold your iPhone up to your Mac or Windows PC and flick a photo, video, document or link upward. It flies onto a see-through desk on the computer and lands where you aimed. Links open in the default browser.

The iPhone is the sender, and the Mac and the Windows PC are receivers. Both receivers speak the same wire protocol, so one iPhone app works with either, with no settings to change. Everything travels over the local network, end-to-end encrypted. No server, no account, no analytics.

> Portfolio project.

## Platforms

| Platform | Role | Built with | Status |
|---|---|---|---|
| **iPhone** (iOS 17+) | Sender: app, Share Extension, "Flick What I Copied" action | Swift 6, SwiftUI, Network.framework, CryptoKit, Core Motion | Working |
| **Mac** (macOS 14+) | Receiver: menu-bar app and desk | Swift 6, SwiftUI + AppKit, Network.framework, CryptoKit | Working, over the Wi-Fi network or the direct link (AWDL) |
| **Windows** (10/11, x64) | Receiver: notification-area app and desk | .NET 11, WinUI 3, Win32, platform crypto (CNG), DPAPI | **Working over the shared Wi-Fi network** (D46) |
| Linux | Receiver | .NET 11 (reuses the Windows protocol core) | Plan only ([`Docs/LINUX.md`](Docs/LINUX.md)) |

The Windows receiver is a port of the Mac receiver, checked against it byte for byte. The Swift code exports [protocol test vectors](Docs/test-vectors/protocol-v1.json), and the .NET code must reproduce every one (226 checks). It was confirmed end to end with a real iPhone on 4 Dec 2026: pairing, photo transfer, a card on the desk, the file saved.

## Features

| | iPhone | Mac | Windows |
|---|---|---|---|
| Content | Photos and videos (originals, never transcoded), any file from Files, web links, plain text | Saved to `~/Downloads/Flick-it/` (text as `.txt`), quarantined like any download | Saved to `Downloads\Flick-it\`, with Mark of the Web like any download |
| Entry points | In-app pickers; Share → Flick-it from Photos, Files, Safari and any app that shares photos, videos, files, links or text; or Copy, then the Flick What I Copied action (Back Tap, Shortcuts, Siri). Select up to 20 items and one flick sends them all. | Menu-bar app: Pair New Device, Show/Hide Desk (⌃⌥⌘D), Clear Desk, Open Received Folder, Settings | Notification-area app: Pair New Device, Show/Hide Desk, Clear Desk, Open Received Folder, Settings, Quit; a notification per received item. The menu also shows receiver health (network and its Public/Private type, listening port, firewall rules) with Fix Firewall… when something is wrong (Round 2, D50) |
| Flick | Swipe the card up, or flick your wrist toward the computer: hands-free for 30 s after the card appears (tap it to re-arm), or while holding it (Core Motion gesture detector) | Cards fly in from the bottom along the flick and land at the aimed point | Cards appear at the aimed point |
| Aiming | Tilt (Core Motion) blended with swipe angle and speed; a wrist flick aims from where the phone last held still before it; swipe-only when there's no motion data | Mapped onto the main screen | Mapped onto the primary screen's work area |
| Desk | | One transparent panel per card: drag to move, double-click to open, Option-drag (or the grip) to save a copy, × to remove, multi-select with Command/Shift-click, right-click for Reveal / Copy / Select / Remove. Removing keeps the file. Empty desk space is click-through. | One borderless, always-on-top window per card: drag to move, double-click to open, × to remove, right-click for Open / Reveal in Explorer / Remove from Desk. Removing keeps the file. |
| Links | | Opened in the default browser; each flicked link reuses one tab (Safari and Chromium browsers) | Opened in the default browser, a new tab each time |
| Diagnosis | When a send fails, the app says whether the computer isn't visible, is visible but not answering, or refused, and shows the fix for a Mac or a PC (Round 2, D51) | | |
| Trust | Pair once by comparing a 6-digit code | Unpaired devices can only pair; optional accept prompt per item | Unpaired devices can only pair; auto-accept from paired devices (on by default) |
| Settings | iPhone name, wrist flick on/off, aim sensitivity, calibration, paired computers | Auto-accept, size limit (1 to 64 GB), a notice per item, desk hotkey, received folder, paired devices | PC name, auto-accept, size limit (1 to 64 GB), received folder |

## Architecture

```mermaid
flowchart LR
  subgraph iPhone["iPhone (sender)"]
    A[FlickitiOS app] --> S[SharedUI: SenderModel]
    B[FlickitShare extension] --> S
    S --> C[FlickCore: FlickBrowser + FlickSender]
  end
  subgraph Mac["Mac (receiver)"]
    D[FlickCore: FlickReceiver] --> M[AppModel]
    M --> F[Desk: NSPanel per card]
    M --> G["~/Downloads/Flick-it"]
    M --> H[Default browser]
  end
  subgraph PC["Windows PC (receiver)"]
    WR[Flickit.Core: FlickReceiver] --> WH[ReceiverHost + tray]
    WH --> WF[Desk: window per card]
    WH --> WG["Downloads\Flick-it"]
    WH --> WB[Default browser]
  end
  C -- "Bonjour _flickit._tcp<br/>TCP :8765, E2E encrypted" --> D
  C -- "DNS-SD _flickit._tcp (os=windows)<br/>same protocol v1" --> WR
```

The phone finds receivers with DNS-SD (Bonjour). The Mac advertises through Network.framework; Windows uses its own `DnsServiceRegister` API, so nothing extra needs to be installed. Both advertise `_flickit._tcp` with a version, a key fingerprint and `os` (`mac` or `windows`). After that, the phone runs the same pairing or session handshake against either one.

### How the phone reaches each computer

```mermaid
flowchart TB
  P[iPhone]
  R((Home Wi-Fi router))
  MAC[Mac]
  WIN[Windows PC]
  P -- "Wi-Fi network (IPv4)" --> R
  R --> MAC
  R --> WIN
  P == "Direct link (AWDL), raced against Wi-Fi" ==> MAC
```

| Route | Mac | Windows |
|---|---|---|
| Shared Wi-Fi network | Yes | **Yes** (the only route, D46) |
| Direct, phone to computer | Yes: AWDL, the link AirDrop uses, raced against Wi-Fi (D29) | **No.** Windows has no AWDL, so flicks go through the router and the radio decides the speed. A PC-hosted hotspot was planned (D37, D40) and dropped (D46) |

### One protocol, two implementations

```mermaid
flowchart LR
  SW["FlickCore (Swift)<br/>reference implementation"] -- "exports" --> TV["Docs/test-vectors/<br/>protocol-v1.json"]
  TV -- "226 byte-exact checks" --> NET["Flickit.Core (.NET)<br/>Windows port"]
  SW -- "flick-send CLI" --> E2E["Tools/e2e-dotnet.sh<br/>real Swift sender → .NET receiver"]
  NET --> E2E
```

The vectors cover framing, every message, the pairing commitment and code, session keys and encrypted records, plus hostile inputs that must be refused. A port that passes them interoperates with the iPhone before it ever touches a network.

### Code layout

| Part | Path | What it is |
|---|---|---|
| FlickCore | `Packages/FlickCore` | Swift package with no UI: wire protocol, pairing, encryption, chunked transfer with resume, storage rules, aiming maths, gesture detection. Fully unit-tested. |
| Mac app | `Apps/FlickitMac` | `MenuBarExtra` (LSUIElement), sandboxed. Desk overlay, toasts, global hotkey (Carbon, no Accessibility permission). |
| iOS app | `Apps/FlickitiOS` | Pickers, calibration, flick screen, Flick What I Copied App Intent. |
| Shared UI | `Apps/SharedUI` | Flick screen, pairing, computer picker, motion aiming; compiled into both the app and the extension. |
| Share Extension | `Apps/FlickitShare` | Sends directly from the share sheet. |
| CLI | `Tools/flick-send` | `flick-send list / pair / send` for testing a receiver without a phone. |
| Windows protocol core | `windows/Flickit.Core` | .NET port of the receiver: protocol v1, strict JSON headers, handshake, records, transfer with resume, storage, key and trust stores, `ItemSafety`. Builds on Windows, macOS and Linux. |
| Windows services | `windows/Flickit.Windows` | Win32 through P/Invoke: DNS-SD advertising, safe open and reveal in Explorer, known folders. No packages. |
| Windows app | `windows/Flickit.App` | WinUI 3: tray icon and menu, pairing and settings windows, desk cards, notifications, diagnostic log. The only project with a package (Windows App SDK). |
| Headless receiver | `windows/Flickit.Headless` | The receiver on the console, one line per event; used for loopback tests on any OS. |
| .NET tests | `windows/Flickit.Core.Tests`, `windows/Flickit.VectorCheck` | Unit tests and the byte-exact vector check against the Swift implementation. |

Start with [`Docs/OVERVIEW.md`](Docs/OVERVIEW.md) (diagrams, stack, workflows, commands). Wire-level detail: [`Docs/ARCHITECTURE.md`](Docs/ARCHITECTURE.md). Windows plan and status: [`Docs/WINDOWS.md`](Docs/WINDOWS.md). Decisions and their reasons: [`Docs/DECISIONS.md`](Docs/DECISIONS.md).

## Security design

The same design on every platform, built only from each platform's own crypto: CryptoKit on Apple, `System.Security.Cryptography` (Windows CNG) on Windows. Nothing is hand-rolled.

- **Pairing** uses numeric comparison with a commitment, like Bluetooth Secure Simple Pairing. The computer commits to its keys and a random nonce before it sees the phone's nonce, so an attacker in the middle gets one guess in a million per attempt, and a failed attempt shows mismatched codes. A 6-digit code is never used as a key (it could be brute-forced offline from one recorded exchange).
- **Every connection** runs three Curve25519 key agreements (ephemeral–ephemeral, static–ephemeral both ways) through HKDF-SHA256, salted with a hash of the handshake. Only the holders of the pinned long-term keys can derive the session keys; fresh ephemerals give forward secrecy.
- **Every record** after the handshake is ChaCha20-Poly1305 with a per-direction key and an implicit counter nonce, so replayed, dropped, reordered or altered records fail.
- **Every incoming byte is hostile until checked:** framed records are capped at 300 KB, headers at 16 KB, JSON must be an object with the right types, chunk offsets must be contiguous, sizes are capped, SHA-256 is verified before a file is kept, and file names are sanitized (no traversal, hidden files, control or bidi-override characters, Windows device names or trailing dots). Only `http`/`https` links are opened, checked again right before the browser gets them.
- **Received files** are marked as downloads: quarantine on the Mac, Mark of the Web on Windows. Files that can run code (programs, installers, scripts, shortcuts) are revealed in Finder or Explorer, never launched from a card.

| Keys at rest | Where |
|---|---|
| iPhone and Mac | Data-protection Keychain, this device only. Ad-hoc signed Mac development builds fall back to 0600 files inside the app's sandbox container |
| Windows | `%LOCALAPPDATA%\Flick-it\`, encrypted with DPAPI for the current Windows user (tested not to be stored in the clear) |

Threat model: [`Docs/THREAT_MODEL.md`](Docs/THREAT_MODEL.md).

## Build and run

### Mac and iPhone

Requirements: Xcode 27.2 or later, macOS 14+ to run the Mac app, iOS 17+ on the phone, and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```zsh
xcodegen generate                                   # creates Flick-it.xcodeproj from project.yml
swift test --package-path Packages/FlickCore        # FlickCore tests
open Flick-it.xcodeproj                             # run FlickitMac, then FlickitiOS
```

End-to-end check of the Mac receiver without a phone (Debug build, pairs automatically):

```zsh
Tools/e2e-mac.sh
```

### Windows

Requirements: a 64-bit Windows 10 or 11 PC and the .NET 11 SDK. In PowerShell from the repository root:

```powershell
dotnet build windows\Flickit.slnx -c Release                                          # core, services, tests, vector check
dotnet run --project windows\Flickit.VectorCheck -c Release --no-build -- Docs\test-vectors\protocol-v1.json
dotnet run --project windows\Flickit.Core.Tests -c Release --no-build                 # unit tests
dotnet publish windows\Flickit.App\Flickit.App.csproj -c Release -p:Platform=x64 -p:RuntimeIdentifier=win-x64 -p:SelfContained=true -o windows\dist\Flick-it
windows\dist\Flick-it\Flickit.App.exe                                                # tray app; right-click › Pair New Device…
```

To build the installer instead (`Flick-it Setup.exe`, per user; it also adds the firewall rules after one UAC prompt, D50):

```powershell
powershell -ExecutionPolicy Bypass -File windows\build-setup.ps1   # -> windows\dist\Flick-it-Setup-<version>.exe
```

The published folder is portable: it carries .NET and the Windows App Runtime, so you can copy it to another PC and run it without installing anything. The first restore downloads the Windows App SDK from nuget.org; every other project builds offline. The core projects also build and test on macOS and Linux. Details: [`windows/README.md`](windows/README.md).

### Running on your iPhone with a free Apple ID

1. Copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig`. Set `DEVELOPMENT_TEAM` to your Personal Team ID (Xcode › Settings › Accounts) and `FLICKIT_BUNDLE_PREFIX` to your own reverse-DNS prefix (bundle IDs must be unique to your team; keep it stable once installed). Keep `MAC_SIGN_IDENTITY = Apple Development` so the Mac app's firewall and Local Network approvals survive rebuilds.
2. Run `xcodegen generate`, open the project, select the **FlickitiOS** scheme and your iPhone, and Run. Xcode registers the App IDs on first run.
3. On the iPhone: turn on **Developer Mode** (Settings › Privacy & Security), then trust your developer profile under **Settings › General › VPN & Device Management**.
4. Allow **Local Network** access when asked, on the iPhone and on the Mac.

Free-account limits: apps expire after **7 days** (run again from Xcode), at most **3** self-signed apps can be installed at once, and at most **10 App IDs** can be registered per 7 days.

## Using it

Tip: put Flick-it first in the share sheet once (share sheet › scroll the app row to the end › More › Edit › add Flick-it to Favorites). iOS doesn't let an app do that itself.

1. On the computer, start pairing:
   - **Mac:** click the menu-bar icon › **Pair New Device…**
   - **Windows:** right-click the Flick-it icon in the notification area › **Pair New Device…** (open for 2 minutes). Installed with Setup, the firewall rules are already there; a portable copy can copy them from the tray's Fix Firewall….
2. iPhone: open Flick-it, tap **Pair** next to your computer, check that both screens show the same six digits, and confirm on both. The iPhone, Mac and PC must be on the same Wi-Fi network (the Mac can also use the direct link).
3. Optional: **Calibrate** by pointing the top of the phone at the centre of the computer's screen.
4. Pick a photo, document or link and flick the card upward toward the computer, or just flick your wrist toward it (armed for 30 s; tap the card to re-arm).
5. Faster from Photos or Files: touch and hold › **Copy**, then run **Flick What I Copied**. Bind it once to Back Tap (iPhone Settings › Accessibility › Touch › Back Tap) and it's: Copy, double-tap the back of the phone, flick.

## Troubleshooting

| Symptom | Fix |
|---|---|
| iPhone says "Couldn't connect (no answer …)" | Toggle the iPhone's Wi-Fi off and on (a sleeping or roaming phone stops passing local traffic). Then check the computer: on a Mac, System Settings › Privacy & Security › Local Network has Flick-it on, and Firewall › Options allows Flick-it; on Windows, open the tray menu: it shows the firewall state and offers Fix Firewall…. The iPhone app's failure card names which of these it is. |
| The computer shows as "Looking for it on Wi-Fi…" | Usually a few seconds of Bonjour silence; sending still works. If it persists, make sure Flick-it is running and both devices are on the same Wi-Fi. |
| "<name> doesn't recognise this iPhone any more" | The computer forgot this iPhone. Pair again from Manage Macs. |
| Building the Mac app yourself and nothing from the phone ever arrives | The Mac target must keep both `com.apple.security.network.server` and `network.client`. With only the server entitlement, macOS silently drops connections from other devices (see `Docs/DECISIONS.md` D20). |
| The iPhone doesn't list the Windows PC | Check that the PC is on the same Wi-Fi network as the phone (not a guest network that isolates devices) and that Flick-it is running in the notification area. Then open the tray menu: if it warns that the iPhone can't find this PC, choose Fix Firewall…. Windows often marks home Wi-Fi as Public when it reconnects; Setup's rules work on every network type, limited to the local subnet (D50). |
| Windows says "Windows protected your PC" | The build isn't code-signed. Choose More info › Run anyway, or build it yourself from source. |
| Anything else on Windows | Look at `%LOCALAPPDATA%\Flick-it\flickit.log` (startup steps, receiver events, errors). |

## Tests

| Suite | Covers |
|---|---|
| `Packages/FlickCore/Tests` (Swift, 142 tests) | Aiming maths, file-name and link rules, the message codec, the cipher (tamper, replay, reorder, wrong key), key derivation, the whole protocol over an in-memory link (pairing accept and reject, unpaired senders, impostor computers and phones, broken commitments, oversize, lying digests, out-of-order chunks, resume after interruption), a real `NWListener`/`NWConnection` run on loopback, and wrist-flick detection on recorded motion traces, and the connection doctor's diagnosis |
| `windows/Flickit.VectorCheck` (226 checks) | The .NET core reproduces every Swift test vector byte for byte and refuses every hostile case |
| `windows/Flickit.Core.Tests` (105 tests on macOS) | Limits, strict JSON, framing edges, tampering and counters, DPAPI stores not in the clear, what a desk card may open, and the receiver driven by a scripted hostile phone |
| `Tools/e2e-mac.sh`, `Tools/e2e-dotnet.sh` | The real `flick-send` CLI pairs with and sends to the Mac app, and to the .NET headless receiver over loopback |
| `Tools/ci.sh` | All of the above that runs on a Mac, every Xcode build, and a check that Debug-only test hooks are absent from Release |

See [`Docs/TESTING.md`](Docs/TESTING.md).

## Known limits

All platforms:
- Up to 20 items per flick from the share sheet; the in-app pickers still send one at a time.
- A send stops if iOS suspends the app or the share sheet is dismissed mid-transfer; sending again resumes from where it stopped.
- Horizontal aim is relative to where the phone points when the flick screen opens (Core Motion has no stable horizontal reference without the compass, which a MacBook's magnets disturb).
- The Share Extension may need its own one-time pairing on a free Apple ID (see `Docs/DECISIONS.md` D10).
- Cards land on the main display only.

Windows:
- No direct link: Windows has no AWDL, so the phone and PC must share a Wi-Fi network. Flicks go through the router, and the router and signal decide the speed (D46).
- Cards appear without the fly-in animation, and each flicked link opens a new tab (D47).
- Not code-signed: SmartScreen warns, and Setup's UAC prompt shows an unknown publisher. ARM64 is configured but untested.
- Round 2 Block A (Setup with firewall rules, tray health, the iPhone's connection doctor) is written and tested on the Mac; the Windows parts await their first run on a PC.

## Recording a demo

`Tools/record-demo.sh` records the main display with `screencapture` and, if `ffmpeg` is installed, converts it to a GIF.

## Roadmap

- **Windows receiver (V2):** working end to end over the shared Wi-Fi network. Since then: an accept prompt, the app icon, start at sign-in, an installer, and firewall rules with a health check in the tray. Next: code signing. Plan and status in [`Docs/WINDOWS.md`](Docs/WINDOWS.md).
- **Round 2** ([`Docs/ROADMAP_R2.md`](Docs/ROADMAP_R2.md)): A reliability (written), B transfer history, C two-way (Mac to PC, back to the iPhone), D an Android sender.
- **Linux receiver (V3):** reuses the .NET protocol core; plan in [`Docs/LINUX.md`](Docs/LINUX.md).

## Contributing and security

See [`CONTRIBUTING.md`](CONTRIBUTING.md). Please report vulnerabilities privately, as described in [`SECURITY.md`](SECURITY.md). Third-party components in builds: [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).

## License

Copyright 2026 Prathit Shaandilya. Licensed under the Apache License 2.0: see [`LICENSE`](LICENSE).

You may use, change and share this code. If you pass it on, keep the copyright notices, include [`NOTICE`](NOTICE) and say what you changed.
