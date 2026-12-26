import CryptoKit
import Foundation
import Testing
@testable import FlickCore

@Suite("AimSolver")
struct AimSolverTests {
    let calibration = AimCalibration(reference: Attitude(yaw: 1.0, pitch: 0.3))

    @Test func calibratedCentreLandsInTheMiddle() {
        let input = AimInput(attitude: Attitude(yaw: 1.0, pitch: 0.3), calibration: calibration, swipeVelocity: Vector2(dx: 0, dy: -2000), tiltWeight: 1)
        let point = AimSolver.solve(input)
        #expect(abs(point.x - 0.5) < 1e-9)
        #expect(abs(point.y - 0.5) < 1e-9)
    }

    @Test func turningLeftMovesLeftAndTiltingUpMovesUp() {
        let point = AimSolver.tiltPoint(attitude: Attitude(yaw: 1.1, pitch: 0.4), calibration: calibration, gainX: 1.4, gainY: 1.6)
        #expect(point.x < 0.5)
        #expect(point.y < 0.5)
    }

    @Test func extremeTiltIsClamped() {
        let point = AimSolver.tiltPoint(attitude: Attitude(yaw: 3, pitch: -2), calibration: calibration, gainX: 10, gainY: 10)
        #expect((0...1).contains(point.x))
        #expect((0...1).contains(point.y))
    }

    @Test func yawWrapsAroundPi() {
        let near = AimCalibration(reference: Attitude(yaw: .pi - 0.05, pitch: 0))
        let point = AimSolver.tiltPoint(attitude: Attitude(yaw: -.pi + 0.05, pitch: 0), calibration: near, gainX: 1, gainY: 1)
        // A 0.1 rad turn to the left, not a 6.18 rad turn to the right.
        #expect(abs(point.x - 0.4) < 1e-9)
    }

    @Test func withoutMotionTheSwipeAngleAims() {
        let right = AimSolver.solve(AimInput(swipeVelocity: Vector2(dx: 1000, dy: -1000)))
        let left = AimSolver.solve(AimInput(swipeVelocity: Vector2(dx: -1000, dy: -1000)))
        let straight = AimSolver.solve(AimInput(swipeVelocity: Vector2(dx: 0, dy: -1000)))
        #expect(right.x == 1)
        #expect(left.x == 0)
        #expect(straight.x == 0.5)
    }

    @Test func fasterFlicksLandHigher() {
        let slow = AimSolver.swipePoint(velocity: Vector2(dx: 0, dy: -600), maxSpeed: 4000)
        let fast = AimSolver.swipePoint(velocity: Vector2(dx: 0, dy: -3800), maxSpeed: 4000)
        #expect(fast.y < slow.y)
    }

    @Test func nonFiniteInputsNeverEscape() {
        let point = AimSolver.solve(AimInput(attitude: Attitude(yaw: .nan, pitch: .infinity), calibration: calibration, swipeVelocity: Vector2(dx: .nan, dy: -1)))
        #expect(point.x.isFinite && point.y.isFinite)
        #expect((0...1).contains(point.x) && (0...1).contains(point.y))
    }

    @Test(arguments: [
        (Vector2(dx: 0, dy: -800), true),
        (Vector2(dx: 0, dy: -100), false),     // too slow
        (Vector2(dx: 0, dy: 900), false),      // downward
        (Vector2(dx: 2000, dy: -600), false),  // too sideways
        (Vector2(dx: 300, dy: -900), true),
    ])
    func flickDetection(velocity: Vector2, expected: Bool) {
        #expect(AimSolver.isFlick(velocity: velocity) == expected)
    }
}

@Suite("FilenameSanitizer")
struct FilenameSanitizerTests {
    @Test(arguments: [
        ("../../etc/passwd", "passwd"),
        ("..\\..\\Windows\\win.ini", "win.ini"),
        ("/absolute/path/photo.jpg", "photo.jpg"),
        (".hidden", "hidden"),
        ("...", "Flick"),
        ("", "Flick"),
        ("a:b.txt", "a-b.txt"),
        ("report.pdf.", "report.pdf"),
        ("  spaced name.png  ", "spaced name.png"),
    ])
    func sanitizes(raw: String, expected: String) {
        #expect(FilenameSanitizer.sanitize(raw) == expected)
    }

    @Test func stripsBidiOverrideSpoofing() {
        // "invoice\u{202E}fdp.exe" displays as "invoiceexe.pdf" without sanitizing.
        let name = FilenameSanitizer.sanitize("invoice\u{202E}fdp.exe")
        #expect(!name.unicodeScalars.contains { $0.value == 0x202E })
        #expect(name == "invoicefdp.exe")
    }

    @Test func stripsControlCharactersAndNul() {
        #expect(FilenameSanitizer.sanitize("ab\u{0}c\u{7}\nd.txt") == "abcd.txt")
    }

    @Test func capsLengthAndKeepsExtension() {
        let long = String(repeating: "é", count: 300) + ".jpeg"
        let name = FilenameSanitizer.sanitize(long)
        #expect(name.utf8.count <= FilenameSanitizer.maxBytes)
        #expect(name.hasSuffix(".jpeg"))
    }

    @Test func addsFallbackExtensionOnlyWhenMissing() {
        #expect(FilenameSanitizer.sanitize("IMG_0001", fallbackExtension: "heic") == "IMG_0001.heic")
        #expect(FilenameSanitizer.sanitize("IMG_0001.jpg", fallbackExtension: "heic") == "IMG_0001.jpg")
        #expect(FilenameSanitizer.sanitize("IMG", fallbackExtension: "../x") == "IMG")
    }

    @Test func uniqueNamesCountUp() {
        let taken: Set = ["a.txt", "a 2.txt", "b"]
        #expect(FilenameSanitizer.uniqueName("a.txt") { taken.contains($0) } == "a 3.txt")
        #expect(FilenameSanitizer.uniqueName("b") { taken.contains($0) } == "b 2")
        #expect(FilenameSanitizer.uniqueName("c.txt") { taken.contains($0) } == "c.txt")
    }
}

@Suite("LinkPolicy")
struct LinkPolicyTests {
    @Test(arguments: ["https://example.com", "http://example.com/a?b=c#d", "HTTPS://EXAMPLE.COM/path"])
    func allowsWebLinks(raw: String) {
        #expect(LinkPolicy.validate(raw) != nil)
    }

    @Test(arguments: [
        "file:///etc/passwd",
        "javascript:alert(1)",
        "ftp://example.com",
        "flickit://open",
        "x-apple.systempreferences:com.apple.preference.security",
        "https://user:pass@example.com",
        "https://bank.example@evil.example",
        "https://",
        "https:///nohost",
        "not a url",
        "https://exa mple.com",
        "",
    ])
    func rejectsEverythingElse(raw: String) {
        #expect(LinkPolicy.validate(raw) == nil)
    }

    @Test func rejectsOverlongLinks() {
        #expect(LinkPolicy.validate("https://example.com/" + String(repeating: "a", count: 2100)) == nil)
    }
}

@Suite("Message codec")
struct MessageCodecTests {
    @Test func roundTrips() throws {
        let message = try Message(.chunk, ChunkHeader(id: UUID(), offset: 42), payload: Data([1, 2, 3]))
        let decoded = try Message.decode(try message.encoded())
        #expect(decoded == message)
    }

    @Test func rejectsUnknownType() {
        var bytes = Data([99])
        bytes.appendUInt32BE(2)
        bytes.append(Data("{}".utf8))
        #expect(throws: FlickError.self) { try Message.decode(bytes) }
    }

    @Test func rejectsTruncatedAndLying() {
        #expect(throws: FlickError.self) { try Message.decode(Data([1, 0, 0])) }
        var lying = Data([1])
        lying.appendUInt32BE(1000) // claims more header than present
        lying.append(Data("{}".utf8))
        #expect(throws: FlickError.self) { try Message.decode(lying) }
    }

    @Test func rejectsOversizedHeader() {
        var bytes = Data([1])
        bytes.appendUInt32BE(UInt32(ProtocolLimits.maxHeaderLength + 1))
        bytes.append(Data(repeating: 0x20, count: ProtocolLimits.maxHeaderLength + 1))
        #expect(throws: FlickError.self) { try Message.decode(bytes) }
    }

    @Test func rejectsPayloadOnNonChunk() throws {
        var bytes = try Message(.complete, IDHeader(id: UUID())).encoded()
        bytes.append(0xFF)
        #expect(throws: FlickError.self) { try Message.decode(bytes) }
    }

    @Test func rejectsNonObjectHeaders() {
        for header in ["[1,2]", "\"str\"", "42", "{not json"] {
            var bytes = Data([4])
            bytes.appendUInt32BE(UInt32(header.utf8.count))
            bytes.append(Data(header.utf8))
            #expect(throws: FlickError.self) { try Message.decode(bytes) }
        }
    }

    @Test func wrongFieldTypesFailDecoding() throws {
        let message = Message(type: .accept, header: Data(#"{"id":"not-a-uuid","resumeOffset":"x"}"#.utf8))
        #expect(throws: FlickError.self) { try message.decodeHeader(AcceptHeader.self) }
    }

    @Test func remoteErrorsMapToLocalText() throws {
        let unknown = Message(type: .error, header: Data(#"{"code":"pwned","message":"Click here: evil.example"}"#.utf8))
        guard case .remote(_, let text)? = unknown.remoteError else {
            Issue.record("expected a remote error")
            return
        }
        #expect(!text.contains("evil"))
        #expect(Message.error(.notPaired).remoteError == .notPaired)
    }
}

@Suite("Crypto")
struct CryptoTests {
    @Test func cipherRoundTripsAndCountsUp() throws {
        let key = SymmetricKey(size: .bits256)
        var sender = RecordCipher(key: key)
        var receiver = RecordCipher(key: key)
        for i in 0..<5 {
            let plain = Data("record \(i)".utf8)
            let opened = try receiver.open(try sender.seal(plain))
            #expect(opened == plain)
        }
        #expect(sender.counter == 5)
    }

    @Test func tamperedRecordFails() throws {
        let key = SymmetricKey(size: .bits256)
        var sender = RecordCipher(key: key)
        var receiver = RecordCipher(key: key)
        var sealed = try sender.seal(Data("hello".utf8))
        sealed[sealed.startIndex] ^= 0x01
        #expect(throws: FlickError.self) { try receiver.open(sealed) }
    }

    @Test func replayedRecordFails() throws {
        let key = SymmetricKey(size: .bits256)
        var sender = RecordCipher(key: key)
        var receiver = RecordCipher(key: key)
        let first = try sender.seal(Data("a".utf8))
        _ = try receiver.open(first)
        #expect(throws: FlickError.self) { try receiver.open(first) }
    }

    @Test func reorderedRecordsFail() throws {
        let key = SymmetricKey(size: .bits256)
        var sender = RecordCipher(key: key)
        var receiver = RecordCipher(key: key)
        _ = try sender.seal(Data("0".utf8))
        let second = try sender.seal(Data("1".utf8))
        #expect(throws: FlickError.self) { try receiver.open(second) }
    }

    @Test func wrongKeyFails() throws {
        var sender = RecordCipher(key: SymmetricKey(size: .bits256))
        var receiver = RecordCipher(key: SymmetricKey(size: .bits256))
        #expect(throws: FlickError.self) { try receiver.open(try sender.seal(Data("x".utf8))) }
    }

    @Test func bothSidesDeriveTheSameKeys() throws {
        let sI = PrivateKey(), eI = PrivateKey(), sR = PrivateKey(), eR = PrivateKey()
        let transcript = Data("t".utf8)
        let a = try HandshakeCrypto.initiatorKeys(staticKey: sI, ephemeralKey: eI, responderStatic: sR.publicKey, responderEphemeral: eR.publicKey, transcript: transcript)
        let b = try HandshakeCrypto.responderKeys(staticKey: sR, ephemeralKey: eR, initiatorStatic: sI.publicKey, initiatorEphemeral: eI.publicKey, transcript: transcript)
        #expect(a.initiatorToResponder == b.initiatorToResponder)
        #expect(a.responderToInitiator == b.responderToInitiator)
        #expect(a.initiatorToResponder != a.responderToInitiator)
    }

    @Test func impostorWithoutTheStaticKeyGetsDifferentKeys() throws {
        let sI = PrivateKey(), eI = PrivateKey(), sR = PrivateKey(), eR = PrivateKey()
        let impostor = PrivateKey()
        let transcript = Data("t".utf8)
        // The impostor claims sI's public key but only holds its own private key.
        let real = try HandshakeCrypto.responderKeys(staticKey: sR, ephemeralKey: eR, initiatorStatic: sI.publicKey, initiatorEphemeral: eI.publicKey, transcript: transcript)
        let fake = try HandshakeCrypto.initiatorKeys(staticKey: impostor, ephemeralKey: eI, responderStatic: sR.publicKey, responderEphemeral: eR.publicKey, transcript: transcript)
        #expect(real.initiatorToResponder != fake.initiatorToResponder)
    }

    @Test func verificationCodeIsSixDigitsAndDeterministic() {
        let t = Data(repeating: 7, count: 32)
        let code = HandshakeCrypto.verificationCode(transcript: t)
        #expect(code.count == 6)
        #expect(code.allSatisfy { $0.isNumber })
        #expect(code == HandshakeCrypto.verificationCode(transcript: t))
        #expect(code != HandshakeCrypto.verificationCode(transcript: Data(repeating: 8, count: 32)))
    }

    @Test func commitmentBindsTheNonce() {
        let k = Data(repeating: 1, count: 32)
        let a = HandshakeCrypto.commitment(responderStatic: k, responderEphemeral: k, initiatorStatic: k, initiatorEphemeral: k, responderNonce: Data(repeating: 2, count: 32))
        let b = HandshakeCrypto.commitment(responderStatic: k, responderEphemeral: k, initiatorStatic: k, initiatorEphemeral: k, responderNonce: Data(repeating: 3, count: 32))
        #expect(a != b)
    }

    @Test func transcriptIsUnambiguous() {
        // Length prefixes stop "ab"+"c" colliding with "a"+"bc".
        let x = HandshakeCrypto.transcriptHash(label: "l", messages: [Data("ab".utf8), Data("c".utf8)])
        let y = HandshakeCrypto.transcriptHash(label: "l", messages: [Data("a".utf8), Data("bc".utf8)])
        #expect(x != y)
    }

    @Test func rejectsBadPublicKeys() {
        #expect(throws: FlickError.self) { try HandshakeCrypto.publicKey(Data(repeating: 0, count: 32)) }
        #expect(throws: FlickError.self) { try HandshakeCrypto.publicKey(Data(repeating: 1, count: 31)) }
    }
}

@Suite("Offer validation")
struct OfferValidationTests {
    func offer(kind: ItemKind = .photo, name: String = "IMG.HEIC", size: Int64 = 10, sha: String = String(repeating: "a", count: 64), url: String? = nil) -> OfferHeader {
        OfferHeader(id: UUID(), kind: kind, name: name, uti: "public.heic", size: size, sha256: sha,
                    landing: NormalizedPoint(x: 0.2, y: 0.3), velocity: Vector2(dx: 0, dy: -1), url: url)
    }

    @Test func acceptsAGoodOffer() throws {
        let valid = try ValidatedOffer.validate(offer(), maxBytes: 100)
        #expect(valid.name == "IMG.HEIC")
    }

    @Test func rejectsOversize() {
        #expect(throws: FlickError.tooLarge(limit: 5)) { try ValidatedOffer.validate(offer(size: 6), maxBytes: 5) }
    }

    @Test func rejectsNegativeSizeAndBadDigest() {
        #expect(throws: FlickError.self) { try ValidatedOffer.validate(offer(size: -1), maxBytes: 100) }
        #expect(throws: FlickError.self) { try ValidatedOffer.validate(offer(sha: "zz"), maxBytes: 100) }
        #expect(throws: FlickError.self) { try ValidatedOffer.validate(offer(sha: String(repeating: "A", count: 64)), maxBytes: 100) }
    }

    @Test func sanitizesTraversalNames() throws {
        #expect(try ValidatedOffer.validate(offer(name: "../../.ssh/authorized_keys"), maxBytes: 100).name == "authorized_keys")
    }

    @Test func linksMustBeWebAndEmpty() {
        #expect(throws: FlickError.self) { try ValidatedOffer.validate(offer(kind: .link, size: 0, url: "file:///etc/passwd"), maxBytes: 100) }
        #expect(throws: FlickError.self) { try ValidatedOffer.validate(offer(kind: .link, size: 5, url: "https://example.com"), maxBytes: 100) }
        #expect(throws: FlickError.self) { try ValidatedOffer.validate(offer(kind: .photo, url: "https://example.com"), maxBytes: 100) }
    }

    @Test func clampsLandingAndVelocity() throws {
        var header = offer()
        header.landing = NormalizedPoint(x: 5, y: -3)
        header.velocity = Vector2(dx: 1e9, dy: 0)
        let valid = try ValidatedOffer.validate(header, maxBytes: 100)
        #expect(valid.landing == NormalizedPoint(x: 1, y: 0))
        #expect(valid.velocity.length <= 20.0001)
    }
}
