import CryptoKit
import Foundation
import Network
import Testing
@testable import FlickCore

/// A scriptable stand-in for `FlickReceiver`.
actor TestHost: ResponderHost {
    var settings: ReceiverSettings
    var pairingArmed: Bool
    var pairingAnswer: Bool
    var offerAnswer: Bool
    private(set) var events: [ReceiverEvent] = []
    private(set) var shownCodes: [String] = []
    private var partials: Set<String> = []

    init(autoAccept: Bool = true, maxBytes: Int64 = 1 << 30, pairingArmed: Bool = true, pairingAnswer: Bool = true, offerAnswer: Bool = true) {
        settings = ReceiverSettings(autoAccept: autoAccept, maxItemBytes: maxBytes, deviceName: "Test Mac")
        self.pairingArmed = pairingArmed
        self.pairingAnswer = pairingAnswer
        self.offerAnswer = offerAnswer
    }

    func currentSettings() async -> ReceiverSettings { settings }
    func reservePairingSlot() async -> Bool { pairingArmed }
    func releasePairingSlot(succeeded: Bool) async {}
    func decidePairing(_ request: PairingRequest) async -> Bool {
        shownCodes.append(request.code)
        return pairingAnswer
    }
    func decideOffer(_ offer: IncomingOffer) async -> Bool { offerAnswer }
    func emit(_ event: ReceiverEvent) async { events.append(event) }
    func reservePartial(_ key: String) async -> Bool { partials.insert(key).inserted }
    func releasePartial(_ key: String) async { partials.remove(key) }
    private(set) var sessions: [UUID] = []
    /// Like `FlickReceiver`: a new session waits (briefly) for a dropped connection to release its
    /// partial file, so a resume isn't refused as busy. Without this, the retry's offer could beat
    /// the old responder's cleanup (a flaky failure seen on 23 Nov).
    func sessionOpened(peer: TrustedPeer, connection: UUID) async {
        sessions.append(connection)
        for _ in 0..<100 where !partials.isEmpty {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    var receivedItems: [ReceivedItem] {
        events.compactMap { if case .itemReceived(let item) = $0 { item } else { nil } }
    }

    var failures: [FlickError] {
        events.compactMap { if case .transferFailed(_, let error) = $0 { error } else { nil } }
    }
}

/// Two devices joined by an in-memory link.
struct Rig {
    let phoneKey = PrivateKey()
    let macKey = PrivateKey()
    let phoneTrust = InMemoryTrustStore()
    let macTrust = InMemoryTrustStore()
    let storage: ReceivedStorage
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "flickit-tests-\(UUID().uuidString)")
        storage = ReceivedStorage(folder: root.appending(path: "Received"), partials: root.appending(path: "Partials"))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    var macPeer: TrustedPeer { TrustedPeer(name: "Test Mac", publicKey: macKey.publicKey.rawRepresentation) }
    var phonePeer: TrustedPeer { TrustedPeer(name: "Test Phone", publicKey: phoneKey.publicKey.rawRepresentation) }

    /// Pins both sides as if they had paired.
    func prePair() throws {
        try phoneTrust.add(macPeer)
        try macTrust.add(phonePeer)
    }

    /// Starts a responder on one end of a fresh link and returns the phone's end.
    func connect(host: TestHost) -> (phone: MessageChannel, raw: InMemoryRecordChannel, macRaw: InMemoryRecordChannel, responder: Task<Void, Never>) {
        let (a, b) = InMemoryRecordChannel.pair()
        let responder = Responder(channel: MessageChannel(b), identity: macKey, deviceName: "Test Mac", trust: macTrust, storage: storage, host: host)
        let task = Task { await responder.run() }
        return (MessageChannel(a), a, b, task)
    }

    func initiator(_ channel: MessageChannel, key: PrivateKey? = nil) -> Initiator {
        Initiator(channel: channel, identity: key ?? phoneKey, deviceName: "Test Phone")
    }

    func makeFile(bytes: Int, name: String = "sample.bin") throws -> URL {
        let url = root.appending(path: name)
        var data = Data(count: bytes)
        for i in 0..<bytes { data[i] = UInt8(truncatingIfNeeded: i &* 31 &+ 7) }
        try data.write(to: url)
        return url
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }
}

final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [TransferProgress] = []
    func add(_ p: TransferProgress) { lock.withLock { values.append(p) } }
    var all: [TransferProgress] { lock.withLock { values } }
}

@Suite("Protocol, end to end over an in-memory link")
struct ProtocolTests {
    // MARK: Pairing

    @Test func pairingPinsBothSidesAndCodesMatch() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        let host = TestHost()
        let link = rig.connect(host: host)
        let session = try await rig.initiator(link.phone).beginPairing(trust: rig.phoneTrust)
        let peer = try await session.confirm(matches: true)
        await link.responder.value

        #expect(peer.publicKey == rig.macKey.publicKey.rawRepresentation)
        #expect(try rig.phoneTrust.peers().count == 1)
        #expect(try rig.macTrust.peers().first?.publicKey == rig.phoneKey.publicKey.rawRepresentation)
        #expect(await host.shownCodes == [session.code])
    }

    @Test func macSayingNoStoresNothing() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        let host = TestHost(pairingAnswer: false)
        let link = rig.connect(host: host)
        let session = try await rig.initiator(link.phone).beginPairing(trust: rig.phoneTrust)
        await #expect(throws: FlickError.pairingRejected) { try await session.confirm(matches: true) }
        await link.responder.value
        #expect(try rig.phoneTrust.peers().isEmpty)
        #expect(try rig.macTrust.peers().isEmpty)
    }

    @Test func phoneSayingNoStoresNothing() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        let host = TestHost()
        let link = rig.connect(host: host)
        let session = try await rig.initiator(link.phone).beginPairing(trust: rig.phoneTrust)
        await #expect(throws: FlickError.pairingRejected) { try await session.confirm(matches: false) }
        await link.responder.value
        #expect(try rig.phoneTrust.peers().isEmpty)
        #expect(try rig.macTrust.peers().isEmpty)
    }

    @Test func pairingIsRefusedWhenNotArmed() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        let link = rig.connect(host: TestHost(pairingArmed: false))
        await #expect(throws: FlickError.pairingClosed) {
            _ = try await rig.initiator(link.phone).beginPairing(trust: rig.phoneTrust)
        }
    }

    @Test func aBrokenCommitmentAbortsPairing() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        let link = rig.connect(host: TestHost())
        // Flip a byte in the responder's nonce (its second record) so it no longer matches the commitment.
        link.macRaw.outgoingFilter = { record, index in
            guard index == 1 else { return record }
            var tampered = record
            if let range = tampered.range(of: Data(#""n":""#.utf8)) {
                let i = range.upperBound
                tampered[i] = tampered[i] == UInt8(ascii: "A") ? UInt8(ascii: "B") : UInt8(ascii: "A")
            }
            return tampered
        }
        await #expect(throws: FlickError.self) {
            _ = try await rig.initiator(link.phone).beginPairing(trust: rig.phoneTrust)
        }
        #expect(try rig.phoneTrust.peers().isEmpty)
    }

    // MARK: Session

    @Test func unpairedPhoneCannotSend() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        try rig.phoneTrust.add(rig.macPeer) // phone thinks it's paired; Mac doesn't know it
        let link = rig.connect(host: TestHost())
        await #expect(throws: FlickError.notPaired) {
            try await rig.initiator(link.phone).openSession(expected: rig.macPeer)
        }
    }

    @Test func impostorMacIsRejected() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        try rig.prePair()
        let link = rig.connect(host: TestHost())
        let wrong = TrustedPeer(name: "Test Mac", publicKey: PrivateKey().publicKey.rawRepresentation)
        await #expect(throws: FlickError.peerMismatch) {
            try await rig.initiator(link.phone).openSession(expected: wrong)
        }
    }

    @Test func impostorPhoneClaimingAPinnedKeyCannotTalk() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        try rig.prePair()
        let host = TestHost()
        let link = rig.connect(host: host)
        // Sends the pinned phone's public key but holds a different private key.
        let impostorKey = PrivateKey()
        let ephemeral = PrivateKey()
        let hello = HelloHeader(v: 1, mode: .session, name: "Evil", s: rig.phoneKey.publicKey.rawRepresentation, e: ephemeral.publicKey.rawRepresentation, commit: nil)
        let m1 = try await link.phone.send(Message(.hello, hello))
        let (reply, m2) = try await link.phone.expect(.hello)
        let r = try reply.decodeHeader(HelloHeader.self)
        let transcript = HandshakeCrypto.transcriptHash(label: "flickit/v1/session", messages: [m1, m2])
        let keys = try HandshakeCrypto.initiatorKeys(staticKey: impostorKey, ephemeralKey: ephemeral, responderStatic: try HandshakeCrypto.publicKey(r.s), responderEphemeral: try HandshakeCrypto.publicKey(r.e), transcript: transcript)
        link.phone.enableEncryption(sendKey: keys.initiatorToResponder, receiveKey: keys.responderToInitiator)
        let item = try PreparedItem.prepare(.link(URL(string: "https://example.com")!))
        _ = try? await link.phone.send(Message(.offer, item.offer(landing: .center, velocity: .zero)))
        await link.responder.value
        #expect(await host.receivedItems.isEmpty)
        #expect(await host.events.isEmpty)
    }

    // MARK: Transfer

    @Test func fileArrivesIntactAcrossManyChunks() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        try rig.prePair()
        let host = TestHost()
        let link = rig.connect(host: host)
        let size = ProtocolLimits.chunkSize * 3 + 12_345
        let source = try rig.makeFile(bytes: size, name: "IMG_0001.HEIC")
        let item = try PreparedItem.prepare(.file(source, kind: .photo, uti: "public.heic", name: "IMG_0001.HEIC"))
        let log = ProgressLog()

        let initiator = rig.initiator(link.phone)
        try await initiator.openSession(expected: rig.macPeer)
        try await initiator.transfer(item, landing: NormalizedPoint(x: 0.25, y: 0.75), velocity: Vector2(dx: 0.1, dy: -2), progress: log.add)
        link.phone.close()
        await link.responder.value

        let received = try #require(await host.receivedItems.first)
        let saved = try #require(received.fileURL)
        #expect(try FileDigest.sha256(of: saved).hex == item.sha256)
        #expect(received.name == "IMG_0001.HEIC")
        #expect(received.landing == NormalizedPoint(x: 0.25, y: 0.75))
        #expect(log.all.last?.phase == .landed)
    }

    @Test func emptyFileWorks() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        try rig.prePair()
        let host = TestHost()
        let link = rig.connect(host: host)
        let item = try PreparedItem.prepare(.file(try rig.makeFile(bytes: 0, name: "empty.txt"), kind: .document, uti: "public.plain-text", name: "empty.txt"))
        let initiator = rig.initiator(link.phone)
        try await initiator.openSession(expected: rig.macPeer)
        try await initiator.transfer(item, landing: .center, velocity: .zero) { _ in }
        link.phone.close()
        await link.responder.value
        #expect(await host.receivedItems.count == 1)
    }

    @Test func linkArrivesAndIsValidated() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        try rig.prePair()
        let host = TestHost()
        let link = rig.connect(host: host)
        let item = try PreparedItem.prepare(.link(URL(string: "https://www.apple.com/mac/")!))
        let initiator = rig.initiator(link.phone)
        try await initiator.openSession(expected: rig.macPeer)
        try await initiator.transfer(item, landing: .center, velocity: .zero) { _ in }
        link.phone.close()
        await link.responder.value
        let received = try #require(await host.receivedItems.first)
        #expect(received.link?.absoluteString == "https://www.apple.com/mac/")
        #expect(received.fileURL == nil)
    }

    @Test func nonWebLinksNeverReachTheMac() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        #expect(throws: FlickError.unsupportedLink) { try PreparedItem.prepare(.link(URL(string: "file:///etc/passwd")!)) }
        // A hostile sender skipping its own checks is stopped by the receiver.
        try rig.prePair()
        let host = TestHost()
        let link = rig.connect(host: host)
        let initiator = rig.initiator(link.phone)
        try await initiator.openSession(expected: rig.macPeer)
        let header = OfferHeader(id: UUID(), kind: .link, name: "x", uti: "public.url", size: 0, sha256: String(repeating: "0", count: 64), landing: .center, velocity: .zero, url: "javascript:alert(1)")
        try await link.phone.send(Message(.offer, header))
        await #expect(throws: FlickError.self) { _ = try await link.phone.expect(.accept, timeout: .seconds(5)) }
        await link.responder.value
        #expect(await host.receivedItems.isEmpty)
    }

    @Test func lyingDigestIsCaughtAndNothingIsSaved() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        try rig.prePair()
        let host = TestHost()
        let link = rig.connect(host: host)
        let source = try rig.makeFile(bytes: 4096)
        let real = try PreparedItem.prepare(.file(source, kind: .document, uti: "public.data", name: "x.bin"))
        let lie = PreparedItem(id: real.id, kind: real.kind, name: real.name, uti: real.uti, size: real.size, sha256: String(repeating: "f", count: 64), fileURL: source, link: nil)
        let initiator = rig.initiator(link.phone)
        try await initiator.openSession(expected: rig.macPeer)
        await #expect(throws: FlickError.hashMismatch) {
            try await initiator.transfer(lie, landing: .center, velocity: .zero) { _ in }
        }
        await link.responder.value
        #expect(await host.receivedItems.isEmpty)
        let saved = (try? FileManager.default.contentsOfDirectory(atPath: rig.storage.folder.path)) ?? []
        #expect(saved.isEmpty)
    }

    @Test func oversizeOfferIsRefused() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        try rig.prePair()
        let host = TestHost(maxBytes: 1000)
        let link = rig.connect(host: host)
        let item = try PreparedItem.prepare(.file(try rig.makeFile(bytes: 2000), kind: .document, uti: "public.data", name: "big.bin"))
        let initiator = rig.initiator(link.phone)
        try await initiator.openSession(expected: rig.macPeer)
        await #expect(throws: FlickError.tooLarge(limit: 1000)) {
            try await initiator.transfer(item, landing: .center, velocity: .zero) { _ in }
        }
    }

    @Test func declinedOfferIsReported() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        try rig.prePair()
        let host = TestHost(autoAccept: false, offerAnswer: false)
        let link = rig.connect(host: host)
        let item = try PreparedItem.prepare(.link(URL(string: "https://example.com")!))
        let initiator = rig.initiator(link.phone)
        try await initiator.openSession(expected: rig.macPeer)
        await #expect(throws: FlickError.declined) {
            try await initiator.transfer(item, landing: .center, velocity: .zero) { _ in }
        }
        await link.responder.value
        #expect(await host.failures.contains(.declined))
    }

    @Test func interruptedTransferResumes() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        try rig.prePair()
        let size = ProtocolLimits.chunkSize * 6
        let source = try rig.makeFile(bytes: size)
        let item = try PreparedItem.prepare(.file(source, kind: .video, uti: "public.mpeg-4", name: "clip.mp4"))

        // First attempt: the link dies after the phone's 4th encrypted record (offer + 3 chunks).
        let host = TestHost()
        let first = rig.connect(host: host)
        first.raw.outgoingFilter = { [raw = first.raw] record, index in
            if index == 5 { raw.close(); return nil }
            return record
        }
        let initiator1 = rig.initiator(first.phone)
        try await initiator1.openSession(expected: rig.macPeer)
        await #expect(throws: FlickError.self) {
            try await initiator1.transfer(item, landing: .center, velocity: .zero) { _ in }
        }
        await first.responder.value
        let partial = rig.storage.partialURL(sha256: item.sha256, size: item.size)
        let partialSize = try #require(try FileManager.default.attributesOfItem(atPath: partial.path)[.size] as? Int64)
        #expect(partialSize > 0 && partialSize < Int64(size))

        // Second attempt picks up where the first stopped.
        let log = ProgressLog()
        let second = rig.connect(host: host)
        let initiator2 = rig.initiator(second.phone)
        try await initiator2.openSession(expected: rig.macPeer)
        try await initiator2.transfer(item, landing: .center, velocity: .zero, progress: log.add)
        second.phone.close()
        await second.responder.value

        let firstSending = try #require(log.all.first { $0.phase == .sending })
        #expect(firstSending.sentBytes == partialSize)
        let saved = try #require(await host.receivedItems.first?.fileURL)
        #expect(try FileDigest.sha256(of: saved).hex == item.sha256)
    }

    @Test func tamperedRecordMidTransferKillsTheConnection() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        try rig.prePair()
        let host = TestHost()
        let link = rig.connect(host: host)
        link.raw.outgoingFilter = { record, index in
            guard index == 3 else { return record } // a chunk record
            var tampered = record
            tampered[tampered.startIndex + 10] ^= 0xFF
            return tampered
        }
        let item = try PreparedItem.prepare(.file(try rig.makeFile(bytes: ProtocolLimits.chunkSize * 3), kind: .document, uti: "public.data", name: "t.bin"))
        let initiator = rig.initiator(link.phone)
        try await initiator.openSession(expected: rig.macPeer)
        await #expect(throws: FlickError.self) {
            try await initiator.transfer(item, landing: .center, velocity: .zero) { _ in }
        }
        await link.responder.value
        #expect(await host.receivedItems.isEmpty)
    }

    @Test func replayedRecordIsRejected() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        try rig.prePair()
        let host = TestHost()
        let link = rig.connect(host: host)
        let replay = ReplayBox()
        link.raw.outgoingFilter = { record, index in
            if index == 3 { replay.saved = record }      // first chunk
            if index == 4, let saved = replay.saved { return saved } // send it again instead of the second
            return record
        }
        let item = try PreparedItem.prepare(.file(try rig.makeFile(bytes: ProtocolLimits.chunkSize * 3), kind: .document, uti: "public.data", name: "r.bin"))
        let initiator = rig.initiator(link.phone)
        try await initiator.openSession(expected: rig.macPeer)
        await #expect(throws: FlickError.self) {
            try await initiator.transfer(item, landing: .center, velocity: .zero) { _ in }
        }
        await link.responder.value
        #expect(await host.receivedItems.isEmpty)
    }

    @Test func outOfOrderChunkIsRejected() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        try rig.prePair()
        let host = TestHost()
        let link = rig.connect(host: host)
        let initiator = rig.initiator(link.phone)
        try await initiator.openSession(expected: rig.macPeer)
        let source = try rig.makeFile(bytes: 1000)
        let item = try PreparedItem.prepare(.file(source, kind: .document, uti: "public.data", name: "o.bin"))
        try await link.phone.send(Message(.offer, item.offer(landing: .center, velocity: .zero)))
        _ = try await link.phone.expect(.accept)
        try await link.phone.send(Message(.chunk, ChunkHeader(id: item.id, offset: 500), payload: Data(repeating: 1, count: 10)))
        await link.responder.value
        #expect(await host.receivedItems.isEmpty)
    }

    @Test func garbageBeforeHandshakeIsDropped() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        let host = TestHost()
        let link = rig.connect(host: host)
        link.macRaw.injectIncoming(Data([0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x01]))
        await link.responder.value
        #expect(await host.events.isEmpty)
    }

    @Test func silentPeerTimesOut() async throws {
        let (a, _) = InMemoryRecordChannel.pair()
        let channel = MessageChannel(a)
        await #expect(throws: FlickError.timedOut) { _ = try await channel.receive(timeout: .milliseconds(100)) }
    }
}

final class ReplayBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Data?
    var saved: Data? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

@Suite("Network loopback")
struct LoopbackTests {
    /// Real NWListener + NWConnection with the framer, over localhost.
    @Test(.timeLimit(.minutes(1)))
    func framedRecordsSurviveTheRealStack() async throws {
        let listener = try NWListenerBox()
        let port = try await listener.ready()
        let client = try await NetworkRecordChannel.connect(to: .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!))
        let server = try await listener.nextChannel()

        let big = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0) })
        try await client.send(Data("hello".utf8))
        try await client.send(big)
        #expect(try await server.receive() == Data("hello".utf8))
        #expect(try await server.receive() == big)
        try await server.send(Data("back".utf8))
        #expect(try await client.receive() == Data("back".utf8))
        client.close()
        await #expect(throws: FlickError.self) { _ = try await server.receive() }
        listener.cancel()
    }
}

final class NWListenerBox: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.listener")
    private let lock = NSLock()
    private var pending: [NWConnection] = []
    private var waiters: [CheckedContinuation<NWConnection, Never>] = []

    init() throws {
        let parameters = FlickNetwork.parameters()
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.add(connection) }
    }

    func ready() async throws -> UInt16 {
        let once = ResumeOnce()
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: once.run { continuation.resume(returning: listener.port?.rawValue ?? 0) }
                case .failed(let error): once.run { continuation.resume(throwing: error) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func nextChannel() async throws -> NetworkRecordChannel {
        let connection = await withCheckedContinuation { continuation in
            lock.lock()
            if !pending.isEmpty {
                let c = pending.removeFirst()
                lock.unlock()
                continuation.resume(returning: c)
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
        let channel = NetworkRecordChannel(connection: connection)
        try await channel.start()
        return channel
    }

    func cancel() { listener.cancel() }

    private func add(_ connection: NWConnection) {
        lock.lock()
        if waiters.isEmpty {
            pending.append(connection)
            lock.unlock()
        } else {
            let w = waiters.removeFirst()
            lock.unlock()
            w.resume(returning: connection)
        }
    }
}
