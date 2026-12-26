import Foundation
import FlickCore

/// One card on the desk. Owned by the Manager; the desk UI renders it.
struct DeskItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let kind: ItemKind
    /// Display title: file name, or the link's host.
    let title: String
    /// Received file, or nil for links.
    let fileURL: URL?
    /// Validated http(s) link, or nil for files.
    let link: URL?
    /// Where it should land, normalized, origin top-left.
    let landing: NormalizedPoint
    /// Flick velocity in screen-heights per second, y down (upward flick has negative dy).
    let velocity: Vector2
    let peerName: String
    /// The start of a text item, shown on its card. Nil for other kinds.
    let textExcerpt: String?

    init(_ item: ReceivedItem) {
        id = item.id
        kind = item.kind
        title = item.name
        fileURL = item.fileURL
        link = item.link
        landing = item.landing
        velocity = item.velocity
        peerName = item.peerName
        textExcerpt = item.kind == .text ? item.fileURL.flatMap(Self.excerpt(of:)) : nil
    }

    /// First few hundred characters of a received text file. Reads at most 2 KB.
    static func excerpt(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 2048), !data.isEmpty else { return nil }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return String(text.prefix(400))
    }

    init(id: UUID = UUID(), kind: ItemKind, title: String, fileURL: URL?, link: URL?, landing: NormalizedPoint, velocity: Vector2, peerName: String) {
        self.id = id
        self.kind = kind
        self.title = title
        self.fileURL = fileURL
        self.link = link
        self.landing = landing
        self.velocity = velocity
        self.peerName = peerName
        self.textExcerpt = nil
    }
}
