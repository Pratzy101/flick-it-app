import CryptoKit
import Foundation
import Network
import Testing
@testable import FlickCore

/// Collects receiver events and plays the Mac user: confirms pairing codes when asked.
actor MacUser {
    private(set) var events: [ReceiverEvent] = []
    private(set) var port: UInt16?
    private(set) var codes: [String] = []

    func record(_ event: ReceiverEvent, receiver: FlickReceiver) async {
        events.append(event)
        switch event {
        case .listening(let port): self.port = port
        case .pairingRequested(let request):
            codes.append(request.code)
            await receiver.confirmPairing(request.id, matches: true)
        default: break
        }
    }

    var received: [ReceivedItem] {
        events.compactMap { if case .itemReceived(let item) = $0 { item } else { nil } }
    }

    func waitForPort() async throws -> UInt16 {
        for _ in 0..<100 {
            if let port { return port }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw FlickError.timedOut
    }

    func waitForItems(_ count: Int) async throws -> [ReceivedItem] {
        for _ in 0..<200 {
            if received.count >= count { return received }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw FlickError.timedOut
    }
}

@Suite("Integration: FlickSender to FlickReceiver over the real network stack")
struct IntegrationTests {
    @Test(.timeLimit(.minutes(1)))
    func pairThenSendAFileAndALink() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "flickit-int-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = ReceivedStorage(folder: root.appending(path: "Received"), partials: root.appending(path: "Partials"))
        let macIdentity = InMemoryIdentityStore()
        let macTrust = InMemoryTrustStore()
        let phoneTrust = InMemoryTrustStore()

        let receiver = FlickReceiver(
            identity: macIdentity, trust: macTrust,
            settings: ReceiverSettings(autoAccept: true, maxItemBytes: 1 << 30, deviceName: "Integration Mac"),
            storage: storage, advertises: false
        )
        let user = MacUser()
        let events = receiver.events
        let pump = Task {
            for await event in events { await user.record(event, receiver: receiver) }
        }
        defer { pump.cancel() }

        try await receiver.start()
        let port = try await user.waitForPort()
        let fingerprint = Fingerprint.of(try macIdentity.loadOrCreate().publicKey.rawRepresentation)
        let mac = DiscoveredMac(name: "Integration Mac", fingerprint: fingerprint,
                                endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        let sender = FlickSender(identity: InMemoryIdentityStore(), trust: phoneTrust, deviceName: "Integration Phone")

        // Sending before pairing is refused.
        let link = OutgoingItem.link(URL(string: "https://example.com/a")!)
        await #expect(throws: FlickError.notPaired) {
            try await sender.send(link, to: mac, landing: .center, velocity: .zero) { _ in }
        }

        // Pair (the Mac user confirms in MacUser).
        await receiver.armPairing(for: .seconds(30))
        let session = try await sender.beginPairing(with: mac)
        let peer = try await session.confirm(matches: true)
        #expect(peer.fingerprint == fingerprint)
        #expect(await user.codes == [session.code])
        #expect(try macTrust.peers().count == 1)

        // A 3 MB file, then a link.
        let file = root.appending(path: "IMG_1234.JPG")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 13) }).write(to: file)
        try await sender.send(.file(file, kind: .photo, uti: "public.jpeg", name: "IMG_1234.JPG"), to: mac,
                              landing: NormalizedPoint(x: 0.3, y: 0.2), velocity: Vector2(dx: 0, dy: -2)) { _ in }
        try await sender.send(link, to: mac, landing: .center, velocity: .zero) { _ in }

        let items = try await user.waitForItems(2)
        let photo = try #require(items.first { $0.kind == .photo })
        #expect(try FileDigest.sha256(of: try #require(photo.fileURL)).hex == FileDigest.sha256(of: file).hex)
        #expect(photo.landing == NormalizedPoint(x: 0.3, y: 0.2))
        #expect(items.contains { $0.link?.absoluteString == "https://example.com/a" })

        await receiver.stop()
    }
}
