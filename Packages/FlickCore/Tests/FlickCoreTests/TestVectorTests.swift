import CryptoKit
import Foundation
import Testing
@testable import FlickCore

/// Cross-language test vectors for protocol v1, kept in `Docs/test-vectors/protocol-v1.json` so a
/// port (the Windows receiver, Docs/WINDOWS.md W0) can prove it matches byte for byte.
///
/// Every value is rebuilt here from fixed inputs with the production code (`HandshakeCrypto`,
/// `Message`, `RecordCipher`, `Fingerprint`) and checked against the formula the file states, so
/// the descriptions can't drift from the bytes. The file must equal the rebuilt text exactly.
/// After an intended protocol change, regenerate it from the repository root:
///
///     FLICKIT_WRITE_VECTORS=1 swift test --package-path Packages/FlickCore --filter TestVectorTests
@Suite("Protocol v1 test vectors")
struct TestVectorTests {
    static let fileURL = URL(filePath: #filePath)
        .deletingLastPathComponent() // Tests/FlickCoreTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // Packages/FlickCore
        .deletingLastPathComponent() // Packages
        .deletingLastPathComponent() // repository root
        .appending(path: "Docs/test-vectors/protocol-v1.json")

    @Test func vectorFileMatchesTheImplementation() throws {
        let rebuilt = try ProtocolVectors.build().rendered() + "\n"
        #expect(try JSONSerialization.jsonObject(with: Data(rebuilt.utf8)) is [String: Any])

        if ProcessInfo.processInfo.environment["FLICKIT_WRITE_VECTORS"] == "1" {
            try FileManager.default.createDirectory(
                at: Self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try Data(rebuilt.utf8).write(to: Self.fileURL, options: .atomic)
            return
        }

        let onDisk = try String(contentsOf: Self.fileURL, encoding: .utf8)
        guard onDisk != rebuilt else { return }
        let file = onDisk.components(separatedBy: "\n")
        let built = rebuilt.components(separatedBy: "\n")
        let common = min(file.count, built.count)
        let line = (0..<common).first { file[$0] != built[$0] } ?? common
        Issue.record("""
            \(Self.fileURL.lastPathComponent) no longer matches the implementation, from line \(line + 1):
              file:    \(line < file.count ? file[line] : "(end of file)")
              rebuilt: \(line < built.count ? built[line] : "(end of file)")
            If the protocol change is intended, regenerate the file (see TestVectorTests.swift).
            """)
    }

    /// The vectors' pairing transcript rule (label, message order, length prefixes) is the one the
    /// real handshake uses: a live pairing's code equals the code computed from its wire bytes.
    @Test func livePairingFollowsTheVectorTranscriptRule() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        let link = rig.connect(host: TestHost())
        let phoneSent = RecordLog(), macSent = RecordLog()
        link.raw.outgoingFilter = { record, _ in phoneSent.add(record); return record }
        link.macRaw.outgoingFilter = { record, _ in macSent.add(record); return record }

        let session = try await rig.initiator(link.phone).beginPairing(trust: rig.phoneTrust)
        let phone = phoneSent.all, mac = macSent.all
        try #require(phone.count >= 2 && mac.count >= 2)
        let transcript = HandshakeCrypto.transcriptHash(
            label: ProtocolVectors.pairLabel, messages: [phone[0], mac[0], phone[1], mac[1]]
        )
        #expect(transcript == ProtocolVectors.sha256(
            Data(ProtocolVectors.pairLabel.utf8),
            ProtocolVectors.lp(phone[0]), ProtocolVectors.lp(mac[0]), ProtocolVectors.lp(phone[1]), ProtocolVectors.lp(mac[1])
        ))
        #expect(try ProtocolVectors.verificationCode(transcript).code == session.code)

        _ = try await session.confirm(matches: true)
        await link.responder.value
    }
}

/// Collects the records one end of an in-memory link sends.
final class RecordLog: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [Data] = []

    func add(_ record: Data) { lock.withLock { records.append(record) } }
    var all: [Data] { lock.withLock { records } }
}

// MARK: - Builder

/// Builds the vector file from fixed inputs. Every value comes from the production code and is
/// checked against the formula the file states; any disagreement throws.
enum ProtocolVectors {
    static let commitLabel = "flickit/v1/commit"
    static let pairLabel = "flickit/v1/pair"
    static let sessionLabel = "flickit/v1/session"
    static let keysInfo = "flickit/v1 keys"
    static let sasInfo = "flickit/v1 sas"
    static let associatedData = "flickit/v1"

    /// The curly apostrophe makes the header carry non-ASCII UTF-8.
    static let initiatorName = "Tester’s iPhone"
    static let responderName = "Test PC"

    enum Direction: String {
        case initiatorToResponder
        case responderToInitiator
    }

    struct Mismatch: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func build() throws -> OrderedJSON {
        let sI = try fixedKey("initiator static")
        let sR = try fixedKey("responder static")
        let pairing = try pairing(sI: sI, sR: sR)
        let session = try session(sI: sI, sR: sR)
        let refusals = try refusals()
        let codes = try extraCodes()
        let rejections = try rejections(sI: sI, sR: sR, session: session)

        let fingerprint = Fingerprint.of(sR.publicKey.rawRepresentation)
        try check(fingerprint == Hex.encode(sha256(sR.publicKey.rawRepresentation).prefix(8)), "fingerprint formula")

        return [
            "about": """
                Test vectors for Flick-it protocol v1 (Docs/ARCHITECTURE.md). Every output is computed from the fixed \
                inputs in this file by the Swift reference implementation, Packages/FlickCore, and \
                Packages/FlickCore/Tests/FlickCoreTests/TestVectorTests.swift rebuilds the file and fails if a byte \
                differs. A port must reproduce every output from its inputs, byte for byte, and refuse every mustReject case.
                """,
            "regenerate": "FLICKIT_WRITE_VECTORS=1 swift test --package-path Packages/FlickCore --filter TestVectorTests",
            "conventions": [
                "Byte strings are lowercase hex. Text is UTF-8.",
                "I is the initiator (the phone, which sends); R is the responder (the computer, which receives).",
                "|| is concatenation. lp(x) is x prefixed with its length as a big-endian UInt32.",
                """
                Private keys are SHA-256 of a label, clamped as RFC 7748 describes so every library uses them \
                unchanged; nonces are SHA-256 of a label. Both are arbitrary: only the bytes matter.
                """,
                """
                Transcript hashes cover the encoded messages exactly as sent and received, so every side hashes the \
                bytes it really sent and received. A port's JSON encoder need not match Swift's (sorted keys, no \
                spaces, padded base64 with '/' unescaped, non-ASCII as raw UTF-8, UUIDs in upper case); compare parsed \
                headers, use the message bytes given here for the hashes, and parse UUIDs in either case.
                """,
            ],
            "fields": [
                "step": "Where the message sits in the flow.",
                "direction": "initiatorToResponder or responderToInitiator.",
                "type": "Message type code (constants.messageTypes).",
                "header": "The JSON header as text, for reading. The hex fields are authoritative.",
                "message": "A plaintext handshake message: UInt8 type || UInt32 BE header length || header || payload.",
                "payload": "The bytes after the header. Only chunk carries any.",
                "plaintext": "The encoded message inside an encrypted record, laid out like message.",
                "counter": "Record number in this direction. Each direction counts from 0 once encryption starts.",
                "nonce": "ChaCha20-Poly1305 nonce: 00000000 || UInt64 BE counter. It is never sent.",
                "record": """
                    ChaCha20-Poly1305 seal of plaintext with this direction's key, the nonce and associated data \
                    'flickit/v1' (constants.associatedData): ciphertext || 16-byte tag.
                    """,
                "frame": """
                    The bytes on the TCP stream: UInt32 BE record length || record. During the handshake the record is \
                    the plaintext message itself.
                    """,
            ],
            "constants": constants(),
            "identities": [
                "about": "Long-term static X25519 keys, one per device, used by both handshakes: sI and sR.",
                "initiatorStatic": keyPair(sI),
                "responderStatic": keyPair(sR),
            ],
            "discovery": [
                "about": """
                    R advertises serviceType over DNS-SD with this TXT record. fp is the first 8 bytes of SHA-256 over \
                    R's static public key, as lowercase hex.
                    """,
                "serviceType": .string(FlickService.type),
                "preferredPort": .int(Int(FlickService.preferredPort)),
                "txt": ["v": .string(String(FlickService.protocolVersion)), "fp": .string(fingerprint)],
            ],
            "pairing": pairing,
            "session": session.json,
            "refusals": refusals,
            "verificationCodes": codes,
            "mustReject": rejections,
        ]
    }

    // MARK: Sections

    static func constants() -> OrderedJSON {
        let types = (UInt8(1)...UInt8(10)).compactMap(MessageType.init(rawValue:))
        return [
            "about": """
                maxRecordLength: a frame's length must be 1 to this; any other length closes the connection. \
                maxHeaderLength and maxPayloadLength bound a message's header and its payload (chunk data). \
                ackInterval and sendWindow are flow control in bytes: R acks at least every ackInterval, I keeps at \
                most sendWindow unacknowledged.
                """,
            "protocolVersion": .int(FlickService.protocolVersion),
            "maxRecordLength": .int(ProtocolLimits.maxRecordLength),
            "maxHeaderLength": .int(ProtocolLimits.maxHeaderLength),
            "maxPayloadLength": .int(ProtocolLimits.maxPayloadLength),
            "ackInterval": .int(Int(ProtocolLimits.ackInterval)),
            "sendWindow": .int(Int(ProtocolLimits.sendWindow)),
            "handshakeNonceLength": .int(HandshakeCrypto.nonceLength),
            "recordTagLength": .int(RecordCipher.tagLength),
            "associatedData": .string(associatedData),
            "labels": [
                "commitment": .string(commitLabel),
                "pairTranscript": .string(pairLabel),
                "sessionTranscript": .string(sessionLabel),
                "sessionKeysInfo": .string(keysInfo),
                "verificationCodeInfo": .string(sasInfo),
            ],
            "messageTypes": .object(types.map { ("\($0)", .int(Int($0.rawValue))) }),
        ]
    }

    static func pairing(sI: PrivateKey, sR: PrivateKey) throws -> OrderedJSON {
        let eI = try fixedKey("pairing initiator ephemeral")
        let eR = try fixedKey("pairing responder ephemeral")
        let nI = fixedBytes("pairing initiator nonce")
        let nR = fixedBytes("pairing responder nonce")
        let sIpub = sI.publicKey.rawRepresentation, sRpub = sR.publicKey.rawRepresentation
        let eIpub = eI.publicKey.rawRepresentation, eRpub = eR.publicKey.rawRepresentation

        let commit = HandshakeCrypto.commitment(
            responderStatic: sRpub, responderEphemeral: eRpub,
            initiatorStatic: sIpub, initiatorEphemeral: eIpub, responderNonce: nR
        )
        try check(
            commit == sha256(Data(commitLabel.utf8), lp(sRpub), lp(eRpub), lp(sIpub), lp(eIpub), lp(nR)),
            "commitment formula"
        )

        let v = FlickService.protocolVersion
        let messages = [
            try handshake("m1 hello", .initiatorToResponder, Message(.hello, HelloHeader(
                v: v, mode: .pair, name: initiatorName, s: sIpub, e: eIpub, commit: nil
            ))),
            try handshake("m2 hello", .responderToInitiator, Message(.hello, HelloHeader(
                v: v, mode: .pair, name: responderName, s: sRpub, e: eRpub, commit: commit
            ))),
            try handshake("m3 pairRequest", .initiatorToResponder, Message(.pairRequest, NonceHeader(n: nI))),
            try handshake("m4 pairRequest", .responderToInitiator, Message(.pairRequest, NonceHeader(n: nR))),
        ]
        let encoded = messages.map(\.bytes)
        let transcript = HandshakeCrypto.transcriptHash(label: pairLabel, messages: encoded)
        try check(
            transcript == sha256(Data(pairLabel.utf8), lp(encoded[0]), lp(encoded[1]), lp(encoded[2]), lp(encoded[3])),
            "pairing transcript formula"
        )
        let keys = try agree(sI: sI, eI: eI, sR: sR, eR: eR, transcript: transcript)
        let code = try verificationCode(transcript)

        var toResponder = RecordStream(.initiatorToResponder, key: keys.initiatorToResponder)
        var toInitiator = RecordStream(.responderToInitiator, key: keys.responderToInitiator)
        let records = [
            try toResponder.seal("pairConfirm", Message(.pairConfirm, ConfirmHeader(ok: true))),
            try toInitiator.seal("pairConfirm", Message(.pairConfirm, ConfirmHeader(ok: true))),
        ]

        return [
            "about": """
                First contact. m1 to m4 travel as plaintext frames. I picks nI only after it holds the commitment \
                from m2, and checks the commitment once m4 brings nR. Both then switch to encrypted records under \
                sessionKeys and show verificationCode; each side sends pairConfirm{ok:true} once its user confirms.
                """,
            "inputs": [
                "initiatorName": .string(initiatorName),
                "responderName": .string(responderName),
                "initiatorEphemeral": keyPair(eI),
                "responderEphemeral": keyPair(eR),
                "initiatorNonce": .hex(nI),
                "responderNonce": .hex(nR),
            ],
            "commitment": [
                "about": """
                    SHA-256('flickit/v1/commit' || lp(sR) || lp(eR) || lp(sI) || lp(eI) || lp(nR)) over the raw \
                    32-byte public keys and R's nonce. R sends it in m2 (base64) before it learns nI.
                    """,
                "value": .hex(commit),
            ],
            "messages": .array(messages.map(\.json)),
            "transcriptHash": [
                "about": "SHA-256('flickit/v1/pair' || lp(m1) || lp(m2) || lp(m3) || lp(m4)) over the messages, not the frames.",
                "value": .hex(transcript),
            ],
            "sessionKeys": keys.json,
            "verificationCode": code.json,
            "records": .array(records),
        ]
    }

    struct Session {
        let json: OrderedJSON
        let initiatorToResponder: SymmetricKey
        let responderToInitiator: SymmetricKey
        /// The initiator-to-responder records in counter order.
        let toResponder: [Data]
        let initiatorEphemeral: PrivateKey
        let responderEphemeral: PrivateKey
    }

    static func session(sI: PrivateKey, sR: PrivateKey) throws -> Session {
        let eI = try fixedKey("session initiator ephemeral")
        let eR = try fixedKey("session responder ephemeral")
        let v = FlickService.protocolVersion
        let messages = [
            try handshake("m1 hello", .initiatorToResponder, Message(.hello, HelloHeader(
                v: v, mode: .session, name: initiatorName,
                s: sI.publicKey.rawRepresentation, e: eI.publicKey.rawRepresentation, commit: nil
            ))),
            try handshake("m2 hello", .responderToInitiator, Message(.hello, HelloHeader(
                v: v, mode: .session, name: responderName,
                s: sR.publicKey.rawRepresentation, e: eR.publicKey.rawRepresentation, commit: nil
            ))),
        ]
        let encoded = messages.map(\.bytes)
        let transcript = HandshakeCrypto.transcriptHash(label: sessionLabel, messages: encoded)
        try check(transcript == sha256(Data(sessionLabel.utf8), lp(encoded[0]), lp(encoded[1])), "session transcript formula")
        let keys = try agree(sI: sI, eI: eI, sR: sR, eR: eR, transcript: transcript)

        let content = Data("Flick-it protocol v1 test vector file.\n".utf8)
        guard let id = UUID(uuidString: "F11C1700-7E57-4000-8000-0000000000A1") else { throw Mismatch("item id") }
        let offer = OfferHeader(
            id: id, kind: .document, name: "vector.txt", uti: "public.plain-text", size: Int64(content.count),
            sha256: Hex.encode(SHA256.hash(data: content)),
            landing: NormalizedPoint(x: 0.25, y: 0.75), velocity: Vector2(dx: 0.5, dy: -1.5), url: nil
        )
        // A receiver must accept this offer as it stands.
        _ = try ValidatedOffer.validate(offer, maxBytes: 1 << 30)

        var toResponder = RecordStream(.initiatorToResponder, key: keys.initiatorToResponder)
        var toInitiator = RecordStream(.responderToInitiator, key: keys.responderToInitiator)
        let records = [
            try toResponder.seal("offer", Message(.offer, offer)),
            try toInitiator.seal("accept", Message(.accept, AcceptHeader(id: id, resumeOffset: 0))),
            try toResponder.seal("chunk", Message(.chunk, ChunkHeader(id: id, offset: 0), payload: content)),
            try toResponder.seal("complete", Message(.complete, IDHeader(id: id))),
            try toInitiator.seal("ack", Message(.ack, AckHeader(id: id, offset: Int64(content.count), complete: true))),
        ]

        let json: OrderedJSON = [
            "about": """
                Every transfer after pairing. m1 and m2 travel as plaintext frames; R answers only if sI is pinned, \
                and I goes on only if sR is the key it pinned. Then encrypted records carry one small file in a single \
                chunk: offer, accept, chunk, complete, ack. Counters run per direction, so the ack is \
                responderToInitiator counter 1.
                """,
            "inputs": [
                "initiatorName": .string(initiatorName),
                "responderName": .string(responderName),
                "initiatorEphemeral": keyPair(eI),
                "responderEphemeral": keyPair(eR),
                "itemID": .string(id.uuidString),
                "fileContent": .hex(content),
                "offer": [
                    "about": "The offer's other fields; size is fileContent's length and sha256 its lowercase hex digest.",
                    "kind": .string(offer.kind.rawValue),
                    "name": .string(offer.name),
                    "uti": .string(offer.uti),
                    "landing": ["x": .number(offer.landing.x), "y": .number(offer.landing.y)],
                    "velocity": ["dx": .number(offer.velocity.dx), "dy": .number(offer.velocity.dy)],
                ],
            ],
            "messages": .array(messages.map(\.json)),
            "transcriptHash": [
                "about": "SHA-256('flickit/v1/session' || lp(m1) || lp(m2)) over the messages, not the frames.",
                "value": .hex(transcript),
            ],
            "sessionKeys": keys.json,
            "records": .array(records),
        ]
        return Session(
            json: json, initiatorToResponder: keys.initiatorToResponder, responderToInitiator: keys.responderToInitiator,
            toResponder: toResponder.records, initiatorEphemeral: eI, responderEphemeral: eR
        )
    }

    static func refusals() throws -> OrderedJSON {
        [
            "about": """
                Plaintext error messages R sends in place of its hello before closing: notPaired when a session's sI \
                isn't pinned, pairingClosed when pairing isn't open. The receiving side maps code to its own text and \
                never shows message.
                """,
            "messages": [
                try handshake("notPaired", .responderToInitiator, .error(.notPaired)).json,
                try handshake("pairingClosed", .responderToInitiator, .error(.pairingClosed)).json,
            ],
        ]
    }

    /// A few more codes, including one with a leading zero and one whose UInt32 has its top bit set.
    static func extraCodes() throws -> OrderedJSON {
        var cases: [OrderedJSON] = []
        var sawLeadingZero = false, sawTopBit = false
        for i in 0..<1_000 {
            let transcript = fixedBytes("transcript \(i)")
            let code = try verificationCode(transcript)
            let leadingZero = code.code.hasPrefix("0"), topBit = code.value >= 1 << 31
            guard i < 3 || (leadingZero && !sawLeadingZero) || (topBit && !sawTopBit) else { continue }
            sawLeadingZero = sawLeadingZero || leadingZero
            sawTopBit = sawTopBit || topBit
            cases.append([
                "transcriptHash": .hex(transcript),
                "hkdfOutput": .hex(code.output),
                "uint32": .int(Int(code.value)),
                "code": .string(code.code),
            ])
            if i >= 2, sawLeadingZero, sawTopBit { break }
        }
        try check(sawLeadingZero && sawTopBit, "no leading-zero or top-bit code found")
        return [
            "about": """
                More transcript hashes and their codes (same rule as pairing.verificationCode), including a code with a \
                leading zero and an hkdfOutput with its top bit set, which must be read as unsigned.
                """,
            "cases": .array(cases),
        ]
    }

    static func rejections(sI: PrivateKey, sR: PrivateKey, session: Session) throws -> OrderedJSON {
        [
            "about": "Inputs a receiver must refuse. Each one ends the connection.",
            "messages": try rejectedMessages(),
            "records": try rejectedRecords(session),
            "publicKeys": try rejectedKeys(sI: sI, sR: sR, eI: session.initiatorEphemeral, eR: session.responderEphemeral),
        ]
    }

    static func rejectedMessages() throws -> OrderedJSON {
        func message(_ type: UInt8, length: Int? = nil, _ header: String, payload: [UInt8] = []) -> Data {
            var out = Data([type])
            out.appendUInt32BE(UInt32(length ?? header.utf8.count))
            return out + Data(header.utf8) + Data(payload)
        }
        let oversized = #"{"x":""# + String(repeating: "a", count: ProtocolLimits.maxHeaderLength - 7) + #""}"#
        try check(oversized.utf8.count == ProtocolLimits.maxHeaderLength + 1, "oversized header length")

        let cases: [(name: String, about: String, bytes: Data)] = [
            ("empty", "No bytes.", Data()),
            ("truncated", "4 bytes: shorter than the type and header length.", Data([1, 0, 0, 0])),
            ("typeZero", "Type 0 is not defined.", message(0, "{}")),
            ("typeEleven", "Type 11 is not defined.", message(11, "{}")),
            ("headerLengthOne", "Header length 1, too short for a JSON object.", message(1, length: 1, "{")),
            ("headerPastEnd", "Header length 16, but only 2 header bytes follow.", message(1, length: 16, "{}")),
            ("headerOverLimit", "A well-formed JSON object header one byte over maxHeaderLength.", message(1, oversized)),
            ("headerArray", "The header is JSON but an array, not an object.", message(1, "[]")),
            ("headerNotJSON", "The header starts with '{' but is not JSON.", message(1, "{x}")),
            ("payloadOnOffer", "An offer carrying a payload byte: only chunk may carry a payload.", message(4, "{}", payload: [0xFF])),
        ]
        for item in cases {
            try check((try? Message.decode(item.bytes)) == nil, "message case \(item.name) decodes")
        }
        return [
            "about": "Each must fail to decode as a message, in plaintext or inside a record.",
            "cases": .array(cases.map { ["case": .string($0.name), "about": .string($0.about), "message": .hex($0.bytes)] }),
        ]
    }

    static func rejectedRecords(_ session: Session) throws -> OrderedJSON {
        let valid = session.toResponder // offer (0), chunk (1), complete (2)
        let offer = valid[0]
        var tagFlipped = offer
        tagFlipped[tagFlipped.endIndex - 1] ^= 0x01
        var cipherFlipped = offer
        cipherFlipped[cipherFlipped.startIndex] ^= 0x80

        let cases: [(name: String, about: String, direction: Direction, counter: Int, record: Data)] = [
            ("replayed", "The offer record again after it opened; the receiver now expects counter 1.",
             .initiatorToResponder, 1, offer),
            ("reordered", "The chunk record (sealed at counter 1) arriving first, at counter 0.",
             .initiatorToResponder, 0, valid[1]),
            ("tagBitFlipped", "The offer record with the lowest bit of its last tag byte flipped.",
             .initiatorToResponder, 0, tagFlipped),
            ("ciphertextBitFlipped", "The offer record with the top bit of its first byte flipped.",
             .initiatorToResponder, 0, cipherFlipped),
            ("truncated", "The offer record without its last byte.",
             .initiatorToResponder, 0, offer.dropLast()),
            ("reflected", "The offer record sent back to I, which opens it with the responderToInitiator key.",
             .responderToInitiator, 0, offer),
            ("tooShort", "15 bytes, shorter than a tag.",
             .initiatorToResponder, 0, Data(repeating: 0, count: RecordCipher.tagLength - 1)),
        ]
        for item in cases {
            let key = item.direction == .initiatorToResponder ? session.initiatorToResponder : session.responderToInitiator
            var cipher = RecordCipher(key: key)
            // Bring the cipher to the case's counter by opening the genuine records before it.
            for earlier in valid.prefix(item.counter) { _ = try cipher.open(earlier) }
            try check((try? cipher.open(item.record)) == nil, "record case \(item.name) opens")
        }
        return [
            "about": """
                Each must fail to open with the session section's key for the given direction at the given counter, \
                after the genuine session records before that counter in that direction have opened.
                """,
            "cases": .array(cases.map {
                [
                    "case": .string($0.name), "about": .string($0.about), "direction": .string($0.direction.rawValue),
                    "counter": .int($0.counter), "record": .hex($0.record),
                ]
            }),
        ]
    }

    static func rejectedKeys(sI: PrivateKey, sR: PrivateKey, eI: PrivateKey, eR: PrivateKey) throws -> OrderedJSON {
        func nearP(_ low: UInt8) -> Data {
            var bytes = Data(repeating: 0xFF, count: 32)
            bytes[0] = low
            bytes[31] = 0x7F
            return bytes
        }
        var one = Data(count: 32)
        one[0] = 1
        let order8a = Data([
            0xE0, 0xEB, 0x7A, 0x7C, 0x3B, 0x41, 0xB8, 0xAE, 0x16, 0x56, 0xE3, 0xFA, 0xF1, 0x9F, 0xC4, 0x6A,
            0xDA, 0x09, 0x8D, 0xEB, 0x9C, 0x32, 0xB1, 0xFD, 0x86, 0x62, 0x05, 0x16, 0x5F, 0x49, 0xB8, 0x00,
        ])
        let order8b = Data([
            0x5F, 0x9C, 0x95, 0xBC, 0xA3, 0x50, 0x8C, 0x24, 0xB1, 0xD0, 0xB1, 0x55, 0x9C, 0x83, 0xEF, 0x5B,
            0x04, 0x44, 0x5C, 0xC4, 0x58, 0x1C, 0x8E, 0x86, 0xD8, 0x22, 0x4E, 0xDD, 0xD0, 0x9F, 0x11, 0x57,
        ])
        let lowOrder: [(name: String, about: String, key: Data)] = [
            ("zero", "u = 0, the all-zero key.", Data(count: 32)),
            ("one", "u = 1, a point of order 4.", one),
            ("order8a", "A point of order 8.", order8a),
            ("order8b", "The other point of order 8.", order8b),
            ("pMinus1", "u = p - 1 (p = 2^255 - 19).", nearP(0xEC)),
            ("p", "u = p, a non-canonical encoding of 0.", nearP(0xED)),
            ("pPlus1", "u = p + 1, a non-canonical encoding of 1.", nearP(0xEE)),
        ]
        // The same seven points the security suite attacks the live handshake with.
        try check(Set(lowOrder.map { [UInt8]($0.key) }) == Set(SecurityTests.lowOrderPoints), "low-order point list")
        let cases = lowOrder + [("wrongLength", "31 bytes.", Data(sR.publicKey.rawRepresentation.prefix(31)))]

        let transcript = Data(count: 32)
        for item in cases {
            // As either key, from either side: no session keys may come out.
            let attempts: [() throws -> SessionKeys] = [
                { try HandshakeCrypto.responderKeys(
                    staticKey: sR, ephemeralKey: eR, initiatorStatic: HandshakeCrypto.publicKey(item.key),
                    initiatorEphemeral: eI.publicKey, transcript: transcript
                ) },
                { try HandshakeCrypto.responderKeys(
                    staticKey: sR, ephemeralKey: eR, initiatorStatic: sI.publicKey,
                    initiatorEphemeral: HandshakeCrypto.publicKey(item.key), transcript: transcript
                ) },
                { try HandshakeCrypto.initiatorKeys(
                    staticKey: sI, ephemeralKey: eI, responderStatic: HandshakeCrypto.publicKey(item.key),
                    responderEphemeral: eR.publicKey, transcript: transcript
                ) },
                { try HandshakeCrypto.initiatorKeys(
                    staticKey: sI, ephemeralKey: eI, responderStatic: sR.publicKey,
                    responderEphemeral: HandshakeCrypto.publicKey(item.key), transcript: transcript
                ) },
            ]
            for attempt in attempts {
                try check((try? attempt()) == nil, "public key case \(item.name) yields keys")
            }
        }
        return [
            "about": """
                Peer public keys that must abort the handshake, whether they arrive as the static or the ephemeral key \
                and on either side. A wrong length or the all-zero key fails parsing; every other low-order point gives \
                an all-zero X25519 result (unless the library refuses it first), which must be rejected before any key \
                or code is derived.
                """,
            "cases": .array(cases.map { ["case": .string($0.name), "about": .string($0.about), "publicKey": .hex($0.key)] }),
        ]
    }

    // MARK: Pieces

    struct Handshake {
        let json: OrderedJSON
        let bytes: Data
    }

    /// A plaintext handshake message and its frame.
    static func handshake(_ step: String, _ direction: Direction, _ message: Message) throws -> Handshake {
        let encoded = try message.encoded()
        try check(try Message.decode(encoded) == message, "\(step) does not decode back")
        return Handshake(
            json: [
                "step": .string(step),
                "direction": .string(direction.rawValue),
                "type": .int(Int(message.type.rawValue)),
                "header": .string(String(decoding: message.header, as: UTF8.self)),
                "message": .hex(encoded),
                "frame": .hex(lp(encoded)),
            ],
            bytes: encoded
        )
    }

    /// One direction of an encrypted connection. Seals in order, checks each record against a direct
    /// ChaCha20-Poly1305 seal with the documented nonce and associated data, and opens it again.
    struct RecordStream {
        let direction: Direction
        private let key: SymmetricKey
        private var sender: RecordCipher
        private var receiver: RecordCipher
        private(set) var records: [Data] = []

        init(_ direction: Direction, key: SymmetricKey) {
            self.direction = direction
            self.key = key
            sender = RecordCipher(key: key)
            receiver = RecordCipher(key: key)
        }

        mutating func seal(_ step: String, _ message: Message) throws -> OrderedJSON {
            let counter = sender.counter
            let nonce = ProtocolVectors.nonce(counter)
            let plaintext = try message.encoded()
            let record = try sender.seal(plaintext)

            let direct = try ChaChaPoly.seal(
                plaintext, using: key, nonce: ChaChaPoly.Nonce(data: nonce),
                authenticating: Data(ProtocolVectors.associatedData.utf8)
            )
            try ProtocolVectors.check(record == direct.ciphertext + direct.tag, "\(step) record layout")
            try ProtocolVectors.check(try receiver.open(record) == plaintext, "\(step) does not open")
            try ProtocolVectors.check(try Message.decode(plaintext) == message, "\(step) does not decode back")
            records.append(record)

            return [
                "step": .string(step),
                "direction": .string(direction.rawValue),
                "counter": .int(Int(counter)),
                "nonce": .hex(nonce),
                "type": .int(Int(message.type.rawValue)),
                "header": .string(String(decoding: message.header, as: UTF8.self)),
                "payload": .hex(message.payload),
                "plaintext": .hex(plaintext),
                "record": .hex(record),
                "frame": .hex(ProtocolVectors.lp(record)),
            ]
        }
    }

    struct Agreement {
        let json: OrderedJSON
        let initiatorToResponder: SymmetricKey
        let responderToInitiator: SymmetricKey
    }

    /// Both sides' session keys, checked against the three DH results and HKDF computed directly.
    static func agree(sI: PrivateKey, eI: PrivateKey, sR: PrivateKey, eR: PrivateKey, transcript: Data) throws -> Agreement {
        let eIeR = try dh(eI, eR.publicKey)
        let sIeR = try dh(sI, eR.publicKey)
        let eIsR = try dh(eI, sR.publicKey)
        let responderSide = [try dh(eR, eI.publicKey), try dh(eR, sI.publicKey), try dh(sR, eI.publicKey)]
        try check(responderSide == [eIeR, sIeR, eIsR], "the responder's DH results differ")

        let ikm = eIeR + sIeR + eIsR
        let okm = hkdf(ikm, salt: transcript, info: keysInfo, count: 64)
        let initiator = try HandshakeCrypto.initiatorKeys(
            staticKey: sI, ephemeralKey: eI, responderStatic: sR.publicKey, responderEphemeral: eR.publicKey,
            transcript: transcript
        )
        let responder = try HandshakeCrypto.responderKeys(
            staticKey: sR, ephemeralKey: eR, initiatorStatic: sI.publicKey, initiatorEphemeral: eI.publicKey,
            transcript: transcript
        )
        for keys in [initiator, responder] {
            try check(
                bytes(keys.initiatorToResponder) == okm.prefix(32) && bytes(keys.responderToInitiator) == okm.suffix(32),
                "session keys differ from HKDF over the DH results"
            )
        }
        return Agreement(
            json: [
                "about": """
                    eIeR = X25519(eI, eR), sIeR = X25519(sI, eR), eIsR = X25519(eI, sR); R computes the same three \
                    from its side. ikm = eIeR || sIeR || eIsR, refused if any of the three is all zeros. \
                    okm = HKDF-SHA256(ikm, salt: transcriptHash, info: 'flickit/v1 keys', 64 bytes). \
                    initiatorToResponder = okm[0..<32], responderToInitiator = okm[32..<64].
                    """,
                "eIeR": .hex(eIeR),
                "sIeR": .hex(sIeR),
                "eIsR": .hex(eIsR),
                "ikm": .hex(ikm),
                "okm": .hex(okm),
                "initiatorToResponder": .hex(okm.prefix(32)),
                "responderToInitiator": .hex(okm.suffix(32)),
            ],
            initiatorToResponder: initiator.initiatorToResponder,
            responderToInitiator: initiator.responderToInitiator
        )
    }

    struct Code {
        let output: Data
        let value: UInt32
        let code: String

        var json: OrderedJSON {
            [
                "about": """
                    hkdfOutput = HKDF-SHA256(ikm: transcriptHash, no salt (RFC 5869: 32 zero bytes), \
                    info: 'flickit/v1 sas', 4 bytes). code = UInt32 BE of hkdfOutput mod 1,000,000, as 6 digits with \
                    leading zeros.
                    """,
                "hkdfOutput": .hex(output),
                "uint32": .int(Int(value)),
                "code": .string(code),
            ]
        }
    }

    /// The six-digit code, computed directly and checked against `HandshakeCrypto`.
    static func verificationCode(_ transcript: Data) throws -> Code {
        let output = hkdf(transcript, salt: nil, info: sasInfo, count: 4)
        try check(hkdf(transcript, salt: Data(count: 32), info: sasInfo, count: 4) == output, "unsalted HKDF")
        guard let value = output.readUInt32BE(at: 0) else { throw Mismatch("short HKDF output") }
        let digits = String(value % 1_000_000)
        let code = String(repeating: "0", count: 6 - digits.count) + digits
        try check(code == HandshakeCrypto.verificationCode(transcript: transcript), "verification code")
        return Code(output: output, value: value, code: code)
    }

    // MARK: Primitives (CryptoKit only)

    /// SHA-256 of a label: arbitrary but reproducible bytes.
    static func fixedBytes(_ label: String) -> Data {
        sha256(Data("flickit/v1 test vector: \(label)".utf8))
    }

    /// A fixed X25519 private key, clamped as RFC 7748 does so that every library uses it unchanged.
    static func fixedKey(_ label: String) throws -> PrivateKey {
        var bytes = [UInt8](fixedBytes(label))
        bytes[0] &= 0xF8
        bytes[31] &= 0x7F
        bytes[31] |= 0x40
        return try PrivateKey(rawRepresentation: bytes)
    }

    static func keyPair(_ key: PrivateKey) -> OrderedJSON {
        ["private": .hex(key.rawRepresentation), "public": .hex(key.publicKey.rawRepresentation)]
    }

    static func sha256(_ parts: Data...) -> Data {
        var hasher = SHA256()
        for part in parts { hasher.update(data: part) }
        return Data(hasher.finalize())
    }

    /// `x` prefixed with its length as a big-endian UInt32. Also the frame layout.
    static func lp(_ data: Data) -> Data {
        var out = Data(capacity: data.count + 4)
        out.appendUInt32BE(UInt32(data.count))
        out.append(data)
        return out
    }

    static func nonce(_ counter: UInt64) -> Data {
        var out = Data(count: 4)
        out.appendUInt64BE(counter)
        return out
    }

    static func dh(_ privateKey: PrivateKey, _ publicKey: PublicKey) throws -> Data {
        try privateKey.sharedSecretFromKeyAgreement(with: publicKey).withUnsafeBytes { Data($0) }
    }

    static func hkdf(_ ikm: Data, salt: Data?, info: String, count: Int) -> Data {
        let key = SymmetricKey(data: ikm)
        let derived = if let salt {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: salt, info: Data(info.utf8), outputByteCount: count)
        } else {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: key, info: Data(info.utf8), outputByteCount: count)
        }
        return bytes(derived)
    }

    static func bytes(_ key: SymmetricKey) -> Data {
        key.withUnsafeBytes { Data($0) }
    }

    static func check(_ condition: Bool, _ what: @autoclosure () -> String) throws {
        guard condition else { throw Mismatch(what()) }
    }
}

// MARK: - Ordered JSON

/// A JSON value whose objects keep their keys in the order written, so the vector file reads in
/// protocol order. Rendering is done here rather than by Foundation, so the bytes don't change
/// with the toolchain.
enum OrderedJSON: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByArrayLiteral,
    ExpressibleByDictionaryLiteral {
    case string(String)
    case int(Int)
    /// Written as Swift's shortest round-trip form; only exact binary fractions are used.
    case number(Double)
    case array([OrderedJSON])
    case object([(String, OrderedJSON)])

    init(stringLiteral value: String) { self = .string(value) }
    init(integerLiteral value: Int) { self = .int(value) }
    init(arrayLiteral elements: OrderedJSON...) { self = .array(elements) }
    init(dictionaryLiteral elements: (String, OrderedJSON)...) { self = .object(elements) }

    static func hex(_ data: Data) -> OrderedJSON { .string(Hex.encode(data)) }

    /// Two-space indentation, one value per line.
    func rendered(indent: String = "") -> String {
        let inner = indent + "  "
        switch self {
        case .string(let value):
            return Self.quoted(value)
        case .int(let value):
            return String(value)
        case .number(let value):
            return value.isFinite ? "\(value)" : "null"
        case .array(let items):
            guard !items.isEmpty else { return "[]" }
            return "[\n" + items.map { inner + $0.rendered(indent: inner) }.joined(separator: ",\n") + "\n" + indent + "]"
        case .object(let pairs):
            guard !pairs.isEmpty else { return "{}" }
            let lines = pairs.map { inner + Self.quoted($0.0) + ": " + $0.1.rendered(indent: inner) }
            return "{\n" + lines.joined(separator: ",\n") + "\n" + indent + "}"
        }
    }

    private static func quoted(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }
}
