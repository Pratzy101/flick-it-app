import CryptoKit
import Foundation
import Testing
@testable import FlickCore

@Suite("Batches and text")
struct BatchAndTextTests {
    @Test func textIsAlwaysSavedAsTxt() throws {
        let header = OfferHeader(id: UUID(), kind: .text, name: "notes.command", uti: "public.plain-text", size: 5,
                                 sha256: String(repeating: "a", count: 64), landing: .center, velocity: .zero, url: nil)
        #expect(try ValidatedOffer.validate(header, maxBytes: 100).name == "notes.txt")
        var plain = header
        plain.name = "Shared text"
        #expect(try ValidatedOffer.validate(plain, maxBytes: 100).name == "Shared text.txt")
    }

    @Test func fannedLandingStaysOnScreenAndSpreads() {
        let corner = NormalizedPoint(x: 0.99, y: 0.99)
        for i in 0..<30 {
            let p = FlickSender.fanned(corner, index: i)
            #expect((0...1).contains(p.x) && (0...1).contains(p.y))
        }
        let centre = NormalizedPoint.center
        #expect(FlickSender.fanned(centre, index: 0) == centre)
        #expect(FlickSender.fanned(centre, index: 1) != centre)
        #expect(FlickSender.fanned(centre, index: 1) != FlickSender.fanned(centre, index: 2))
    }

    /// Several items over one session, as one flick of a multi-selection does.
    @Test func severalItemsArriveOverOneConnection() async throws {
        let rig = try Rig(); defer { rig.cleanUp() }
        try rig.prePair()
        let host = TestHost()
        let link = rig.connect(host: host)
        let initiator = rig.initiator(link.phone)
        try await initiator.openSession(expected: rig.macPeer)

        let textURL = rig.root.appending(path: "Shared text.txt")
        try Data("Hello from the share sheet".utf8).write(to: textURL)
        let items = [
            try PreparedItem.prepare(.file(try rig.makeFile(bytes: 300_000, name: "a.jpg"), kind: .photo, uti: "public.jpeg", name: "a.jpg")),
            try PreparedItem.prepare(.file(textURL, kind: .text, uti: "public.plain-text", name: "Shared text.txt")),
            try PreparedItem.prepare(.link(URL(string: "https://example.com/x")!)),
        ]
        for (i, item) in items.enumerated() {
            try await initiator.transfer(item, landing: FlickSender.fanned(.center, index: i), velocity: .zero) { _ in }
        }
        link.phone.close()
        await link.responder.value

        let received = await host.receivedItems
        #expect(received.count == 3)
        #expect(received.map(\.kind) == [.photo, .text, .link])
        let text = try #require(received.first { $0.kind == .text }?.fileURL)
        #expect(try String(contentsOf: text, encoding: .utf8) == "Hello from the share sheet")
        #expect(Set(received.map(\.landing)).count == 3)
    }
}
