# Testing

Owner: QA / Security Lead. How Flick-it is tested, what each suite covers, how to run it, and what is still unverified.

## 1. Strategy

| Layer | What it proves | Where |
|---|---|---|
| Pure logic | Maths and validators behave on normal, edge and hostile input | `PureLogicTests.swift` |
| Protocol over an in-memory link | The real `Initiator` and `Responder` state machines, with a scriptable Mac host, including hostile peers that tamper, replay, inject and skip steps | `ProtocolTests.swift`, `SecurityTests.swift` |
| Real network stack on loopback | `NWListener`, `NWConnection` and `FlickFramer` carry records and reject bad framing; `FlickSender` pairs with and sends to `FlickReceiver` end to end | `ProtocolTests.swift` (`LoopbackTests`), `IntegrationTests.swift`, `SecurityTests.swift` (`FramerLimitTests`) |
| App builds | FlickitMac, FlickitiOS with FlickitShare, and `flick-send` compile under Swift 6 strict concurrency | `xcodebuild` (section 2) |
| Mac end to end | A Debug Mac app in test mode receives a photo, a PDF and a link from the CLI, digests checked | `Tools/e2e-mac.sh` |
| Manual | UI, animation, aiming, device-only behaviour | Section 4 |

Principles: every incoming byte is hostile, so each validator has a test that feeds it garbage; each threat in `THREAT_MODEL.md` section 6 names the test that covers it; tests use temporary folders and in-memory key stores and never touch the real Keychain.

## 2. How to run

Sandboxed shells block Xcode's build service, SwiftPM caches and CoreSimulator (D4). Run these in a normal terminal from the repository root.

```zsh
swift test --package-path Packages/FlickCore                       # all FlickCore suites
swift test --package-path Packages/FlickCore --filter Security     # only the security suites
xcodegen generate
xcodebuild -project Flick-it.xcodeproj -scheme FlickitMac -configuration Debug -derivedDataPath build build
xcodebuild -project Flick-it.xcodeproj -scheme FlickitiOS -destination 'generic/platform=iOS Simulator' -derivedDataPath build build
Tools/e2e-mac.sh                                                   # Mac receiver end to end with flick-send
Tools/dotnet.sh run --project windows/Flickit.VectorCheck -- Docs/test-vectors/protocol-v1.json   # Windows core vs the vectors (D39)
Tools/dotnet.sh run --project windows/Flickit.Core.Tests          # Windows core unit tests (D39, D41)
Tools/e2e-dotnet.sh                                                # flick-send to the .NET receiver over loopback (D41)
```

The loopback and integration suites open listeners on 127.0.0.1, so local networking must be allowed for the process running the tests.

## 3. Suites

| Suite | File | Covers |
|---|---|---|
| AimSolver | `PureLogicTests.swift` | Calibrated centre, tilt direction, clamping, yaw wrap at pi, swipe-only fallback, speed to height, non-finite input, flick detection thresholds |
| FilenameSanitizer | `PureLogicTests.swift` | Traversal with `/` and `\`, absolute paths, hidden and dot-only names, `:`, trailing dots and spaces, bidi override, control characters and NUL, length cap keeping the extension, fallback extension, unique names |
| LinkPolicy | `PureLogicTests.swift` | Allows http and https; rejects `file`, `javascript`, `ftp`, custom schemes, user info, `@` host tricks, missing host, spaces, empty, over 2,048 characters |
| Message codec | `PureLogicTests.swift` | Round trip; unknown type; truncated and lying lengths; oversized header; payload on a non-chunk; non-object JSON; wrong field types; remote error text never shown |
| Crypto | `PureLogicTests.swift` | Seal and open with counters; tampered, replayed, reordered and wrong-key records fail; both sides derive the same directional keys; an impostor without the static key gets different keys; code is six digits and deterministic; commitment binds the nonce; transcript is unambiguous; bad public keys |
| Offer validation | `PureLogicTests.swift` | Good offer; oversize; negative size; bad and uppercase digests; traversal names; links must be web and empty; file offers can't carry links; landing and velocity clamped |
| Protocol, end to end over an in-memory link | `ProtocolTests.swift` | Pairing pins both sides with matching codes; either side saying no stores nothing; pairing closed when not armed; broken commitment aborts; unpaired phone can't send; impostor Mac and impostor phone rejected; multi-chunk file intact; empty file; link validated; non-web links stopped by the receiver; lying digest discarded; oversize refused; decline reported; interrupted transfer resumes from the partial; tampered and replayed records kill the connection; out-of-order chunk; garbage before the handshake; silent peer times out |
| Network loopback | `ProtocolTests.swift` | Framed records, including a 200 KB one, survive the real stack in both directions; close is seen by the peer |
| Integration | `IntegrationTests.swift` | Real `FlickSender` and `FlickReceiver` over TCP: send before pairing refused, pairing with the Mac user confirming, then a 3 MB file (digest checked) and a link |
| Security: pairing and handshake attacks | `SecurityTests.swift` | Relaying MITM shows different codes on phone and Mac; phone refuses a reply without commitment and never sends its nonce; phone refuses a reflected key; seven low-order points never yield keys and never reach the Mac's screen; offer during pairing and an injected plaintext "yes" pin nothing; offer without handshake; wrong version; chunk past the offered size; early `complete` keeps the partial; poisoned partial caught, deleted and retried; Int64.max offer refused without overflow; 5,000-deep JSON header rejected without a crash; peer names lose control and bidi characters |
| Security: framer limits over real TCP | `SecurityTests.swift` | A raw TCP client sending length 0, 300,001 or 2^32 - 1 fails the connection instead of hanging |
| Security: file key stores | `SecurityTests.swift` | Identity and trust files are 0600 and stable; a corrupt or unreadable identity is an error, not a new key; an unreadable trust list is an error and is not overwritten, and lookups fail closed |
| Security: receiver waiters | `SecurityTests.swift` | Two pending offers with the same peer-chosen ID both resolve |
| Protocol v1 test vectors | `TestVectorTests.swift` | `Docs/test-vectors/protocol-v1.json` equals what the implementation computes from its fixed inputs, byte for byte, with every value also checked against its stated formula; a live pairing's code follows the vectors' transcript rule. Regenerate with `FLICKIT_WRITE_VECTORS=1` (D36) |
| Windows core vectors (.NET) | `windows/Flickit.VectorCheck/Program.cs` | `Flickit.Core` against the same file: constants, keys and fingerprint; both handshakes message by message (decode, re-encode, frame, header fields); commitment, transcripts, DH results and both sides' keys; the code; every record (counter, nonce, seal, open, payload, frame); every frame read back from one stream; every hostile message, record, frame length and low-order key refused with the core's own exceptions. A run against a copy with four planted errors reports all four and fails. Runs in `Tools/ci.sh` when the SDK is present (D39) |
| Windows core unit tests (.NET) | `windows/Flickit.Core.Tests/*.cs` | What the vectors can't reach, 43 tests: message round trips and exact header and payload limits; unknown types, lying lengths, non-object and 2,000-deep JSON refused; header JSON strictness (missing, null and wrongly typed fields, enums as numbers, bad base64 and UUIDs refused; unknown fields ignored; Swift-shaped JSON with raw UTF-8 and upper-case UUIDs decodes); random-key agreement, impostor keys, transcript salting, six-digit codes, commitment and transcript binding, bad and seven low-order keys, key wiping; records in step, tampered, truncated, replayed, reordered and reflected records refused, a failed open leaves the counter alone, nonce layout, no chunk-sized allocations; framing bounds, one-byte-at-a-time streams, truncation, the fingerprint. Removing the payload rule from the core made exactly the payload test fail. A plain program with its own runner, no test packages; runs in `Tools/ci.sh` |
| Windows receiver (.NET) | `windows/Flickit.Core.Tests/{Validation,Storage,Receiver}Tests.cs` | 29 more tests (72 in all). File names: traversal, hidden names, forbidden and invisible characters, Windows device names, the 200-byte cap. Links and offers: web only, digests, sizes and limits, landing and velocity clamped, text kept as .txt. Storage: in-order appends, overlap, gap, overflow, digest mismatch, resume with the digest state, unique names. Key and trust files: 0600, fail closed, never overwritten. The real `FlickReceiver` over loopback, driven by a scripted phone: pairing with matching codes, either side saying no, pairing closed, unpaired phone, a 9 MB file with acks, several items and a link on one connection, out-of-order chunk, lying digest, oversize offer, resume after a drop, garbage before the handshake. Removing the chunk-order rule made the storage test fail |
| Swift to .NET end to end | `Tools/e2e-dotnet.sh` | The real `flick-send` (with `--host`) pairs with the .NET headless receiver on 127.0.0.1 and sends a photo, a PDF, a link, 20 MB, an empty file, a reserved name and a batch of three with text; every file is checked by SHA-256, and a stranger holding the pinned key under another identity is refused with `notPaired`. Runs in `Tools/ci.sh` when the SDK is present |

Known nondeterminism: `relayingAttackerShowsDifferentCodesOnPhoneAndMac` fails by design with probability 1 in 10^6 (two independent codes collide). `reusedOfferIDNeverStrandsAWaiter` uses short sleeps to order two calls; it passes in either order.

## 4. Manual demo checklist

Run after each phase that touches UI or the apps. Tick each item.

**Mac receiver**
- [ ] Launch FlickitMac: a menu-bar icon appears, no Dock icon. The menu shows Pair New Device, Show/Hide Desk, Clear Desk, Open Received Folder, Settings.
- [ ] Control-Option-Command-D toggles the desk.
- [ ] Settings: auto-accept, size cap and toasts persist across relaunch.

**Pairing**
- [ ] Without Pair New Device open, pairing from the phone or `flick-send pair` fails with "isn't accepting new devices".
- [ ] With it open, both screens show the same six digits. Codes Match on both sides pairs; the phone appears under Paired Devices.
- [ ] "They Don't Match" on either side stores nothing on either side.
- [ ] Closing the pairing window while a code is shown cancels the attempt on both sides.
- [ ] Leave a code unanswered on the Mac after confirming on the phone: within about 3 minutes both sides report that pairing didn't finish, and Pair New Device works again.
- [ ] Forget a device on the Mac: its next send fails with "isn't paired".

**Sending (CLI, Simulator, then device)**
- [ ] A photo, a PDF and a link land as cards near the aimed spot; the link opens as a browser tab.
- [ ] Files appear in `~/Downloads/Flick-it/` with the original name, a numbered name on collision, and `xattr -p com.apple.quarantine <file>` shows a quarantine value.
- [ ] `flick-send send .hidden-test.txt` lands as `hidden-test.txt` (not hidden) inside `~/Downloads/Flick-it/`. Traversal names are covered by unit tests, because the CLI already sends only the last path component.
- [ ] A link typed as `file:///etc/passwd` or `ftp://example.com` is refused on the phone, and `flick-send send ftp://example.com` is refused by the CLI.
- [ ] With auto-accept off, a toast asks; Decline sends nothing; no answer within 60 s declines.
- [ ] A file above the size cap is refused with the Mac's limit in the message.
- [ ] Kill the connection mid-transfer (turn Wi-Fi off), reconnect, resend: progress resumes from where it stopped and the digest matches.

**Desk**
- [ ] Drag a card; double-click opens it; drag out to Finder saves a copy; the context menu offers Reveal in Finder, Copy and Remove from Desk; Clear Desk empties it.
- [ ] Reduce Motion: cards appear without the fly-in.

**Build hygiene**
- [ ] Release has no test hook: build FlickitMac with `-configuration Release`, then `strings build/Build/Products/Release/Flick-it.app/Contents/MacOS/Flick-it | grep -c FlickitTestAutoPair` prints 0.
- [ ] `codesign -d --entitlements - build/Build/Products/Debug/Flick-it.app` lists only app-sandbox, network.server and files.downloads.read-write.
- [ ] After testing, Forget "E2E CLI" and any Simulator devices on the Mac if you don't want them trusted (the script reuses one CLI identity in `build/cli-state`; Debug and Release share one trust list).

## 5. Not yet verified

| Item | Why it matters | How to verify |
|---|---|---|
| Device tilt aiming on the real iPhone | The Simulator has no motion data, so only swipe aiming has run | Calibrate, then flick at each corner of the Mac screen; cards should land within about 15% of the aimed corner |
| Copy, then flick (D35) | One gesture from Photos or Files | Bind Back Tap › Double Tap to Flick What I Copied; in Photos touch and hold › Copy (try 3 photos); double-tap the back: Flick-it opens with them, armed; flick. With nothing copied it says so. Denying the paste question shows the same message |
| Hands-free flick (D33) | Sends without touching the phone; must not misfire | Open the share sheet, wait without touching, flick: it sends. After 30 s the hint says to tap the card; tap, then flick. Record Settings › Developer › Motion Lab › 60 s ready, no flick; `Tools/motion-pull.sh` must report 0 false flicks |
| Desk removal (D34) | Removing many cards was one right-click each | Land 4 cards: hover shows ×; Command-click two, Delete removes them; the pill clears the rest; files stay in the received folder |
| Direct link and speed (D29, D32) | The Mac's Wi-Fi is weak; the direct link should be much faster nearby | Send a photo near the Mac and one from another room; the phone's status line names the route and speed; the Mac's log (category Transfer) shows the phases |
| Resume after a drop (D30) | A batch died after 20 s on the device | Start a 4-photo batch, then walk out of range or toggle Wi-Fi mid-send; it should say "reconnected once" and every photo should land exactly once |
| Tilt aim from the share sheet (D31) | The share sheet couldn't see the app's calibration | Calibrate in the app, then Share from Photos: the aim preview should show the dot, not "Swipe angle aims" |
| Share sheet with 2 or more photos (Photos) and 2 or more files (Files): Flick-it must be listed | D28: the old count-key rule hid it for multi-select; `Tools/check-share-rule.swift` covers the rule offline, the device covers iOS's own evaluation | Select 3 photos, Share, Flick-it appears, one flick lands all 3 as a stack; repeat with 3 files in Files |
| Share Extension on device: Photos and Safari, Local Network prompt from inside the extension, sending directly from it | Spike (c) and Phase 4 exit criteria; the extension runs with a low memory ceiling | Share a photo and a Safari page; accept the Local Network prompt; both land |
| A video of 500 MB or more on device, from the app and from the Share Extension | Definition of done; proves streaming stays within the extension's memory limit | Share a long 4K video; watch memory in Xcode's debug gauge; the digest must match on the Mac |
| App Groups and shared keychain group on the free team | Spike (a); decides whether the extension shares the app's pairing (D10) | Device provisioning (needs the owner's yes) |
| AWDL and client-isolated Wi-Fi | `includePeerToPeer` is on but untested on hardware | Pair and send on a network with client isolation, and with the Mac not on Wi-Fi |
| Mac pairing deadline | Fixed in review; a unit test would wait 180 s | The manual pairing item above |
| Release configuration end to end | Only Debug builds have run | The Release items above |

## 6. Simulator runs on 22 Nov 2026

| Flow | Result |
|---|---|
| iOS app: discover, pair, flick a link | Found "MBA", both sides computed 246561, landed at (0.58, 0.36), tab opened |
| Safari › Share › Flick-it | Extension discovered the Mac, paired on its own (844481), landed at (0.38, 0.40) |
| `Tools/ci.sh` | 93 tests in 14 suites, every target builds (Debug and Release), 0 warnings, no test hook in Release |
