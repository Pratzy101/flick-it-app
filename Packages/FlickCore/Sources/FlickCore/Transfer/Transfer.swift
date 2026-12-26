import CryptoKit
import Foundation

/// Streaming SHA-256 over files. Never reads a whole file into memory.
enum FileDigest {
    static let readSize = 1024 * 1024

    /// Digest and byte size of a whole file.
    static func sha256(of url: URL) throws -> (hex: String, size: Int64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var size: Int64 = 0
        while true {
            let chunk: Data? = try autoreleasepool { try handle.read(upToCount: readSize) }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
            size += Int64(chunk.count)
        }
        return (Hex.encode(hasher.finalize()), size)
    }

    /// Hasher state after the first `length` bytes of a file (used to resume).
    static func hasher(prefixOf url: URL, length: Int64) throws -> SHA256 {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var remaining = length
        while remaining > 0 {
            let want = Int(min(Int64(readSize), remaining))
            let chunk: Data? = try autoreleasepool { try handle.read(upToCount: want) }
            guard let chunk, !chunk.isEmpty else { throw FlickError.fileError("partial file is shorter than expected") }
            hasher.update(data: chunk)
            remaining -= Int64(chunk.count)
        }
        return hasher
    }
}

/// An item ready to send: digest and size computed up front.
struct PreparedItem: Sendable {
    let id: UUID
    let kind: ItemKind
    let name: String
    let uti: String
    let size: Int64
    let sha256: String
    let fileURL: URL?
    let link: URL?

    static func prepare(_ item: OutgoingItem) throws -> PreparedItem {
        switch item {
        case .link(let url):
            guard let valid = LinkPolicy.validate(url.absoluteString) else { throw FlickError.unsupportedLink }
            return PreparedItem(
                id: UUID(), kind: .link, name: valid.host() ?? "Link", uti: "public.url",
                size: 0, sha256: Hex.encode(SHA256.hash(data: Data())), fileURL: nil, link: valid
            )
        case .file(let url, let kind, let uti, let name):
            guard kind != .link else { throw FlickError.badOffer("a file can't be sent as a link") }
            let (hex, size) = try FileDigest.sha256(of: url)
            return PreparedItem(
                id: UUID(), kind: kind, name: name, uti: uti, size: size, sha256: hex, fileURL: url, link: nil
            )
        }
    }

    func offer(landing: NormalizedPoint, velocity: Vector2) -> OfferHeader {
        OfferHeader(
            id: id, kind: kind, name: String(name.prefix(255)), uti: String(uti.prefix(128)),
            size: size, sha256: sha256, landing: landing.clamped, velocity: velocity.sanitized(),
            url: link?.absoluteString
        )
    }
}

/// An offer that passed every check. Only this type reaches storage or the UI.
struct ValidatedOffer: Sendable {
    let id: UUID
    let kind: ItemKind
    let name: String
    let uti: String
    let size: Int64
    let sha256: String
    let landing: NormalizedPoint
    let velocity: Vector2
    let link: URL?

    /// Validates an untrusted offer header against the receiver's limits.
    static func validate(_ header: OfferHeader, maxBytes: Int64) throws -> ValidatedOffer {
        guard header.size >= 0 else { throw FlickError.badOffer("negative size") }
        guard Hex.isSHA256(header.sha256) else { throw FlickError.badOffer("bad digest") }
        guard header.uti.utf8.count <= 128,
              header.uti.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-" }) else {
            throw FlickError.badOffer("bad type identifier")
        }
        guard header.name.utf8.count <= 1024 else { throw FlickError.badOffer("name too long") }
        guard header.landing.x.isFinite, header.landing.y.isFinite else { throw FlickError.badOffer("bad landing point") }

        var link: URL?
        var name: String
        if header.kind == .link {
            guard header.size == 0, let raw = header.url, let url = LinkPolicy.validate(raw) else {
                throw FlickError.unsupportedLink
            }
            link = url
            name = url.host() ?? "Link"
        } else {
            guard header.url == nil else { throw FlickError.badOffer("file offers can't carry a link") }
            guard header.size <= maxBytes else { throw FlickError.tooLarge(limit: maxBytes) }
            name = FilenameSanitizer.sanitize(header.name, fallbackExtension: nil)
            // Text is always stored as .txt, whatever name the sender proposes, so it opens as text
            // and never as something executable.
            if header.kind == .text, URL(filePath: name).pathExtension.lowercased() != "txt" {
                name = FilenameSanitizer.sanitize(URL(filePath: name).deletingPathExtension().lastPathComponent + ".txt")
            }
        }
        name = String(name.prefix(200))

        return ValidatedOffer(
            id: header.id, kind: header.kind, name: name, uti: header.uti, size: header.size,
            sha256: header.sha256, landing: header.landing.clamped, velocity: header.velocity.sanitized(), link: link
        )
    }
}

/// Where received files go. The partials folder holds resumable downloads named by digest.
public struct ReceivedStorage: Sendable {
    public let folder: URL
    public let partials: URL

    public init(folder: URL, partials: URL) {
        self.folder = folder
        self.partials = partials
    }

    func partialURL(sha256: String, size: Int64) -> URL {
        partials.appending(path: "\(sha256)-\(size).part", directoryHint: .notDirectory)
    }

    func availableCapacity() -> Int64? {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    /// Moves a verified partial into the received folder under a unique sanitized name,
    /// and marks it quarantined on macOS.
    func finalize(partial: URL, name: String) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let safe = FilenameSanitizer.sanitize(name)
        for _ in 0..<5 {
            let unique = FilenameSanitizer.uniqueName(safe) { candidate in
                fm.fileExists(atPath: folder.appending(path: candidate).path)
            }
            let destination = folder.appending(path: unique, directoryHint: .notDirectory)
            do {
                try fm.moveItem(at: partial, to: destination)
                Self.markQuarantined(destination)
                return destination
            } catch CocoaError.fileWriteFileExists {
                continue // lost a race for the name; pick another
            } catch {
                throw FlickError.fileError("couldn't save the file")
            }
        }
        throw FlickError.fileError("couldn't pick a file name")
    }

    /// Deletes partials older than `age`.
    func removeStalePartials(olderThan age: TimeInterval = 2 * 24 * 3600) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: partials, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = Date().addingTimeInterval(-age)
        for file in files where file.pathExtension == "part" {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if modified < cutoff { try? fm.removeItem(at: file) }
        }
    }

    static func markQuarantined(_ url: URL) {
        #if os(macOS)
        var values = URLResourceValues()
        values.quarantineProperties = [
            "LSQuarantineAgentName": "Flick-it",
            "LSQuarantineType": "LSQuarantineTypeOtherDownload",
        ]
        var target = url
        try? target.setResourceValues(values)
        #endif
    }
}

/// A file being received. Appends in order and hashes as it goes; resumes from an existing partial.
final class IncomingFile {
    let url: URL
    let expectedSize: Int64
    let expectedDigest: String
    private(set) var written: Int64
    private var hasher: SHA256
    private let handle: FileHandle

    init(url: URL, expectedSize: Int64, expectedDigest: String) throws {
        self.url = url
        self.expectedSize = expectedSize
        self.expectedDigest = expectedDigest
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        var existing: Int64 = 0
        if let attributes = try? fm.attributesOfItem(atPath: url.path), let size = attributes[.size] as? Int64 {
            existing = size
        }
        if existing > expectedSize {
            try? fm.removeItem(at: url)
            existing = 0
        }
        if !fm.fileExists(atPath: url.path) {
            guard fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw FlickError.fileError("couldn't create the file")
            }
        }
        hasher = existing > 0 ? try FileDigest.hasher(prefixOf: url, length: existing) : SHA256()
        written = existing
        handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(existing))
        try handle.seekToEnd()
    }

    deinit {
        try? handle.close()
    }

    /// Appends a chunk that must start exactly at the current end and stay within the size.
    func append(_ data: Data, at offset: Int64) throws {
        guard offset == written else { throw FlickError.protocolViolation("chunk out of order") }
        guard !data.isEmpty else { throw FlickError.protocolViolation("empty chunk") }
        guard written + Int64(data.count) <= expectedSize else { throw FlickError.protocolViolation("more data than offered") }
        do {
            try handle.write(contentsOf: data)
        } catch {
            throw FlickError.fileError("couldn't write to disk")
        }
        hasher.update(data: data)
        written += Int64(data.count)
    }

    /// Closes the file and checks length and digest.
    func verify() throws -> Bool {
        try handle.synchronize()
        try handle.close()
        guard written == expectedSize else { return false }
        return Hex.encode(hasher.finalize()) == expectedDigest
    }

    func discard() {
        try? handle.close()
        try? FileManager.default.removeItem(at: url)
    }
}
