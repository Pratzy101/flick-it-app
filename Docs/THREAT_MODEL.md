# Threat model

Owner: QA / Security Lead. Covers protocol v1, FlickCore, the Mac receiver, the iOS sender and the Share Extension as of the Phase 0 to 4 review (22 Nov 2026). Protocol details are in `ARCHITECTURE.md`; the reasons behind them are in `DECISIONS.md`.

## 1. Summary

Flick-it moves one item at a time from a phone (or its Share Extension, or the `flick-send` CLI) to a Mac on the same network. Nothing touches a server. Within the stated attacker model, the design holds:

- Content and offer metadata are confidential and tamper-evident on the wire (ChaCha20-Poly1305 with per-direction keys from three X25519 operations).
- Only devices the Mac user has paired, by comparing a 6-digit code, can deliver anything. An unpaired device can only attempt to pair, and only while the Mac user has pairing open.
- A man in the middle during pairing succeeds with probability 1 in 10^6 per attempt, and every failed attempt shows mismatched codes.
- Received files cannot escape `~/Downloads/Flick-it/`, are quarantined, and are verified by SHA-256 before they appear. Only `http` and `https` links ever reach `NSWorkspace`.

The main residual risks are human (confirming codes without comparing them), metadata in clear text, denial of service by anyone on the LAN, and the weaker file-based key store used by ad-hoc signed Mac builds (section 7).

## 2. Assets

| # | Asset | Where it lives | Why it matters |
|---|---|---|---|
| A1 | Content of flicked items (photos, videos, documents, links) | Phone temp folder, wire, Mac `~/Downloads/Flick-it/`, Mac partials in Caches | Private user data |
| A2 | Mac trust list (pinned sender public keys) | Mac data-protection Keychain, or the fallback file `Application Support/Flick-it/trusted-peers.json` in the app container | Whoever is on it can push files to the Mac and open links in its browser |
| A3 | Phone trust list (pinned Mac keys) | iOS Keychain (app and extension each have their own) | Decides which Mac receives the user's content |
| A4 | Long-term identity keys (Curve25519 private keys) | Keychain; Mac fallback `identity.key` (0600); CLI `identity.key` (0600) | Stealing one lets an attacker impersonate that device to its pinned peers |
| A5 | Session keys | Memory only, per connection | Decrypt one connection |
| A6 | The Mac's integrity: file system outside the received folder, browser, launched apps | Mac | Path traversal, auto-opened content, dangerous file types |
| A7 | Availability of the receiver | Mac listener | Denial of service |
| A8 | Metadata: device names, static public keys, that a transfer happened, item sizes | Bonjour, hello messages, traffic shape | Tracking and profiling on a shared network |

## 3. Entry points and trust boundaries

| Entry point | Reachable by | Before authentication | Code |
|---|---|---|---|
| Mac TCP listener `_flickit._tcp`, any interface, plus AWDL | Anyone who can route to the Mac | Framer, message decoder (JSON), hello handling, pairing slot, `notPaired` reply | `Transport/NetworkTransport.swift`, `Protocol/Message.swift`, `Session/Responder.swift`, `Receiver/FlickReceiver.swift` |
| Bonjour advertisement and TXT (`v`, `fp`) | Anyone on the link | Read only | `Receiver/FlickReceiver.swift` (`start`) |
| Phone Bonjour browser | Anyone on the link can advertise a fake Mac | Service name and TXT shown in the picker | `Sender/FlickSender.swift` (`FlickBrowser`), `Apps/SharedUI/MacPickerView.swift` |
| Phone outbound connection | The endpoint Bonjour resolved | Hello reply parsing, pairing commitment | `Session/Initiator.swift` |
| Mac UI: pairing prompt, toasts, cards | Strings from paired or pairing peers | Peer name, file name, link | `Apps/FlickitMac/UI/*`, `Apps/FlickitMac/Desk/*` |
| Received files opened by the user | Paired peers | Default app via `NSWorkspace`, Quick Look thumbnails | `Apps/FlickitMac/Desk/CardPanel.swift`, `Desk/Thumbnailer.swift` |
| Share sheet input | Any app on the phone that shares | `NSItemProvider` types and file URLs | `Apps/SharedUI/ItemLoader.swift` |
| Clipboard input (D35) | Whatever any app last copied | `UIPasteboard` item providers, read only when the user runs Flick What I Copied | `Apps/FlickitiOS/Views/RootView.swift`, then `ItemLoader` as above |

## 4. Attackers

| ID | Attacker | Capabilities | In scope |
|---|---|---|---|
| T1 | Passive observer on the same Wi-Fi or AWDL | Sees all packets and mDNS | Yes |
| T2 | Active attacker on the LAN | ARP or DHCP spoofing, rogue Bonjour services, can sit in the middle of TCP, inject, drop, replay, reorder | Yes |
| T3 | Unpaired device that knows the protocol | Connects directly, sends arbitrary bytes, tries to pair while pairing is open | Yes |
| T4 | A paired device that is stolen, compromised or malicious | Holds a pinned key; can send anything the protocol allows | Yes (limit the damage) |
| T5 | A fake Mac (impersonator) targeting the phone | Advertises a lookalike Bonjour name, answers handshakes | Yes |
| T6 | Another app or process on the same Mac or iPhone | Same-user code execution | Mostly out of scope (noted where the design changes the picture) |
| T7 | Physical access, root, or a compromised OS | Anything | Out of scope |

## 5. Security design in one page

- **Identity:** each device holds a long-term X25519 key (`Keys/KeyStores.swift`). Keychain items are generic passwords, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, not synchronizable, in the data-protection keychain.
- **Pairing (numeric comparison with commitment, D6):** the Mac commits to `SHA256(sR, eR, sI, eI, nR)` before it learns the phone's nonce; the phone reveals `nI` only after receiving the commitment and checks it on receipt of `nR`. Both derive the code with HKDF from a transcript hash over the exact bytes of all four messages, length-prefixed (`Crypto/HandshakeCrypto.swift`, `Session/Initiator.swift` `beginPairing`, `Session/Responder.swift` `pair`).
- **Confirmation and pinning order:** both sides exchange `pairConfirm` over the now-encrypted channel. The Mac pins only after both users said yes, then sends its yes; the phone pins only on receiving that yes and only if its own yes was delivered. Either "no" ends it. The Mac's decision is bounded by a 180 s deadline (fixed in this review).
- **Session:** `DH(eI,eR) || DH(sI,eR) || DH(eI,sR)` through HKDF-SHA256 salted with the transcript hash (D8). The Mac refuses unpinned initiator keys with `notPaired`; the phone refuses any Mac whose static key is not the pinned one (`peerMismatch`). The first record that opens authenticates its sender. No key-compromise impersonation: knowing one side's static key is not enough to impersonate the other side to it.
- **Records:** ChaCha20-Poly1305, implicit 64-bit counter nonce per direction, fixed associated data. Any replayed, reordered, dropped or altered record fails to open and closes the connection (`RecordCipher`).
- **Limits:** records 1 to 300,000 bytes, enforced in the framer before buffering; headers 16 KiB of JSON object only; chunk payload 256 KiB; pre-hello timeout 15 s, idle 30 s, at most 8 concurrent connections; one pairing slot.
- **Transfer:** offers are validated before anything happens (`ValidatedOffer`); chunks must arrive in order and stay within the offered size; the file is hashed as it streams and verified before it is moved; partials are content-addressed and re-hashed on resume (`Transfer/Transfer.swift`).
- **Storage:** single sanitized path component, no hidden names, no control, bidi or zero-width characters, 200 bytes max, collision-free names, quarantine attributes plus `LSFileQuarantineEnabled`, partials 0600 (`Storage/FilenameSanitizer.swift`, `ReceivedStorage.finalize`).
- **Links:** `LinkPolicy` allows only `http`/`https` with a host, no user info, no whitespace or control characters, 2,048 characters max. The Mac re-checks the scheme before every `NSWorkspace` call (`AppModel.isWebLink`, `CardPanel.openItem`).
- **Mac sandbox:** App Sandbox with only `network.server` and `files.downloads.read-write`; hardened runtime; no outbound network entitlement.

## 6. STRIDE

| # | Category | Threat | Attacker | Mitigation | Code | Test |
|---|---|---|---|---|---|---|
| S1 | Spoofing | Unpaired device sends an item | T3 | Session needs a pinned `sI`; `notPaired` otherwise; pairing needs the armed slot and both users' yes | `Responder.runSession`, `FlickReceiver.reservePairingSlot` | `unpairedPhoneCannotSend`, `pairingIsRefusedWhenNotArmed`, `offerWithoutHandshakeIsRefused`, integration "sending before pairing is refused" |
| S2 | Spoofing | Device claims a pinned phone's public key (it is visible in clear text) | T2, T3 | Keys need `DH(sI, eR)`; nothing is processed until a record opens | `HandshakeCrypto.responderKeys` | `impostorPhoneClaimingAPinnedKeyCannotTalk`, `impostorWithoutTheStaticKeyGetsDifferentKeys` |
| S3 | Spoofing | Fake Mac receives the user's items | T5 | Phone requires the pinned `sR`; the offer is sealed under a key that needs `DH(eI, sR)` | `Initiator.openSession` | `impostorMacIsRejected` |
| S4 | Spoofing | MITM during pairing, including key grinding | T2 | Commitment before nonce reveal; SAS over the full transcript; 1 in 10^6 per attempt | `Initiator.beginPairing`, `Responder.pair` | `aBrokenCommitmentAbortsPairing`, `relayingAttackerShowsDifferentCodesOnPhoneAndMac`, `phoneRefusesAPairReplyWithoutCommitment` |
| S5 | Spoofing | Reflection: a "Mac" echoes the phone's own key | T5 | Both sides reject a peer static key equal to their own | `Initiator.beginPairing`, `Responder.pair` | `phoneRefusesAMacReflectingItsOwnKey` |
| S6 | Spoofing | Low-order or zero public keys force a predictable shared secret | T2, T3 | Reject the all-zero key; reject any all-zero DH output | `HandshakeCrypto.publicKey`, `concat` | `rejectsBadPublicKeys`, `lowOrderPointsNeverProduceSessionKeys`, `macRefusesALowOrderEphemeralBeforeShowingACode` |
| S7 | Spoofing | Forged "yes" during pairing | T2 | `pairConfirm` travels encrypted under transcript-bound keys | `Responder.pair` | `plaintextConfirmInjectedAfterKeyExchangeIsRejected`, `offerDuringPairingIsRefused` |
| S8 | Spoofing | Lookalike Bonjour name or bidi-spoofed Mac name in the phone's picker | T5 | Codes must match on both screens; pinned key checked every session | `MacPickerView`, `FlickSender.pinnedPeer` | Manual; see residual R8 |
| T1 | Tampering | Modify, replay, reorder or drop records | T2 | AEAD with counter nonces; any failure closes the connection | `RecordCipher` | `tamperedRecordFails`, `replayedRecordFails`, `reorderedRecordsFail`, `tamperedRecordMidTransferKillsTheConnection`, `replayedRecordIsRejected` |
| T2 | Tampering | Corrupt content, poison a partial, lie about the digest | T4, disk | Streaming SHA-256 checked before the move; mismatch discards the partial | `IncomingFile.verify`, `Responder.receiveFile` | `lyingDigestIsCaughtAndNothingIsSaved`, `poisonedPartialIsCaughtDiscardedAndRetried` |
| T3 | Tampering | Path traversal, hidden files, bidi tricks in file names | T4 | Sanitizer on the offer and again at finalize | `FilenameSanitizer.sanitize`, `ReceivedStorage.finalize` | `FilenameSanitizerTests`, `sanitizesTraversalNames` |
| T4 | Tampering | Out-of-order, overlapping or oversized chunks; early `complete` | T4 | Offset must equal bytes written; bound by offered size; `complete` needs every byte | `IncomingFile.append`, `Responder.receiveFile` | `outOfOrderChunkIsRejected`, `chunkPastTheOfferedSizeIsRejected`, `completeBeforeAllDataIsRefusedAndThePartialIsKept` |
| T5 | Tampering | Version or mode downgrade | T2 | Exact version check; mode and version inside the transcript | `Initiator.validate`, `Responder.run` | `wrongProtocolVersionIsRefused` |
| R1 | Repudiation | A paired device denies sending an item | T4 | Not a goal. The Mac shows the sending device's pinned name on each toast and card; logs record kind, size and ID only | `AppModel.handle` | n/a |
| I1 | Information disclosure | Read content or offer metadata on the wire | T1, T2 | Everything after the hello exchange is sealed; forward secrecy from ephemerals | `MessageChannel.enableEncryption` | `bothSidesDeriveTheSameKeys`, `wrongKeyFails` |
| I2 | Information disclosure | Device names, static public keys and Mac computer name in clear text | T1 | Accepted for v1 (R4) | `HelloHeader`, Bonjour | n/a |
| I3 | Information disclosure | Keys or content in logs | T6 | Release logs carry kind, size, ID, fingerprint and landing point only, never names, links, codes or content; the code is logged only in DEBUG test mode. Windows: `flickit.log` is local to the user's profile and keeps sanitized peer names and item names (`DeviceName.Clean`, `FilenameSanitizer`) for diagnosing the PC, never codes, keys or content | `AppModel.log`; Windows `AppLog` | Review |
| I4 | Information disclosure | Free-form error text from the peer shown to the user | T4, T5 | Wire errors are codes mapped to local text | `ErrorHeader.flickError` | `remoteErrorsMapToLocalText` |
| I5 | Information disclosure | Keys at rest | T6, T7 | Keychain `ThisDeviceOnly`; file fallback 0600 inside the sandbox container | `KeychainItem`, `SecureFile` | `identityFileIsOwnerOnlyAndStable`, `trustFileRoundTripsAndIsOwnerOnly` |
| D1 | Denial of service | Oversized length prefix, huge header, deep JSON nesting | T3 | Framer rejects bad lengths before buffering; 16 KiB header cap; JSON object only; parser depth limit | `FlickFramer.handleInput`, `Message.decode` | `badLengthPrefixFailsTheConnection`, `rejectsOversizedHeader`, `deeplyNestedHeaderIsRejectedWithoutCrashing` |
| D2 | Denial of service | Connection or slot exhaustion | T2, T3 | 8 connections, 15 s pre-hello, 30 s idle, one pairing slot with a 180 s deadline | `FlickReceiver.accept`, `Responder` | `silentPeerTimesOut`; R6 |
| D3 | Denial of service | Disk exhaustion | T4 | Per-item cap (0.1 to 64 GB, default 8), free-space check with a 64 MiB margin, stale partials deleted after 2 days | `ValidatedOffer.validate`, `Responder.receiveItem`, `removeStalePartials` | `oversizeOfferIsRefused`, `hugeOfferToAnUncappedReceiverIsRefusedNotACrash` |
| D4 | Denial of service | Stranded waiters hang connections | T4 | Offer IDs reused while pending decline the older waiter (fixed in this review); cancellation resolves waiters | `FlickReceiver.decideOffer`, `decidePairing` | `reusedOfferIDNeverStrandsAWaiter` |
| E1 | Elevation of privilege | `file://`, `javascript:` or custom-scheme links | T4 | `LinkPolicy` on both ends plus a scheme check before every `NSWorkspace.open` | `LinkPolicy`, `AppModel.isWebLink` | `LinkPolicyTests`, `nonWebLinksNeverReachTheMac` |
| E2 | Elevation of privilege | Received executable or script opened by double-click | T4 | Quarantine (Gatekeeper prompt), files land 0600 (no execute bit), only on user double-click | `ReceivedStorage.markQuarantined`, `CardPanel.openItem` | Manual; R9 |
| E3 | Elevation of privilege | The receiver escapes its sandbox | T4 | App Sandbox, two entitlements, hardened runtime | `FlickitMac.entitlements`, `project.yml` | Audit |
| E4 | Elevation of privilege | Debug auto-pair hook enabled on a shipped build | T3 | `#if DEBUG` around every use; `DEBUG` is defined only for the Debug configuration | `AppModel.testAutoPair` | Manual Release check in `TESTING.md`; R2 |

## 7. Residual risks

| # | Risk | Severity | Notes and mitigation |
|---|---|---|---|
| R1 | **SAS bound.** An active MITM during pairing wins with probability 1 in 10^6 per attempt. | Low | Each attempt needs the Mac user to have pairing open and to see a code; a failed attempt shows different codes. Pairing stays open after a failure until it expires, so an attacker can retry within the 120 s window, but every retry raises a visible prompt. |
| R2 | **DEBUG test hook.** Launching a Debug build with `-FlickitTestAutoPair YES` arms pairing for an hour and auto-confirms every code, so any LAN device can pair and then send files and open links. | Low (Debug only) | Compiled out of Release (`Tools/ci.sh` checks the Release binary for the flag name). **Fixed 22 Nov:** the hook now reads only this launch's arguments (`ProcessInfo.processInfo.arguments`), never stored defaults. `Tools/e2e-mac.sh` relaunches the app in normal mode when it finishes. The owner's day-to-day build is Debug, so treat Debug builds as test builds and do not leave them running on untrusted networks. |
| R3 | **File-fallback key store for ad-hoc signed Mac builds.** Without the Keychain entitlement the data-protection Keychain reports "not found" on read but refuses writes. Identity and trust list then live in `identity.key` and `trusted-peers.json` (0600) in the app container. | Medium (ad-hoc builds) | (a) Weaker anchor: any non-sandboxed process of the same user can read the identity key or add a trusted key, subject to macOS 14+ App Data prompts; the Keychain item would be ACL-bound to the app. (b) Split brain: before the Manager's fix on 22 Nov, `KeychainTrustStore` wrote the fallback file and then read only the Keychain, so the Mac answered `notPaired` right after a successful pairing. It now sets a sticky `usingFallback` flag and checks the file whenever the Keychain read is empty, and `KeychainIdentityStore` prefers an existing key file over minting a new one. (c) Which store wins depends on what exists: a later properly signed build keeps using the files; Debug and Release share one container and so one trust list. (d) Unreadable files are now errors instead of silently replaced (fixed in this review). (e) **Fixed 22 Nov:** `KeychainItem` sits behind a `SecretItem` protocol, and `KeyStoreFallbackTests` drives both stores with a fake Keychain that says "not found" and refuses writes. Prefer a signed build with Keychain access for daily use. |
| R4 | Clear-text metadata: hello messages carry the device name and the static public key; Bonjour carries the Mac's computer name and key fingerprint. | Low | A passive observer can track devices across networks and see when and roughly how much is sent. Encrypting statics (Noise XX or IK style) is a possible v2 change. |
| R5 | Human factor: a user taps Codes Match without comparing, for example when an attacker grabs the single pairing slot first and the real phone shows "not accepting" instead of a code. | Medium | Inherent to numeric comparison. The prompts ask "Does <device> show the same code?" **Fixed 22 Nov:** Codes Match no longer has a Return-key default. Still suggested: phone copy that says "if your Mac shows a code you did not expect, cancel it". |
| R6 | Denial of service by anyone on the LAN: 8 connection slots can be held (replaying a pinned phone's clear-text key gets past `notPaired` and holds a slot for 30 s); the pairing slot can be occupied while pairing is open; a fake Mac with the real fingerprint can shadow the real one in the phone's list. | Low | LAN attackers can deny service anyway. Possible hardening: a 5 s deadline for the first encrypted record, a per-address connection cap, trying every endpoint whose fingerprint matches. |
| R7 | A paired device is fully trusted: with auto-accept on (default) it can drop any file type up to the cap and open any http(s) URL in the Mac's browser without a click, with no rate limit or card limit. | Medium | Design choice from the handoff. Mitigations available: Forget the device, turn off auto-accept. **Fixed 22 Nov:** the desk keeps at most 50 cards (oldest leaves first; files stay in the folder), and links auto-open at most once every 3 s (the rest land as cards). A live session from a device that was just forgotten continues until it ends. |
| R8 | Bonjour service names come from anyone on the network. | Low | **Fixed 22 Nov:** `FlickBrowser` applies `Initiator.cleanName` (no controls or bidi overrides, 64 characters). Plain lookalike names remain possible; codes still have to match. |
| R9 | Dangerous file types (`.command`, `.terminal`, `.fileloc`, `.webloc`, `.pkg`, `.jar` and similar) open in their default app on double-click. Quick Look thumbnails are generated automatically for items the peer labels photo or video. | Low | Quarantine, the missing execute bit and Gatekeeper cover the common cases; Quick Look generators are sandboxed. **Fixed 22 Nov:** double-click reveals executables, scripts, packages, apps, location files and disk images in Finder instead of opening them (`CardPanel.runsCodeWhenOpened`). Still suggested: thumbnail only when the file's real type is image or movie. |
| R10 | "LAN only" is enforced by authentication, not by the socket: the listener accepts on every interface, and a rogue Bonjour record could point the phone at an off-LAN host. | Low | No content flows to an unauthenticated peer. Suggested: `acceptLocalOnly` on the listener after checking AWDL and the Simulator still work. |
| R11 | The Mac pins the phone before sending its final yes. If that yes is lost, the Mac trusts a phone that does not trust it back, and the Mac UI reports failure. | Low | Intended (the reverse would strand the phone). The device appears in Paired Devices and can be forgotten. |
| R12 | A paired device can learn whether the Mac holds a partial for a given digest (the resume offset). | Info | Only between paired devices. |
| R13 | `SecureFile.write` writes atomically, then sets 0600, so the new file briefly has umask permissions. | Low | Parent folders are 0700 (sandbox container, `~/Library`), so other users cannot reach it. |
| R16 | The listener also accepts over the direct link (AWDL, D29), so devices within radio range can reach it without being on the network. | Low | Same authentication as on Wi-Fi: no session without a pinned key, no pairing unless the Mac user opens Pair New Device and compares codes. Raises the reach of R6 (connection-slot denial of service) from the network to anyone nearby. |
| R17 | A newer session from a paired phone closes that phone's older connections (D30). | Info | Needs the phone's own pinned key and affects only its own transfers. |
| R18 | The Mac app may send Apple Events to five browsers to reuse a tab for flicked links (D42). | Low | Fixed script source; the link is a parameter, never script text; http and https only, at most one auto-open every 3 s; sandbox exception lists only those browsers; macOS asks the owner before the first event. |
| R19 | The Windows receiver listens on every adapter, port 8765, and advertises `_flickit._tcp` on all interfaces (D45, D46). Setup adds firewall rules that let the local subnet reach it on every network profile, Public included (D50). | Low | Any device on the PC's subnet can open a connection, but only a paired device with a pinned key gets past the handshake, and pairing needs the open pairing window and matching 6-digit codes. R6 (connection-slot denial of service) applies. Rules are `LocalSubnet` only and removed on uninstall. The mDNS rule names no program, so anything listening on UDP 5353 is reachable from the subnet; tying it to the DNS Client service is to check on the PC first. Don't run the app on an untrusted network. Nothing listens unless the app is running. |
| R20 | Setup's elevated firewall step (D50) runs with admin rights. | Low | It takes no path: it allows only the `Flickit.App.exe` beside the running Setup and touches only the "Flick-it" group and block rules for that exe. Its command line is parsed exactly (`--firewall add|remove`, tested). Unsigned Setup (D49): the UAC prompt shows an unknown publisher. Accepted limit of a per-user install: the elevated exe (`Flick-it Setup.exe` in the install folder, or the uninstaller's copy in %TEMP%) is user-writable, so same-user malware could replace it and wait for a UAC yes, or replace `Flickit.App.exe` and inherit its rule. Such malware already runs as the user. |
| R21 | The TXT key `os` and Windows' network name are shown to the user (D51, D50). | Low | Both untrusted: `os` counts only as exactly `windows` or `mac`; network names are stripped of control characters and `&`, and capped at 40 characters before going into the tray menu. |
| R14 | Unverified on hardware: the Share Extension's Local Network prompt and memory limit, a 500 MB+ video, device tilt, App Group and keychain group provisioning on the free team (D9). | Open | See `TESTING.md`. |

## 8. Review log

| Date | Scope | Verdict | Changes made by QA |
|---|---|---|---|
| 22 Nov 2026 | Phases 0 to 3, Phase 4 Share Extension code, entitlements, privacy strings | PASS, pending green `swift test` with the new tests | Mac pairing decision deadline (`Responder.pair`); overflow-safe free-space check (`Responder.receiveItem`); reused offer IDs no longer orphan a waiter (`FlickReceiver.decideOffer`); unreadable key and trust files are errors (`FileIdentityStore`, `FileTrustStore`); record-length limit corrected in `ARCHITECTURE.md`; `SecurityTests.swift` added (22 tests). |
| 22 Nov 2026 | Manager follow-up on QA's open items | PASS (93 tests, all targets build, 0 warnings) | DEBUG hook reads launch arguments only; no Return default on Codes Match; dangerous types revealed not opened; desk card cap and link rate limit; Bonjour names cleaned; extension clears stale temp copies; `SecretItem` seam plus `KeyStoreFallbackTests`; privacy manifests; CLI keeps one test identity; send cancellation closes the connection. |
| 22 Nov 2026 | Device bring-up (Manager) | Notes | Mac entitlements now `app-sandbox`, `network.server`, `network.client`, `files.downloads.read-write` (D20). AWDL off (D17). Debug-only `-FlickitProbe` / `-FlickitForgetMacs` on iOS (D24). New residual risk R15 below. |
| 23 Nov 2026 | Direct link, resume and takeover, shared aim settings, timing (Manager) | Notes | Listener and phone browse allow peer-to-peer (D29, R16); retry limited to lost connections, one extra attempt (D30); takeover only for the same authenticated peer (R17); shared aim item capped at 4 KB and sanitized (D31); timing logs carry kinds and numbers only (D32). |

**R15 (Low).** An unauthenticated `notPaired` reply makes the phone forget that Mac (D22). A LAN attacker can therefore force a re-pair, but re-pairing needs matching codes on both screens, so this is a nuisance, not a bypass.
