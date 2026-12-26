# Architecture

Flick-it sends one item at a time from an iPhone (or its Share Extension, or the `flick-send` CLI) to a Mac on the same LAN. The Mac shows the item as a card on a see-through desk at the spot the phone aimed at.

```mermaid
flowchart LR
  subgraph iPhone
    A[FlickitiOS app] --> C
    B[FlickitShare extension] --> C
    C[FlickCore: FlickSender]
  end
  subgraph Mac
    D[FlickCore: FlickReceiver] --> E[FlickitMac menu-bar app]
    E --> F[Desk: one NSPanel per card]
    E --> G[~/Downloads/Flick-it]
    E --> H[Default browser for links]
  end
  C -- "Bonjour _flickit._tcp, then TCP + E2E encryption" --> D
```

## Components

| Part | Location | Notes |
|---|---|---|
| FlickCore | `Packages/FlickCore` | Pure Swift package, macOS 14 / iOS 17. All protocol, crypto, transfer, storage and aiming logic, plus its tests. No UI. |
| Mac app | `Apps/FlickitMac` | `MenuBarExtra`, `LSUIElement`, App Sandbox (`network.server`, `files.downloads.read-write`). Hosts `FlickReceiver`. |
| iOS app | `Apps/FlickitiOS` | Pickers, calibration, flick screen. Hosts `FlickSender`. |
| Share Extension | `Apps/FlickitShare` | Compact picker plus flick screen; sends directly with `FlickSender`. |
| CLI sender | `Tools/flick-send` | macOS command-line target that sends a file or link. Test harness for the Mac receiver. |

## Wire protocol (v1)

Byte-exact test vectors for the framing, messages, handshake and records are in `Docs/test-vectors/protocol-v1.json` (D36); another implementation must reproduce them. Below, `lp(x)` is `x` prefixed with its length as a `UInt32` big-endian.

### Records

TCP via `NWConnection`. `FlickFramer` (an `NWProtocolFramer`) splits the stream into records:

```
UInt32 BE  length   (1 ... 300_000; anything else closes the connection)
bytes      record
```

During the handshake a record holds one plaintext **message**. After the handshake every record is a ChaCha20-Poly1305 sealed box (`ciphertext || 16-byte tag`). The nonce is not sent: it is `00 00 00 00 || UInt64 BE counter`, with one counter per direction starting at 0. A record that fails to open (wrong key, replayed, reordered, truncated) closes the connection. Associated data is the ASCII string `flickit/v1`.

### Messages

```
UInt8      type
UInt32 BE  headerLength   (<= 16_384)
bytes      header         UTF-8 JSON object
bytes      payload        rest of the record (only `chunk` carries one, <= 262_144 bytes)
```

| Type | Code | Direction | Header |
|---|---|---|---|
| hello | 1 | both | `v`, `mode` (`pair`/`session`), `name`, `s` (static pub, b64), `e` (ephemeral pub, b64), `commit` (responder, pair mode only) |
| pairRequest | 2 | both | `n` (32-byte nonce, b64) |
| pairConfirm | 3 | both | `ok` (bool) |
| offer | 4 | I to R | see Transfer |
| accept | 5 | R to I | `id`, `resumeOffset` |
| chunk | 6 | I to R | `id`, `offset`; payload = bytes |
| complete | 7 | I to R | `id` |
| ack | 8 | R to I | `id`, `offset`, `complete` (bool) |
| cancel | 9 | both | `id` |
| error | 10 | both | `code`, `message` |

Unknown types, oversized headers, non-object JSON, missing or wrongly typed fields all close the connection with an `error` message where possible.

## Handshake

Roles: the **initiator (I)** is always the sender (phone, extension, CLI); the **responder (R)** is always the Mac. Each device has a long-term static `Curve25519.KeyAgreement` key `s`, kept in the Keychain. Each connection makes a fresh ephemeral key `e`.

### Pairing (first contact; Mac must have "Pair New Device" armed)

1. I → R `hello{mode: pair, s: sI, e: eI}`
2. R picks a 32-byte nonce `nR` and sends `hello{mode: pair, s: sR, e: eR, commit: C}` where
   `C = SHA256("flickit/v1/commit" || lp(sR) || lp(eR) || lp(sI) || lp(eI) || lp(nR))` over the raw 32-byte keys
3. I → R `pairRequest{n: nI}` (I picks `nI` only after receiving `C`)
4. R → I `pairRequest{n: nR}`
5. I checks `C`. A mismatch aborts.
6. Both compute `TH = SHA256("flickit/v1/pair" || lp(m1) || lp(m2) || lp(m3) || lp(m4))` over the exact encoded message bytes as sent and received (not the frames), then
   - `code = UInt32BE(HKDF-SHA256(ikm: TH, no salt, info: "flickit/v1 sas", 4 bytes)) mod 1_000_000`, shown as 6 digits
   - session keys (below)
7. Both switch to encrypted records. Each user compares codes and taps Match or Cancel; each side sends `pairConfirm{ok}`. A side pins the peer (name, static key, date) only after both its own and the peer's `ok: true`. Then the connection closes.

**Why the commitment:** without step 2's commitment, an attacker in the middle sees both sides' keys before choosing its own and can grind ephemeral keys offline until both legs show the same 6 digits (about a million tries, which is seconds). With it, whichever leg the attacker completes last contains a random nonce it could not see when it committed, so its chance is 1 in 1,000,000 per attempt, and each failure shows mismatched codes. This is the Bluetooth numeric comparison construction.

### Session (every transfer)

1. I → R `hello{mode: session, s: sI, e: eI}`
2. R closes with `error{code: notPaired}` unless `sI` is pinned. Otherwise R → I `hello{mode: session, s: sR, e: eR}`.
3. I closes unless `sR` is the pinned key of the Mac it meant to reach.
4. `TH = SHA256("flickit/v1/session" || lp(m1) || lp(m2))`

### Session keys (both modes)

```
ikm  = DH(eI, eR) || DH(sI, eR) || DH(eI, sR)
okm  = HKDF-SHA256(ikm, salt: TH, info: "flickit/v1 keys", 64 bytes)
kI2R = okm[0..<32]   kR2I = okm[32..<64]
```

Only a party holding `sI` can compute `DH(sI, eR)`, and only one holding `sR` can compute `DH(eI, sR)`, so the first frame that opens correctly authenticates its sender. Fresh ephemerals give forward secrecy and make replayed handshakes useless.

## Transfer

`offer` header:

```json
{ "id": "UUID", "kind": "photo|video|document|link",
  "name": "IMG_0001.HEIC", "uti": "public.heic", "size": 1234, "sha256": "64 lowercase hex",
  "landing": {"x": 0.42, "y": 0.31}, "velocity": {"dx": 0.1, "dy": -2.3},
  "url": "https://example.com (link only)" }
```

The receiver validates everything before acting: known kind, `0 <= size <= cap`, hex digest, finite landing and velocity (clamped), sanitized name, and for links `size == 0` plus `LinkPolicy` (http/https only, has a host, at most 2,048 characters).

Flow: `offer` → `accept{resumeOffset}` (or `error{tooLarge|declined|badOffer}`) → `chunk`s in order → `complete` → `ack{complete: true}` (or `error{hashMismatch}`).

- Chunks are at most 256 KiB, read from a `FileHandle`. Nothing reads a whole file into memory.
- A chunk's `offset` must equal the bytes received so far; gaps, overlaps or overflow past `size` are errors.
- The receiver acks every 4 MiB; the sender keeps at most 16 MiB unacknowledged.
- Partials live in the receiver's caches folder, named by digest and size. A new offer with the same digest and size resumes from the partial's length; the receiver re-hashes the partial to restore its SHA-256 state.
- On `complete` the receiver checks length and digest, then moves the file into `~/Downloads/Flick-it/` under a sanitized, collision-free name, with quarantine set.
- Links: `offer` → `accept` → `complete` → `ack`. The Mac opens the URL with `NSWorkspace`.

## Discovery

The Mac advertises `_flickit._tcp` with its computer name and the TXT record `v=1`, `fp=<first 8 bytes of SHA256(sR), hex>`. The phone uses `fp` to show which discovered Macs are already paired.

## Aiming

`AimSolver` (pure, in FlickCore) returns a normalized point, origin top-left, x and y in 0 to 1.

- **Tilt:** `x = 0.5 - gainX * wrap(yaw - yaw0)`, `y = 0.5 - gainY * (pitch - pitch0)`, using the attitude captured at calibration ("point at the screen centre and tap").
- **Swipe:** the release angle from vertical moves x; release speed moves y (faster lands higher).
- **Blend:** `tiltWeight * tilt + (1 - tiltWeight) * swipe` when motion data exists, swipe only otherwise. Clamped to 0 to 1.

The Mac maps the point onto the main screen's `visibleFrame` (flipping y for AppKit).

## FlickCore public API (contract for the apps)

```swift
// Identity and trust
public protocol IdentityStore: Sendable { func loadOrCreate() throws -> Curve25519.KeyAgreement.PrivateKey }
public struct KeychainIdentityStore: IdentityStore { public init(service: String, accessGroup: String? = nil) }
public struct TrustedPeer: Codable, Sendable, Hashable, Identifiable { id, name, publicKey: Data, pairedAt: Date; fingerprint: String }
public protocol TrustStore: Sendable { peers() / isTrusted(publicKey:) / add(_:) / remove(id:) }
public final class KeychainTrustStore: TrustStore

// Mac
public struct ReceiverSettings: Sendable { autoAccept: Bool; maxItemBytes: Int64; deviceName: String }
public enum ReceiverEvent: Sendable {
  case listening(port: UInt16)
  case pairingRequested(PairingRequest)          // id, peerName, code
  case pairingFinished(PairingRequest.ID, Result<TrustedPeer, FlickError>)
  case offerReceived(IncomingOffer)              // id, peer name, kind, name, size, landing, velocity
  case progress(UUID, received: Int64, total: Int64)
  case itemReceived(ReceivedItem)                // id, kind, fileURL?, link?, name, landing, velocity, peerName
  case transferFailed(UUID, FlickError)
}
public actor FlickReceiver {
  public init(identity: any IdentityStore, trust: any TrustStore, settings: ReceiverSettings, storage: ReceivedStorage)
  public nonisolated var events: AsyncStream<ReceiverEvent>
  public func start() throws; public func stop()
  public func armPairing(for: Duration); public func disarmPairing()
  public func confirmPairing(_ id: PairingRequest.ID, matches: Bool)
  public func decide(offer id: UUID, accept: Bool)  // only used when autoAccept is false
  public func update(settings: ReceiverSettings)
}

// iPhone, extension, CLI
public struct DiscoveredMac: Sendable, Hashable, Identifiable { id, name, fingerprint: String?; endpoint: NWEndpoint }
public final class FlickBrowser: Sendable { public init(); public var macs: AsyncStream<[DiscoveredMac]>; start(); stop() }
public enum OutgoingItem: Sendable { case file(URL, kind: ItemKind, uti: String, name: String); case link(URL) }
public actor FlickSender {
  public init(identity: any IdentityStore, trust: any TrustStore, deviceName: String)
  public func beginPairing(with: DiscoveredMac) async throws -> PairingSession  // .code, confirm(matches:) async throws -> TrustedPeer
  public func send(_ item: OutgoingItem, to: DiscoveredMac, landing: NormalizedPoint, velocity: Vector2,
                   progress: @Sendable (TransferProgress) -> Void) async throws
}

// Pure helpers
public enum AimSolver { public static func solve(_ input: AimInput) -> NormalizedPoint }
public enum FilenameSanitizer { public static func sanitize(_ raw: String, fallbackExtension: String?) -> String }
public enum LinkPolicy { public static func validate(_ raw: String) -> URL? }
```

The exact signatures live in the code; this block is the agreed shape.
