import Foundation
import Network
import Testing
@testable import FlickCore

/// Hands out in-memory links to a test Mac and remembers which route each attempt was asked to
/// avoid. The first link dies partway through the second item, like a weak Wi-Fi network.
final class FlakyLinks: @unchecked Sendable {
    private let lock = NSLock()
    private let rig: Rig
    private let host: TestHost
    private let dropAtRecord: Int
    private var avoided: [SendRoute?] = []

    init(rig: Rig, host: TestHost, dropAtRecord: Int) {
        self.rig = rig
        self.host = host
        self.dropAtRecord = dropAtRecord
    }

    var avoidedRoutes: [SendRoute?] { lock.withLock { avoided } }

    func open(avoiding: SendRoute?) -> (channel: any RecordChannel, route: SendRoute) {
        let attempt = lock.withLock {
            avoided.append(avoiding)
            return avoided.count
        }
        let link = rig.connect(host: host)
        guard attempt == 1 else { return (link.raw, .wifi) }
        let drop = dropAtRecord
        link.raw.outgoingFilter = { [raw = link.raw] record, index in
            if index == drop {
                raw.close()
                return nil
            }
            return record
        }
        return (link.raw, .direct)
    }
}

@Suite("Resilience: dropped connections, routes and shared aim settings")
struct ResilienceTests {
    @Test(.timeLimit(.minutes(1)))
    func aDroppedConnectionResumesTheBatchOnTheOtherRoute() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        try rig.prePair()
        let host = TestHost()
        // Four records per item: 3 full chunks and a short one. Phone records on the first link:
        // 0 hello, 1 offer, 2-5 chunks, 6 complete (item 1 lands), 7 offer, 8 chunk, 9 chunk: dropped.
        let files = try (1...3).map { try rig.makeFile(bytes: ProtocolLimits.chunkSize * 3 + $0, name: "IMG_\($0).JPG") }
        let links = FlakyLinks(rig: rig, host: host, dropAtRecord: 9)
        let sender = FlickSender(identity: InMemoryIdentityStore(key: rig.phoneKey), trust: rig.phoneTrust, deviceName: "Test Phone") { _, avoiding in
            links.open(avoiding: avoiding)
        }
        let mac = DiscoveredMac(name: "Test Mac", fingerprint: rig.macPeer.fingerprint, endpoint: .hostPort(host: "127.0.0.1", port: 9))
        let items = files.map { OutgoingItem.file($0, kind: .photo, uti: "public.jpeg", name: $0.lastPathComponent) }

        let report = try await sender.send(items, to: mac, landing: .center, velocity: .zero) { _ in }

        #expect(report.attempts == 2)
        #expect(report.route == .wifi)
        #expect(links.avoidedRoutes == [nil, .direct])
        var received: [ReceivedItem] = []
        for _ in 0..<40 {
            received = await host.receivedItems
            if received.count >= 3 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        // Every item exactly once: the one that landed before the drop isn't sent again.
        #expect(received.count == 3)
        #expect(Set(received.map(\.name)) == Set(files.map(\.lastPathComponent)))
        for item in received {
            let source = try #require(files.first { $0.lastPathComponent == item.name })
            #expect(try FileDigest.sha256(of: try #require(item.fileURL)).hex == FileDigest.sha256(of: source).hex)
        }
    }

    @Test func refusalsAreNotRetried() {
        #expect(FlickSender.isWorthRetrying(FlickError.connectionClosed))
        #expect(FlickSender.isWorthRetrying(FlickError.connectionFailed("53 – Software caused connection abort")))
        #expect(FlickSender.isWorthRetrying(FlickError.timedOut))
        #expect(!FlickSender.isWorthRetrying(FlickError.notPaired))
        #expect(!FlickSender.isWorthRetrying(FlickError.declined))
        #expect(!FlickSender.isWorthRetrying(FlickError.hashMismatch))
        #expect(!FlickSender.isWorthRetrying(FlickError.remote(code: "noSpace", message: "full")))
    }

    @Test(.timeLimit(.minutes(1)))
    func aNewConnectionFromTheSamePhoneTakesOverAStaleOne() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "flickit-takeover-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = ReceivedStorage(folder: root.appending(path: "Received"), partials: root.appending(path: "Partials"))
        let macKey = PrivateKey()
        let phoneKey = PrivateKey()
        let macPeer = TrustedPeer(name: "Mac", publicKey: macKey.publicKey.rawRepresentation)
        let macTrust = InMemoryTrustStore([TrustedPeer(name: "Phone", publicKey: phoneKey.publicKey.rawRepresentation)])
        let receiver = FlickReceiver(
            identity: InMemoryIdentityStore(key: macKey), trust: macTrust,
            settings: ReceiverSettings(autoAccept: true, maxItemBytes: 1 << 30, deviceName: "Mac"),
            storage: storage, advertises: false
        )
        let user = MacUser()
        let events = receiver.events
        let pump = Task { for await event in events { await user.record(event, receiver: receiver) } }
        defer { pump.cancel() }
        try await receiver.start()
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try await user.waitForPort())!)

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "clip.mov")
        try Data((0..<4_000_000).map { UInt8(truncatingIfNeeded: $0 &* 7) }).write(to: file)
        let item = try PreparedItem.prepare(.file(file, kind: .video, uti: "com.apple.quicktime-movie", name: "clip.mov"))

        // First connection: sends about 1 MB, then goes silent without closing, like a route that
        // died. The Mac's side of it still holds the partial file.
        let first = MessageChannel(try await NetworkRecordChannel.connect(to: endpoint))
        defer { first.close() }
        let stalled = Task {
            let initiator = Initiator(channel: first, identity: phoneKey, deviceName: "Phone")
            try await initiator.openSession(expected: macPeer)
            try await initiator.transfer(item, landing: .center, velocity: .zero) { progress in
                if progress.sentBytes >= 1_000_000 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        _ = await stalled.result
        try await Task.sleep(for: .milliseconds(300))

        // Second connection from the same phone: takes over and resumes instead of "busy".
        let second = MessageChannel(try await NetworkRecordChannel.connect(to: endpoint))
        defer { second.close() }
        let initiator = Initiator(channel: second, identity: phoneKey, deviceName: "Phone")
        try await initiator.openSession(expected: macPeer)
        let log = ProgressLog()
        try await initiator.transfer(item, landing: .center, velocity: .zero, progress: log.add)

        let resumedAt = try #require(log.all.first { $0.phase == .sending }).sentBytes
        #expect(resumedAt > 0)
        let saved = try #require(try await user.waitForItems(1).first?.fileURL)
        #expect(try FileDigest.sha256(of: saved).hex == item.sha256)
        await receiver.stop()
    }

    @Test func aimPreferencesRoundTripThroughTheSharedItem() {
        let store = SharedAimStore(item: WorkingKeychain())
        #expect(store.load() == nil)
        let preferences = AimPreferences(
            calibration: AimCalibration(reference: Attitude(yaw: 0.2, pitch: 0.7)), sensitivity: 1.4, motionFlick: false
        )
        store.save(preferences)
        #expect(store.load() == preferences)
    }

    @Test func storedAimPreferencesAreSanitized() {
        let keychain = WorkingKeychain()
        let store = SharedAimStore(item: keychain)
        store.save(AimPreferences(calibration: AimCalibration(reference: Attitude(yaw: .nan, pitch: 0)), sensitivity: 9, motionFlick: true))
        let loaded = store.load()
        #expect(loaded?.calibration == nil)
        #expect(loaded?.sensitivity == 2)
        // Garbage or an oversized item reads as nothing rather than crashing.
        try? keychain.write(Data(repeating: 0x7B, count: 10))
        #expect(store.load() == nil)
        try? keychain.write(Data(repeating: 0x20, count: SharedAimStore.maxBytes + 1))
        #expect(store.load() == nil)
    }

    @Test func aimPreferencesWithoutAKeychainAreANoOp() {
        let store = SharedAimStore(item: EntitlementlessKeychain())
        store.save(AimPreferences(calibration: nil, sensitivity: 1, motionFlick: true))
        #expect(store.load() == nil)
    }

    @Test func withoutADirectSightingOnlyWiFiIsTried() {
        let mac = DiscoveredMac(name: "Mac", fingerprint: nil, endpoint: .hostPort(host: "127.0.0.1", port: 9))
        #expect(mac.directInterface == nil)
        #expect(RouteRacer.plan(for: mac, avoiding: nil) == [.wifi])
        // With only one route, a failure retries the same one rather than nothing.
        #expect(RouteRacer.plan(for: mac, avoiding: .wifi) == [.wifi])
    }

    @Test func sightingsOfOneMacMerge() {
        let plain = DiscoveredMac(name: "MBA", fingerprint: nil, endpoint: .hostPort(host: "127.0.0.1", port: 9))
        let withPrint = DiscoveredMac(name: "MBA", fingerprint: "00112233aabbccdd", endpoint: .hostPort(host: "127.0.0.1", port: 9))
        #expect(plain.merged(with: withPrint).fingerprint == "00112233aabbccdd")
        #expect(withPrint.merged(with: plain).fingerprint == "00112233aabbccdd")
    }

    @Test func timingSummaryNamesEachPhase() {
        var timing = TransferTiming(kind: .photo, size: 3_000_000)
        timing.capacityChecked()
        timing.accepted(resumingAt: 1_000_000)
        timing.received(upTo: 3_000_000)
        timing.dataComplete()
        let summary = timing.summary(at: .now)
        for part in ["3000000 B", "resumed at 1000000 B", "space check", "first data", "2000000 B in", "MB/s", "verify and save", "total"] {
            #expect(summary.contains(part), "missing \(part) in: \(summary)")
        }
    }
}

@Suite("Bundle naming")
struct BundleNamingTests {
    @Test func withoutAPrefixInTheBundleTheDefaultIsUsed() {
        // The test runner's bundle has no FlickitBundlePrefix key.
        #expect(FlickBundle.prefix() == FlickBundle.defaultPrefix)
        #expect(FlickBundle.service("ios.identity") == "com.example.flickit.ios.identity")
        #expect(FlickBundle.logSubsystem == "flickit")
    }
}
