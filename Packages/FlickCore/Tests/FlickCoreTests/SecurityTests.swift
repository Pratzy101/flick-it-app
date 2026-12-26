import CryptoKit
import Foundation
import Network
import Testing
@testable import FlickCore

// Attack-path and hostile-input tests from the QA/Security review. Each one maps to a threat in
// Docs/THREAT_MODEL.md. They reuse `Rig`, `TestHost` and `NWListenerBox` from ProtocolTests.swift.

@Suite("Security: pairing and handshake attacks")
struct SecurityTests {
    /// Curve25519 points of small order (libsodium's blocklist). DH with any of them gives an
    /// all-zero secret that an attacker can predict.
    static let lowOrderPoints: [[UInt8]] = {
        let zero = [UInt8](repeating: 0, count: 32)
        var one = zero
        one[0] = 1
        let order8a: [UInt8] = [
            0xE0, 0xEB, 0x7A, 0x7C, 0x3B, 0x41, 0xB8, 0xAE, 0x16, 0x56, 0xE3, 0xFA, 0xF1, 0x9F, 0xC4, 0x6A,
            0xDA, 0x09, 0x8D, 0xEB, 0x9C, 0x32, 0xB1, 0xFD, 0x86, 0x62, 0x05, 0x16, 0x5F, 0x49, 0xB8, 0x00,
        ]
        let order8b: [UInt8] = [
            0x5F, 0x9C, 0x95, 0xBC, 0xA3, 0x50, 0x8C, 0x24, 0xB1, 0xD0, 0xB1, 0x55, 0x9C, 0x83, 0xEF, 0x5B,
            0x04, 0x44, 0x5C, 0xC4, 0x58, 0x1C, 0x8E, 0x86, 0xD8, 0x22, 0x4E, 0xDD, 0xD0, 0x9F, 0x11, 0x57,
        ]
        /// Little-endian p - 1, p and p + 1 (p = 2^255 - 19): low byte varies, the rest is 0xFF..0x7F.
        func nearP(_ low: UInt8) -> [UInt8] {
            var bytes = [UInt8](repeating: 0xFF, count: 32)
            bytes[0] = low
            bytes[31] = 0x7F
            return bytes
        }
        return [zero, one, order8a, order8b, nearP(0xEC), nearP(0xED), nearP(0xEE)]
    }()

    // MARK: Man in the middle

    /// A relaying attacker runs one pairing with the phone and a separate one with the Mac. The two
    /// codes the user compares come from independent transcripts and match only by chance, so this
    /// test has a one-in-a-million false-failure rate by design (the SAS bound).
    @Test func relayingAttackerShowsDifferentCodesOnPhoneAndMac() async throws {
        let phoneLeg = try Rig(); defer { phoneLeg.cleanUp() } // phone <-> attacker posing as a Mac
        let macLeg = try Rig(); defer { macLeg.cleanUp() }     // attacker posing as a phone <-> Mac
        let attackerAsMac = TestHost()
        let realMac = TestHost(pairingAnswer: false)
        let toAttacker = phoneLeg.connect(host: attackerAsMac)
        let toMac = macLeg.connect(host: realMac)

        let phoneSession = try await phoneLeg.initiator(toAttacker.phone).beginPairing(trust: phoneLeg.phoneTrust)
        let attackerSession = try await macLeg.initiator(toMac.phone).beginPairing(trust: macLeg.phoneTrust)
        await toMac.responder.value // the real Mac's user sees the code and says no
        let macCode = try #require(await realMac.shownCodes.first)

        #expect(attackerSession.code == macCode)  // each leg agrees with itself...
        #expect(phoneSession.code != macCode)     // ...but the screens the user compares differ

        phoneSession.cancel()
        attackerSession.cancel()
        await toAttacker.responder.value
        #expect(try phoneLeg.phoneTrust.peers().isEmpty)
        #expect(try macLeg.macTrust.peers().isEmpty)
    }

    /// Without a commitment an attacker could grind its keys against the phone's nonce. The phone
    /// must refuse such a reply and never send its nonce.
    @Test func phoneRefusesAPairReplyWithoutCommitment() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        let (a, b) = InMemoryRecordChannel.pair()
        let fakeMac = MessageChannel(b)
        let pairing = Task { try await rig.initiator(MessageChannel(a)).beginPairing(trust: rig.phoneTrust) }

        _ = try await fakeMac.expect(.hello, timeout: .seconds(5))
        let reply = HelloHeader(
            v: 1, mode: .pair, name: "Fake Mac", s: rig.macKey.publicKey.rawRepresentation,
            e: PrivateKey().publicKey.rawRepresentation, commit: nil
        )
        try await fakeMac.send(Message(.hello, reply))

        await #expect(throws: FlickError.self) { _ = try await pairing.value }
        await #expect(throws: FlickError.timedOut) { _ = try await fakeMac.receive(timeout: .milliseconds(300)) }
        #expect(try rig.phoneTrust.peers().isEmpty)
    }

    /// A "Mac" that reflects the phone's own static key is refused before the phone's nonce goes out.
    @Test func phoneRefusesAMacReflectingItsOwnKey() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        let (a, b) = InMemoryRecordChannel.pair()
        let fakeMac = MessageChannel(b)
        let pairing = Task { try await rig.initiator(MessageChannel(a)).beginPairing(trust: rig.phoneTrust) }

        let (first, _) = try await fakeMac.expect(.hello, timeout: .seconds(5))
        let phoneHello = try first.decodeHeader(HelloHeader.self)
        let reply = HelloHeader(
            v: 1, mode: .pair, name: "Mirror", s: phoneHello.s,
            e: PrivateKey().publicKey.rawRepresentation, commit: Data(repeating: 9, count: 32)
        )
        try await fakeMac.send(Message(.hello, reply))

        await #expect(throws: FlickError.verificationFailed) { _ = try await pairing.value }
        await #expect(throws: FlickError.timedOut) { _ = try await fakeMac.receive(timeout: .milliseconds(300)) }
    }

    // MARK: Low-order points

    @Test(arguments: SecurityTests.lowOrderPoints)
    func lowOrderPointsNeverProduceSessionKeys(point: [UInt8]) {
        let sI = PrivateKey(), eI = PrivateKey(), sR = PrivateKey()
        #expect(throws: (any Error).self) {
            let bad = try HandshakeCrypto.publicKey(Data(point))
            _ = try HandshakeCrypto.initiatorKeys(
                staticKey: sI, ephemeralKey: eI, responderStatic: sR.publicKey,
                responderEphemeral: bad, transcript: Data()
            )
        }
    }

    /// The Mac aborts on a low-order ephemeral before any code reaches its screen.
    @Test(arguments: SecurityTests.lowOrderPoints)
    func macRefusesALowOrderEphemeralBeforeShowingACode(point: [UInt8]) async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        let host = TestHost()
        let link = rig.connect(host: host)
        let hello = HelloHeader(
            v: 1, mode: .pair, name: "Evil", s: PrivateKey().publicKey.rawRepresentation, e: Data(point), commit: nil
        )
        try await link.phone.send(Message(.hello, hello))
        if (try? await link.phone.expect(.hello, timeout: .seconds(5))) != nil {
            _ = try? await link.phone.send(Message(.pairRequest, NonceHeader(n: Data(repeating: 7, count: 32))))
        }
        await link.responder.value
        #expect(await host.shownCodes.isEmpty)
        #expect(try rig.macTrust.peers().isEmpty)
    }

    // MARK: Pairing confirmation

    /// Only `pairConfirm` is accepted while codes are on screen. An offer smuggled in instead
    /// pins nothing and delivers nothing.
    @Test func offerDuringPairingIsRefused() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        let host = TestHost() // the Mac user would say yes
        let link = rig.connect(host: host)
        let session = try await rig.initiator(link.phone).beginPairing(trust: rig.phoneTrust)
        let item = try PreparedItem.prepare(.link(URL(string: "https://example.com")!))
        try await link.phone.send(Message(.offer, item.offer(landing: .center, velocity: .zero)))
        await link.responder.value
        #expect(try rig.macTrust.peers().isEmpty)
        #expect(await host.receivedItems.isEmpty)
        session.cancel()
    }

    /// An on-path attacker injecting an unencrypted "yes" after the key exchange fails
    /// authentication and pins nothing.
    @Test func plaintextConfirmInjectedAfterKeyExchangeIsRejected() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        let host = TestHost()
        let link = rig.connect(host: host)
        let session = try await rig.initiator(link.phone).beginPairing(trust: rig.phoneTrust)
        link.macRaw.injectIncoming(try Message(.pairConfirm, ConfirmHeader(ok: true)).encoded())
        await link.responder.value
        #expect(try rig.macTrust.peers().isEmpty)
        session.cancel()
    }

    // MARK: Session

    /// Skipping the handshake entirely gets nothing.
    @Test func offerWithoutHandshakeIsRefused() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        try rig.prePair()
        let host = TestHost()
        let link = rig.connect(host: host)
        let item = try PreparedItem.prepare(.link(URL(string: "https://example.com")!))
        try await link.phone.send(Message(.offer, item.offer(landing: .center, velocity: .zero)))
        await #expect(throws: FlickError.self) { _ = try await link.phone.expect(.accept, timeout: .seconds(5)) }
        await link.responder.value
        #expect(await host.events.isEmpty)
    }

    @Test func wrongProtocolVersionIsRefused() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        try rig.prePair()
        let host = TestHost()
        let link = rig.connect(host: host)
        let hello = HelloHeader(
            v: 2, mode: .session, name: "Future", s: rig.phoneKey.publicKey.rawRepresentation,
            e: PrivateKey().publicKey.rawRepresentation, commit: nil
        )
        try await link.phone.send(Message(.hello, hello))
        await #expect(throws: FlickError.self) { _ = try await link.phone.expect(.hello, timeout: .seconds(5)) }
        await link.responder.value
        #expect(await host.events.isEmpty)
    }

    // MARK: Transfer

    @Test func chunkPastTheOfferedSizeIsRejected() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        try rig.prePair()
        let host = TestHost()
        let link = rig.connect(host: host)
        let initiator = rig.initiator(link.phone)
        try await initiator.openSession(expected: rig.macPeer)
        let item = try PreparedItem.prepare(.file(try rig.makeFile(bytes: 1000), kind: .document, uti: "public.data", name: "o.bin"))
        try await link.phone.send(Message(.offer, item.offer(landing: .center, velocity: .zero)))
        _ = try await link.phone.expect(.accept, timeout: .seconds(5))
        try await link.phone.send(Message(.chunk, ChunkHeader(id: item.id, offset: 0), payload: Data(repeating: 1, count: 1001)))
        await link.responder.value
        #expect(await host.receivedItems.isEmpty)
        #expect(await host.failures.isEmpty == false)
        let saved = (try? FileManager.default.contentsOfDirectory(atPath: rig.storage.folder.path)) ?? []
        #expect(saved.isEmpty)
    }

    /// `complete` before every byte arrived is refused and nothing lands. The partial survives so
    /// a later attempt can resume.
    @Test func completeBeforeAllDataIsRefusedAndThePartialIsKept() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        try rig.prePair()
        let host = TestHost()
        let link = rig.connect(host: host)
        let initiator = rig.initiator(link.phone)
        try await initiator.openSession(expected: rig.macPeer)
        let item = try PreparedItem.prepare(.file(try rig.makeFile(bytes: 1000), kind: .document, uti: "public.data", name: "c.bin"))
        try await link.phone.send(Message(.offer, item.offer(landing: .center, velocity: .zero)))
        _ = try await link.phone.expect(.accept, timeout: .seconds(5))
        try await link.phone.send(Message(.chunk, ChunkHeader(id: item.id, offset: 0), payload: Data(repeating: 1, count: 500)))
        try await link.phone.send(Message(.complete, IDHeader(id: item.id)))
        await link.responder.value
        #expect(await host.receivedItems.isEmpty)
        let partial = rig.storage.partialURL(sha256: item.sha256, size: item.size)
        let size = try FileManager.default.attributesOfItem(atPath: partial.path)[.size] as? Int64
        #expect(size == 500)
    }

    /// A partial whose bytes don't match the offer is resumed, fails the final digest, and is
    /// deleted. The retry starts from zero and lands intact.
    @Test func poisonedPartialIsCaughtDiscardedAndRetried() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        try rig.prePair()
        let size = ProtocolLimits.chunkSize * 2
        let source = try rig.makeFile(bytes: size)
        let item = try PreparedItem.prepare(.file(source, kind: .video, uti: "public.mpeg-4", name: "clip.mp4"))
        let partial = rig.storage.partialURL(sha256: item.sha256, size: item.size)
        try FileManager.default.createDirectory(at: rig.storage.partials, withIntermediateDirectories: true)
        try Data(repeating: 0xAA, count: ProtocolLimits.chunkSize).write(to: partial)

        let host = TestHost()
        let first = rig.connect(host: host)
        let initiator1 = rig.initiator(first.phone)
        try await initiator1.openSession(expected: rig.macPeer)
        await #expect(throws: FlickError.hashMismatch) {
            try await initiator1.transfer(item, landing: .center, velocity: .zero) { _ in }
        }
        await first.responder.value
        #expect(!FileManager.default.fileExists(atPath: partial.path))
        #expect(await host.receivedItems.isEmpty)

        let second = rig.connect(host: host)
        let initiator2 = rig.initiator(second.phone)
        try await initiator2.openSession(expected: rig.macPeer)
        try await initiator2.transfer(item, landing: .center, velocity: .zero) { _ in }
        second.phone.close()
        await second.responder.value
        let saved = try #require(await host.receivedItems.first?.fileURL)
        #expect(try FileDigest.sha256(of: saved).hex == item.sha256)
    }

    /// With no size cap configured, a hostile size near Int64.max is refused rather than
    /// overflowing the free-space check.
    @Test func hugeOfferToAnUncappedReceiverIsRefusedNotACrash() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        try rig.prePair()
        let host = TestHost(maxBytes: .max)
        let link = rig.connect(host: host)
        let initiator = rig.initiator(link.phone)
        try await initiator.openSession(expected: rig.macPeer)
        let header = OfferHeader(
            id: UUID(), kind: .video, name: "huge.mov", uti: "com.apple.quicktime-movie", size: .max,
            sha256: String(repeating: "a", count: 64), landing: .center, velocity: .zero, url: nil
        )
        try await link.phone.send(Message(.offer, header))
        await #expect(throws: FlickError.self) { _ = try await link.phone.expect(.accept, timeout: .seconds(5)) }
        await link.responder.value
        #expect(await host.receivedItems.isEmpty)
    }

    // MARK: Parsing

    /// The first record from an unauthenticated peer is parsed as JSON. Deep nesting must be
    /// rejected, not recurse until the stack overflows.
    @Test func deeplyNestedHeaderIsRejectedWithoutCrashing() {
        let depth = 5_000
        let json = #"{"a":"# + String(repeating: "[", count: depth) + String(repeating: "]", count: depth) + "}"
        var bytes = Data([MessageType.hello.rawValue])
        bytes.appendUInt32BE(UInt32(json.utf8.count))
        bytes.append(Data(json.utf8))
        #expect(throws: FlickError.self) { try Message.decode(bytes).decodeHeader(HelloHeader.self) }
    }

    /// Peer names reach the Mac's pairing prompt and cards. No control, bidi or zero-width
    /// characters, and a bounded length.
    @Test func peerNamesLoseControlAndBidiCharacters() {
        let hidden: Set<Unicode.GeneralCategory> = [.control, .format]
        let name = Initiator.cleanName("Evil\u{202E}enohPi\u{200B}\u{0}\n" + String(repeating: "x", count: 500))
        #expect(!name.unicodeScalars.contains(where: { hidden.contains($0.properties.generalCategory) }))
        #expect(name.count <= ProtocolLimits.maxNameLength)
        #expect(Initiator.cleanName("\u{202E}\n ") == "Unnamed device")
    }
}

@Suite("Security: framer limits over real TCP")
struct FramerLimitTests {
    /// A raw TCP client sends a bad length prefix. The framer must fail the connection at once
    /// instead of buffering or waiting for a record that never ends.
    @Test(.timeLimit(.minutes(1)), arguments: [UInt32(0), UInt32(ProtocolLimits.maxRecordLength + 1), UInt32.max])
    func badLengthPrefixFailsTheConnection(length: UInt32) async throws {
        let listener = try NWListenerBox()
        defer { listener.cancel() }
        let port = try await listener.ready()
        let raw = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        try await NetworkRecordChannel(connection: raw).start()
        defer { raw.cancel() }
        let server = try await listener.nextChannel()

        var bytes = Data()
        bytes.appendUInt32BE(length)
        bytes.append(Data(repeating: 0x41, count: 64))
        raw.send(content: bytes, completion: .idempotent)

        do {
            _ = try await MessageChannel(server).receive(timeout: .seconds(10))
            Issue.record("a record with length \(length) was delivered")
        } catch let error as FlickError {
            #expect(error != .timedOut, "the framer should fail the connection, not leave it hanging")
        }
    }
}

@Suite("Security: file key stores")
struct FileKeyStoreTests {
    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "flickit-keys-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    private func mode(of url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    @Test func identityFileIsOwnerOnlyAndStable() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileIdentityStore(directory: dir)
        let first = try store.loadOrCreate()
        #expect(try store.loadOrCreate().rawRepresentation == first.rawRepresentation)
        #expect(try mode(of: store.fileURL) == 0o600)
    }

    @Test func corruptIdentityIsAnErrorNotANewKey() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = FileIdentityStore(directory: dir)
        try Data("not a key".utf8).write(to: store.fileURL)
        #expect(throws: FlickError.self) { try store.loadOrCreate() }
        #expect(try Data(contentsOf: store.fileURL) == Data("not a key".utf8))
    }

    /// An identity that exists but can't be read must not be silently replaced: that would drop
    /// every pairing without telling anyone.
    @Test func unreadableIdentityIsAnErrorNotANewKey() throws {
        guard getuid() != 0 else { return } // root reads anything; the check is meaningless
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileIdentityStore(directory: dir)
        let original = try store.loadOrCreate()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: store.fileURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.fileURL.path) }

        #expect(throws: FlickError.self) { try store.loadOrCreate() }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.fileURL.path)
        #expect(try store.loadOrCreate().rawRepresentation == original.rawRepresentation)
    }

    @Test func trustFileRoundTripsAndIsOwnerOnly() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let peer = TrustedPeer(name: "Phone", publicKey: PrivateKey().publicKey.rawRepresentation)
        try FileTrustStore(directory: dir).add(peer)
        let reloaded = FileTrustStore(directory: dir)
        #expect(reloaded.peer(publicKey: peer.publicKey)?.fingerprint == peer.fingerprint)
        #expect(try mode(of: reloaded.fileURL) == 0o600)
    }

    /// An unreadable trust list is an error. Treating it as empty would let the next pairing
    /// overwrite it and drop every other trusted device.
    @Test func unreadableTrustListIsAnErrorAndIsNotOverwritten() throws {
        guard getuid() != 0 else { return }
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileTrustStore(directory: dir)
        let kept = TrustedPeer(name: "A", publicKey: PrivateKey().publicKey.rawRepresentation)
        try store.add(kept)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: store.fileURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.fileURL.path) }

        #expect(throws: FlickError.self) { try store.peers() }
        let other = TrustedPeer(name: "B", publicKey: PrivateKey().publicKey.rawRepresentation)
        #expect(throws: FlickError.self) { try store.add(other) }
        #expect(store.peer(publicKey: kept.publicKey) == nil) // unreadable fails closed: not trusted

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.fileURL.path)
        #expect(try store.peers().map(\.fingerprint) == [kept.fingerprint])
    }
}

@Suite("Security: receiver waiters")
struct ReceiverWaiterTests {
    /// Offer IDs come from the peer. Two pending offers with the same ID must both resolve; before
    /// the fix the first waiter was overwritten and its connection hung forever.
    @Test(.timeLimit(.minutes(1)))
    func reusedOfferIDNeverStrandsAWaiter() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "flickit-waiters-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let receiver = FlickReceiver(
            identity: InMemoryIdentityStore(), trust: InMemoryTrustStore(),
            settings: ReceiverSettings(autoAccept: false, deviceName: "Test Mac"),
            storage: ReceivedStorage(folder: root.appending(path: "Received"), partials: root.appending(path: "Partials")),
            advertises: false
        )
        let offer = IncomingOffer(
            id: UUID(), peerName: "Phone", kind: .link, name: "example.com", size: 0,
            landing: .center, velocity: .zero, link: URL(string: "https://example.com")
        )
        let first = Task { await receiver.decideOffer(offer) }
        try await Task.sleep(for: .milliseconds(200))
        let second = Task { await receiver.decideOffer(offer) }
        try await Task.sleep(for: .milliseconds(200))
        await receiver.decide(offer: offer.id, accept: true)

        let a = await first.value
        let b = await second.value
        #expect(Set([a, b]) == [false, true])
    }
}
