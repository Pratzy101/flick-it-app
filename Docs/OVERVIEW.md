# Flick-it: technical overview

This is the entry point to the project. Part 1 explains what Flick-it is and how it behaves, without code. Part 2 is the engineering view: stack, components, protocol, security, data, testing and delivery. Part 3 lists the commands you need.

Deeper references:

| Document | Read it for |
|---|---|
| [`ARCHITECTURE.md`](ARCHITECTURE.md) | The wire protocol to the byte, and the FlickCore API |
| [`THREAT_MODEL.md`](THREAT_MODEL.md) | Assets, attackers, mitigations, residual risks |
| [`DECISIONS.md`](DECISIONS.md) | Every design decision (D1 to D46) with its evidence |
| [`TESTING.md`](TESTING.md) | What the tests cover and how to run device checks |
| [`WINDOWS.md`](WINDOWS.md), [`LINUX.md`](LINUX.md) | The Windows receiver's plan and status; the Linux plan |
| [`test-vectors/protocol-v1.json`](test-vectors/protocol-v1.json) | Byte-exact vectors every implementation must reproduce |

---

## Part 1. For everyone

### What it does

You hold your iPhone up to your computer and flick a photo, video, document or link upward. It flies onto a see-through "desk" on the computer's screen and lands roughly where you aimed. Files are saved to `Downloads/Flick-it`; links open in the browser.

| | |
|---|---|
| **Sender** | iPhone app, or the Share sheet in any app (Photos, Files, Safari…), or the "Flick What I Copied" shortcut |
| **Receivers** | Mac (menu-bar app) and Windows PC (notification-area app) |
| **Network** | Your own Wi-Fi. No internet, no server, no account, no cloud |
| **Privacy** | Everything is end-to-end encrypted between your own paired devices. Nothing is collected or sent anywhere else |
| **Cost** | Free and open source (Apache 2.0). You build the apps yourself from this repository |

### How it feels to use

```mermaid
flowchart LR
  A["1. Pair once<br/>compare a 6-digit code<br/>on both screens"] --> B["2. Pick something<br/>photo, file, link, text"]
  B --> C["3. Flick<br/>swipe up or flick<br/>your wrist"]
  C --> D["4. It lands<br/>a card appears on the<br/>desk where you aimed"]
  D --> E["5. Use it<br/>double-click to open,<br/>drag to move or save"]
```

### Why it's safe, in plain words

- **Only your devices can talk to each other.** The first time, both screens show the same six digits and you confirm they match. After that, each device recognises the other by a secret key that never leaves it.
- **Nobody on the Wi-Fi can read or change what you send.** Every item is encrypted on the phone and only the paired computer can open it.
- **Received files are treated like downloads.** They're marked as coming from outside, and anything that could run code (programs, scripts, installers) is shown in the folder, never opened automatically.
- **Links are only ever web links** (`http`/`https`). Anything else is refused.

---

## Part 2. For engineers

### Tech stack

| Layer | iPhone (sender) | Mac (receiver) | Windows (receiver) |
|---|---|---|---|
| Language | Swift 6 | Swift 6 | C# (.NET 11) |
| UI | SwiftUI, Share Extension, App Intents | SwiftUI `MenuBarExtra` + AppKit `NSPanel` per card | WinUI 3 (Windows App SDK 1.6) + Win32 tray via P/Invoke |
| Networking | Network.framework (`NWConnection`, `NWBrowser`), IPv4 over Wi-Fi | Network.framework (`NWListener`, `NWProtocolFramer`) | `System.Net.Sockets` |
| Discovery | Bonjour browse `_flickit._tcp` | Bonjour advertise | `DnsServiceRegister` (dnsapi.dll), no Bonjour install |
| Crypto | CryptoKit | CryptoKit | Platform CNG via `System.Security.Cryptography` |
| Key storage | Keychain (this device only) | Keychain; 0600 file fallback for ad-hoc builds | DPAPI-encrypted files (current user) |
| Motion / aiming | Core Motion, `AimSolver` | Maps the normalized point to the screen | Same mapping |
| Received-file safety | n/a | Quarantine attribute, code-running types revealed | Mark of the Web (`Zone.Identifier`), same rule |
| Build | Xcode 27.2+, XcodeGen | Xcode 27.2+, XcodeGen | .NET 11 SDK; `Flickit.App` on Windows only |
| Dependencies | None | None | `Microsoft.WindowsAppSDK` (MIT) for the app only |
| Min OS | iOS 17 | macOS 14 | Windows 10/11, 64-bit |

Crypto primitives, all from the platform: X25519, HKDF-SHA256, SHA-256, ChaCha20-Poly1305. Nothing is hand-rolled.

### System context

```mermaid
flowchart LR
  subgraph Phone["iPhone"]
    APP["FlickitiOS app"]
    EXT["FlickitShare extension"]
    INT["Flick What I Copied<br/>(App Intent)"]
    UI["SharedUI<br/>flick screen, pairing, aiming"]
    SND["FlickCore<br/>FlickBrowser + FlickSender"]
    APP --> UI
    EXT --> UI
    INT --> UI
    UI --> SND
  end

  subgraph Mac["Mac"]
    RXM["FlickCore<br/>FlickReceiver"]
    MM["AppModel"]
    DESKM["Desk: one NSPanel per card"]
    RXM --> MM --> DESKM
    MM --> DLM["~/Downloads/Flick-it"]
    MM --> BRM["Default browser<br/>(one reused tab, D42)"]
  end

  subgraph PC["Windows PC"]
    RXW["Flickit.Core<br/>FlickReceiver"]
    HOST["ReceiverHost + TrayIcon"]
    DESKW["Desk: one top-most window per card"]
    RXW --> HOST --> DESKW
    HOST --> DLW["Downloads\Flick-it"]
    HOST --> BRW["Default browser"]
  end

  CLI["flick-send CLI<br/>(test sender on a Mac)"]

  SND -- "DNS-SD _flickit._tcp<br/>TCP :8765, E2E encrypted" --> RXM
  SND -- "same protocol v1" --> RXW
  CLI -. "tests" .-> RXM
  CLI -. "tests (loopback)" .-> RXW
```

The phone is always the **initiator**; computers are always **responders**. The iPhone app needs no changes to talk to Windows: protocol v1 is identical, and the Windows side proves it byte for byte with the shared test vectors.

### Repository layout

```mermaid
flowchart TB
  ROOT["Flick-it/"]
  ROOT --> PY["project.yml<br/>XcodeGen spec"]
  ROOT --> CFG["Config/<br/>Shared.xcconfig, Local.xcconfig.example"]
  ROOT --> PKG["Packages/FlickCore/<br/>protocol, crypto, transfer, storage, aiming + tests"]
  ROOT --> APPS["Apps/"]
  APPS --> A1["FlickitMac/ menu-bar receiver + desk"]
  APPS --> A2["FlickitiOS/ sender app"]
  APPS --> A3["FlickitShare/ Share Extension"]
  APPS --> A4["SharedUI/ views shared by app + extension"]
  ROOT --> WIN["windows/"]
  WIN --> W1["Flickit.Core/ protocol + receiver (cross-platform)"]
  WIN --> W2["Flickit.Windows/ DNS-SD, shell, folders (P/Invoke)"]
  WIN --> W3["Flickit.App/ WinUI 3 tray app"]
  WIN --> W4["Flickit.Headless/ console receiver"]
  WIN --> W5["Flickit.Core.Tests/, Flickit.VectorCheck/"]
  ROOT --> TOOLS["Tools/<br/>ci.sh, e2e-mac.sh, e2e-dotnet.sh, flick-send/, dotnet.sh"]
  ROOT --> DOCS["Docs/<br/>this file, ARCHITECTURE, THREAT_MODEL, DECISIONS, ..."]
  ROOT --> LNX["linux/ (V3 plan)"]
```

| Module | Responsibility | Depends on |
|---|---|---|
| `FlickCore` (Swift) | Messages, framing, handshake, records, transfer with resume, storage rules, `LinkPolicy`, `FilenameSanitizer`, `AimSolver`, gesture detector | Apple SDKs only. No UI |
| `FlickitMac` | Hosts `FlickReceiver`, pairing window, desk panels, toasts, global hotkey (Carbon, no Accessibility permission), link opener | FlickCore |
| `FlickitiOS` / `FlickitShare` / `SharedUI` | Pickers, calibration, flick screen, Mac picker, pairing, Motion Lab (Debug) | FlickCore |
| `Flickit.Core` (.NET) | Port of the Swift responder: protocol, strict JSON, storage with resume, trust and identity stores, `ItemSafety` | .NET BCL only |
| `Flickit.Windows` | DNS-SD advertiser, safe shell open/reveal, known folders | Win32 via P/Invoke |
| `Flickit.App` | Tray, pairing and settings windows, desk cards, notifications, diagnostic log | Windows App SDK |

### Protocol v1 at a glance

Every record on the TCP stream is a 4-byte big-endian length followed by the record (1 to 300,000 bytes). During the handshake a record carries one plaintext message; afterwards every record is a ChaCha20-Poly1305 box with an implicit per-direction counter nonce.

```mermaid
flowchart LR
  subgraph Frame["Record on the wire"]
    L["UInt32 BE length<br/>1 … 300,000"] --> R["record bytes"]
  end
  subgraph Msg["Message inside a record"]
    T["UInt8 type<br/>1 hello … 10 error"] --> HL["UInt32 BE header length<br/>≤ 16,384"] --> H["header: UTF-8 JSON object"] --> P["payload<br/>(chunk only, ≤ 256 KiB)"]
  end
  subgraph Sealed["After the handshake"]
    C["ChaCha20-Poly1305 ciphertext"] --> TAG["16-byte tag"]
    N["nonce = 0x00000000 ‖ UInt64 BE counter<br/>(not sent; AD = 'flickit/v1')"]
  end
  R --> Msg
  R --> Sealed
```

#### Pairing (first contact)

Numeric comparison with a commitment, the construction used by Bluetooth Secure Simple Pairing. The computer commits to its keys and a random nonce before it sees the phone's nonce, so a man in the middle gets one guess in a million per attempt and a failure shows mismatched codes.

```mermaid
sequenceDiagram
  autonumber
  participant I as iPhone (initiator)
  participant R as Mac / PC (responder, pairing armed for 2 min)
  I->>R: hello{mode: pair, s: sI, e: eI}
  Note over R: pick nonce nR<br/>C = SHA256("flickit/v1/commit" ‖ lp(sR) ‖ lp(eR) ‖ lp(sI) ‖ lp(eI) ‖ lp(nR))
  R->>I: hello{mode: pair, s: sR, e: eR, commit: C}
  Note over I: pick nI only after seeing C
  I->>R: pairRequest{n: nI}
  R->>I: pairRequest{n: nR}
  Note over I: verify C, abort on mismatch
  Note over I,R: TH = SHA256("flickit/v1/pair" ‖ lp(m1..m4))<br/>code = HKDF(TH, "flickit/v1 sas", 4 B) mod 10^6<br/>session keys derived, records now encrypted
  I-->>I: show 6 digits
  R-->>R: show 6 digits
  I->>R: pairConfirm{ok} (encrypted)
  R->>I: pairConfirm{ok} (encrypted)
  Note over I,R: each side pins the peer's static key only if both said ok
```

#### Session and transfer (every flick)

```mermaid
sequenceDiagram
  autonumber
  participant I as iPhone
  participant R as Mac / PC
  I->>R: hello{mode: session, s: sI, e: eI}
  alt sI not pinned
    R-->>I: error{notPaired}, close
  else pinned
    R->>I: hello{mode: session, s: sR, e: eR}
  end
  Note over I: close unless sR is the pinned key of the computer it chose
  Note over I,R: ikm = DH(eI,eR) ‖ DH(sI,eR) ‖ DH(eI,sR)<br/>okm = HKDF(ikm, salt: TH, "flickit/v1 keys", 64 B) → kI2R, kR2I
  I->>R: offer{id, kind, name, uti, size, sha256, landing, velocity, url?}
  Note over R: validate everything; resume if a partial with the same digest+size exists
  R->>I: accept{id, resumeOffset}
  loop chunks of ≤ 256 KiB, in order
    I->>R: chunk{id, offset} + bytes
    R-->>I: ack{id, offset} every 4 MiB (≤ 16 MiB in flight)
  end
  I->>R: complete{id}
  Note over R: check length and SHA-256, sanitize name,<br/>move to Downloads/Flick-it, set quarantine / Mark of the Web
  R->>I: ack{id, complete: true}
  Note over R: card flies in along the velocity, lands at the aimed point
```

Key properties: only holders of the pinned static keys can derive the session keys (mutual authentication on the first record that opens); fresh ephemerals give forward secrecy; the counter nonce makes replayed, dropped, reordered or altered records fail.

### What the receiver does with an incoming item

```mermaid
flowchart TD
  A[Record arrives] --> B{"length 1…300,000?"}
  B -- no --> X[close connection]
  B -- yes --> C{"decrypts with kI2R<br/>and the next counter?"}
  C -- no --> X
  C -- yes --> D{"known type, header ≤ 16 KB,<br/>JSON object, right field types?"}
  D -- no --> E["send error, close"]
  D -- yes --> F{offer valid?<br/>kind, 0 ≤ size ≤ cap, hex digest,<br/>finite landing/velocity}
  F -- no --> E
  F -- yes --> G{link?}
  G -- yes --> H{"LinkPolicy: http/https,<br/>has host, ≤ 2,048 chars"}
  H -- no --> E
  H -- yes --> I["open in browser<br/>(re-checked just before opening)"]
  G -- no --> J{"auto-accept on?"}
  J -- no --> K["ask the user<br/>(Mac) / refuse (Windows, for now)"]
  J -- yes --> L[accept, with resume offset]
  K -- accepted --> L
  L --> M{"chunk offset == bytes so far?<br/>no overflow past size"}
  M -- no --> E
  M -- yes --> N[append to partial]
  N --> O{complete?}
  O -- no --> M
  O -- yes --> P{"length and SHA-256 match?"}
  P -- no --> Q["error hashMismatch"]
  P -- yes --> R["sanitize name (no traversal, hidden, control,<br/>bidi, Windows device names), no collisions"]
  R --> S["move to Downloads/Flick-it<br/>quarantine / Mark of the Web"]
  S --> T["card on the desk<br/>double-click: open, unless it can run code → reveal"]
```

### Trust lifecycle

```mermaid
stateDiagram-v2
  [*] --> Unknown
  Unknown --> PairingArmed: user clicks "Pair New Device" (2-minute window)
  PairingArmed --> CodesShown: pair handshake completes
  PairingArmed --> Unknown: window expires
  CodesShown --> Trusted: both users confirm matching codes
  CodesShown --> Unknown: either cancels or codes differ
  Trusted --> Trusted: session handshake with pinned key → transfers
  Trusted --> Unknown: user removes the device ("forget")
  Unknown --> Unknown: session attempt → error notPaired
```

### Aiming

`AimSolver` (pure, unit-tested) turns motion and gesture into a normalized point (0…1, origin top-left):

```mermaid
flowchart LR
  CAL["Calibrate: point at screen centre<br/>store yaw0, pitch0"] --> TILT
  CM["Core Motion attitude"] --> TILT["Tilt<br/>x = 0.5 − gX·wrap(yaw − yaw0)<br/>y = 0.5 − gY·(pitch − pitch0)"]
  SW["Swipe release<br/>angle → x, speed → y"] --> SWP["Swipe point"]
  TILT --> BL["Blend<br/>w·tilt + (1 − w)·swipe<br/>(swipe only without motion)"]
  SWP --> BL
  BL --> CL["clamp 0…1"] --> OUT["offer.landing"]
  OUT --> MAP["receiver maps to the main screen's visible area"]
```

A wrist flick is detected by a Core Motion gesture detector, tuned and regression-tested against recorded traces in `Packages/FlickCore/Tests/FlickCoreTests/Fixtures/motion`.

### Data at rest

| Platform | Identity key and trusted peers | Partial transfers | Received items | Logs |
|---|---|---|---|---|
| iPhone | Keychain (data protection, this device only) | n/a | n/a | Unified log, subsystem `flickit` |
| Mac | Keychain; ad-hoc Debug builds use 0600 files in the sandbox container | App caches folder, named by digest and size | `~/Downloads/Flick-it/` with quarantine | Unified log, subsystem `flickit` |
| Windows | `%LOCALAPPDATA%\Flick-it\identity.key`, `trusted-peers.json`, DPAPI-encrypted | `%LOCALAPPDATA%\Flick-it\Partials\` | `%USERPROFILE%\Downloads\Flick-it\` with Mark of the Web | `%LOCALAPPDATA%\Flick-it\flickit.log` (rotates at 1 MB) |

Nothing in this repository holds a key, a certificate, a team ID or a device ID. Signing values live in `Config/Local.xcconfig`, which is gitignored and created from `Config/Local.xcconfig.example`. Bundle IDs come from your own `FLICKIT_BUNDLE_PREFIX` (default `com.example.flickit`).

### Security summary

| Threat | Mitigation |
|---|---|
| Eavesdropper on the Wi-Fi | ChaCha20-Poly1305 on every record after the handshake |
| Man in the middle during pairing | Commitment before nonces; 6-digit comparison; 1-in-a-million per attempt; failures are visible |
| Impostor phone or computer later | Static keys pinned at pairing; three-way X25519 so only key holders derive session keys |
| Replay, reorder, truncation | Implicit counter nonces; a failed open closes the connection |
| Malformed or oversized input | Record, header, chunk and item caps; strict JSON types; contiguous offsets |
| Malicious file names | Sanitizer: no traversal, hidden files, control or bidi characters, Windows device names, trailing dots |
| Malicious files | Quarantine / Mark of the Web; code-running types are revealed, never launched |
| Malicious links | `http`/`https` only, host required, length cap, checked twice; fixed AppleScript with the URL passed as a parameter (D42) |
| Stolen key file on Windows | DPAPI ties it to the Windows user account |

Full analysis and residual risks: [`THREAT_MODEL.md`](THREAT_MODEL.md). Report vulnerabilities privately: [`../SECURITY.md`](../SECURITY.md).

### Testing strategy

```mermaid
flowchart LR
  U["Unit tests<br/>FlickCore (Swift)<br/>Flickit.Core.Tests (.NET, 73)"] --> V["Protocol vectors<br/>Swift writes protocol-v1.json<br/>.NET VectorCheck: 226 checks"]
  V --> L["Loopback end to end<br/>e2e-mac.sh: flick-send → Mac app<br/>e2e-dotnet.sh: flick-send → .NET headless"]
  L --> D["On-device<br/>iPhone → Mac, iPhone → Windows<br/>-FlickitProbe reachability probe"]
```

| Level | What it proves |
|---|---|
| FlickCore unit tests | Codec, cipher (tamper, replay, reorder, wrong key), key derivation, the whole protocol over an in-memory link (accept, reject, impostors, broken commitments, oversize, lying digests, out-of-order chunks, resume), a real `NWListener` on loopback, aiming, gesture detection on recorded traces |
| Protocol vectors | Swift and .NET agree byte for byte on framing, messages, handshake, keys, records, and refuse the same hostile inputs |
| .NET unit tests | Limits, strict JSON, framing edges, DPAPI stores not in the clear, `ItemSafety`, the receiver driven by a scripted hostile phone |
| `Tools/ci.sh` | Everything above that runs on a Mac, plus every Xcode build and a check that Debug-only hooks are absent from Release |
| Device tests | Local Network permissions, entitlements (D20), firewall, real Wi-Fi |

### Build and release workflow

Users build their own binaries from source; no binaries are committed. Each platform is independent.

```mermaid
flowchart TB
  SRC["Clone the repository"] --> MAC{Target}
  MAC -- "Mac + iPhone" --> X1["cp Config/Local.xcconfig.example Config/Local.xcconfig<br/>set DEVELOPMENT_TEAM, FLICKIT_BUNDLE_PREFIX"]
  X1 --> X2["xcodegen generate"]
  X2 --> X3["swift test / Tools/ci.sh"]
  X3 --> X4["Run FlickitMac (menu bar)"]
  X3 --> X5["Build FlickitiOS for your iPhone<br/>(Xcode or xcodebuild + devicectl)"]
  X5 --> X6["iPhone: Developer Mode on,<br/>trust the developer profile,<br/>allow Local Network"]
  MAC -- "Windows" --> W1["Install .NET 11 SDK"]
  W1 --> W2["dotnet build windows\\Flickit.slnx<br/>run VectorCheck + Core.Tests"]
  W2 --> W3["dotnet publish Flickit.App (self-contained, win-x64)"]
  W3 --> W4["Run Flickit.App.exe, allow the firewall prompt"]
  X4 --> PAIR["Pair: computer › Pair New Device, phone › Pair, compare codes"]
  X6 --> PAIR
  W4 --> PAIR
```

The public repository is produced from the private working repository by `Tools/export-public.sh` (not itself published): it drops private files, swaps in public variants of the contributor notes, scans every path and file against a private list of personal strings, and commits one squashed snapshot. Pushing is a separate, manual step.

### Design decisions worth knowing

| Decision | Why |
|---|---|
| LAN only, no server (rule 1) | Privacy, no accounts, no running cost |
| No third-party code (except Windows App SDK for WinUI) | Smaller attack surface; nothing to audit but platform code |
| Numeric comparison with commitment, not a PIN as a key (pairing) | A 6-digit PIN could be brute-forced offline from one recorded exchange |
| IPv4 over the Wi-Fi interface only on the phone (D19) | Reliable reachability on home networks |
| Mac needs `network.client` as well as `network.server` (D20) | Without it, a sandboxed Mac app silently drops connections from other devices |
| Byte-exact test vectors exported from Swift (D36) | Lets a port in another language prove compatibility before it touches a network |
| Windows uses platform crypto and DPAPI (D38, D39) | Same "platform only" rule as CryptoKit |
| Self-contained Windows App Runtime, portable folder (Windows handover) | Avoids runtime-version mismatches; single-file exe breaks WinRT activation |
| Windows receives over the shared local network, on every adapter (D45, D46) | The PC-hosted hotspot was dropped; same exposure as the Mac, and only paired keys get past the handshake |

All of them, with evidence: [`DECISIONS.md`](DECISIONS.md).

### Known limits

- Share sheet: up to 20 items per flick; in-app pickers send one at a time.
- A send stops if iOS suspends the app mid-transfer; sending again resumes.
- Horizontal aim is relative to where the phone pointed when the flick screen opened.
- Cards land on the main display only.
- Free Apple ID: iPhone builds expire after 7 days; at most 3 sideloaded apps and 10 App IDs per 7 days.
- Windows: not code-signed (SmartScreen warning), no installer, ARM64 untested. See [`WINDOWS.md`](WINDOWS.md) for the full list.

---

## Part 3. Commands

Run from the repository root. macOS commands in zsh, Windows commands in PowerShell.

| # | Purpose | Command |
|---|---|---|
| 1 | Generate the Xcode project | `xcodegen generate` |
| 2 | Run the Swift core tests | `swift test --package-path Packages/FlickCore` |
| 3 | Everything a Mac can check (tests, all builds, Release check) | `Tools/ci.sh` |
| 4 | Build the Mac app | `xcodebuild -project Flick-it.xcodeproj -scheme FlickitMac -configuration Debug -derivedDataPath build build` |
| 5 | Run the Mac app | `open build/Build/Products/Debug/Flick-it.app` |
| 6 | Build the iPhone app for a device | `xcodebuild -project Flick-it.xcodeproj -scheme FlickitiOS -configuration Debug -destination 'generic/platform=iOS' -derivedDataPath build -allowProvisioningUpdates build` |
| 7 | Install and launch on the iPhone | `xcrun devicectl list devices`, then `xcrun devicectl device install app --device <UDID> build/Build/Products/Debug-iphoneos/FlickitiOS.app` and `xcrun devicectl device process launch --device <UDID> <prefix>.ios` |
| 8 | Mac receiver end to end without a phone | `Tools/e2e-mac.sh` |
| 9 | Windows: build and test the core | `dotnet build windows\Flickit.slnx -c Release; dotnet run --project windows\Flickit.VectorCheck -c Release --no-build -- Docs\test-vectors\protocol-v1.json; dotnet run --project windows\Flickit.Core.Tests -c Release --no-build` |
| 10 | Windows: build and run the app | `dotnet publish windows\Flickit.App\Flickit.App.csproj -c Release -p:Platform=x64 -p:RuntimeIdentifier=win-x64 -p:SelfContained=true -o windows\dist\Flick-it; windows\dist\Flick-it\Flickit.App.exe` |

Notes:
- Command 6 registers App IDs with Apple for your team on the first run (it goes online). Alternatively open the project in Xcode, pick the FlickitiOS scheme and your iPhone, and press Run.
- `<prefix>` in command 7 is your `FLICKIT_BUNDLE_PREFIX` (for example `com.yourname.flickit`).
- Command 10 downloads `Microsoft.WindowsAppSDK` from nuget.org on the first restore.
- See what the Apple apps logged: `log show --last 5m --style compact --predicate 'subsystem == "flickit"'`.
