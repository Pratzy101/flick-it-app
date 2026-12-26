import AVFoundation
import FlickCore
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// An item ready for the flick screen: what to send, how to show it, and the temporary folder
/// that holds its file copy (nil for links).
struct StagedItem: Identifiable, Hashable, Sendable {
    let id: UUID
    let item: OutgoingItem
    let preview: FlickPreview
    let folder: URL?

    init(item: OutgoingItem, preview: FlickPreview, folder: URL?) {
        self.id = UUID()
        self.item = item
        self.preview = preview
        self.folder = folder
    }

    static func == (lhs: StagedItem, rhs: StagedItem) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    /// Deletes the temporary copy. Call only when nothing is sending it any more.
    func discardFiles() {
        if let folder { OutgoingFiles.remove(folder) }
    }
}

enum ItemLoaderError: LocalizedError {
    case unsupported
    case folder
    case noFile
    case badLink

    var errorDescription: String? {
        switch self {
        case .unsupported: "Flick-it can't send this kind of item."
        case .folder: "Folders and packages can't be sent. Pick a single file."
        case .noFile: "The item couldn't be read."
        case .badLink: "Only http and https links can be sent."
        }
    }
}

// MARK: - Temporary copies

/// Outgoing files live in `tmp/Outgoing/<uuid>/<name>` until they're sent. Files are copied or
/// moved, never read into memory: videos can be several GB.
enum OutgoingFiles {
    struct Stored: Sendable {
        let file: URL
        let folder: URL
        let name: String
    }

    static var root: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Outgoing", isDirectory: true)
    }

    static func copyIn(_ source: URL, name: String) throws -> Stored {
        let folder = try makeFolder()
        let safe = safeFileName(name)
        let destination = folder.appendingPathComponent(safe, isDirectory: false)
        do {
            try FileManager.default.copyItem(at: source, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return Stored(file: destination, folder: folder, name: safe)
    }

    /// Moves a file we already own (e.g. a document picker copy). Falls back to copying.
    static func moveIn(_ source: URL, name: String) throws -> Stored {
        let folder = try makeFolder()
        let safe = safeFileName(name)
        let destination = folder.appendingPathComponent(safe, isDirectory: false)
        do {
            try FileManager.default.moveItem(at: source, to: destination)
        } catch {
            do {
                try FileManager.default.copyItem(at: source, to: destination)
            } catch {
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
        }
        return Stored(file: destination, folder: folder, name: safe)
    }

    /// Writes new data (for example shared text) into a fresh outgoing folder.
    static func write(_ data: Data, name: String) throws -> Stored {
        let folder = try makeFolder()
        let safe = safeFileName(name)
        let destination = folder.appendingPathComponent(safe, isDirectory: false)
        do {
            try data.write(to: destination, options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return Stored(file: destination, folder: folder, name: safe)
    }

    /// Deletes one item's folder. Ignores anything outside `root`.
    static func remove(_ folder: URL) {
        let rootPath = root.standardizedFileURL.path + "/"
        guard folder.standardizedFileURL.path.hasPrefix(rootPath) else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Deletes every leftover copy. Call at launch, before anything is being sent.
    static func removeAll() {
        try? FileManager.default.removeItem(at: root)
    }

    /// A name that is a valid single path component. The Mac sanitizes again on arrival.
    static func safeFileName(_ name: String, fallback: String = "Item") -> String {
        var cleaned = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        if cleaned.count > 200 {
            let ext = (cleaned as NSString).pathExtension
            let base = (cleaned as NSString).deletingPathExtension
            let keep = max(1, 200 - ext.count - 1)
            cleaned = String(base.prefix(keep)) + (ext.isEmpty ? "" : "." + ext)
        }
        return cleaned.isEmpty ? fallback : cleaned
    }

    private static func makeFolder() throws -> URL {
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}

// MARK: - Links

enum LinkValidator {
    /// Parses typed text. Adds https:// when no scheme is given.
    static func parse(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }
        let candidate = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: candidate) else { return nil }
        return validated(url)
    }

    /// The URL if it is http or https with a host, otherwise nil.
    static func validated(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        guard let host = url.host(percentEncoded: false), !host.isEmpty else { return nil }
        return url
    }
}

// MARK: - Loading

/// Turns picked or shared items into `StagedItem`s. Shared with the Share Extension.
enum ItemLoader {
    static func prepareLink(_ url: URL) -> StagedItem {
        let host = url.host(percentEncoded: false) ?? url.absoluteString
        let preview = FlickPreview(thumbnail: nil, title: host, subtitle: url.absoluteString, kind: .link)
        return StagedItem(item: .link(url), preview: preview, folder: nil)
    }

    /// Everything in a share: every attachment, in order. Plain text that rides along with a link
    /// (Safari sends the page title that way) is dropped; text shared on its own becomes a text item.
    /// `fallbackText` is the share's own text when it has no attachments (some apps share text so).
    /// Stops at `maxBatch` items whatever the host sends; `leftOut` counts what was past it.
    @MainActor
    static func loadAll(from providers: [NSItemProvider], fallbackText: String?) async -> (items: [StagedItem], failed: Int, leftOut: Int) {
        let hasLink = providers.contains(where: isWebLink)
        var items: [StagedItem] = []
        var failed = 0
        var leftOut = 0
        for (index, provider) in providers.enumerated() {
            if items.count == maxBatch {
                leftOut = providers[index...].filter { !(hasLink && isSharedText($0)) }.count
                break
            }
            do {
                if isSharedText(provider) {
                    if hasLink { continue }
                    items.append(try await loadText(from: provider))
                } else {
                    let item = try await load(from: provider)
                    // Some apps attach the same link twice; one share of it is one send.
                    if case .link(let url) = item.item, let earlier = links(in: items).first(where: { $0.host() == url.host() && $0.path() == url.path() }) {
                        if earlier == url {
                            DebugLog.write("batch", "item \(index + 1) repeats an earlier link: skipped")
                            continue
                        }
                        // Kept: the difference may matter. Noted, without the link, to learn what apps send.
                        DebugLog.write("batch", "item \(index + 1) differs from an earlier link only after the path")
                    }
                    items.append(item)
                }
            } catch {
                DebugLog.write("batch", "item \(index + 1) failed, types \(provider.registeredTypeIdentifiers.joined(separator: " ")): \((error as NSError).domain) \((error as NSError).code)")
                failed += 1
            }
        }
        if providers.isEmpty, let fallbackText, let item = try? stageText(fallbackText) {
            items.append(item)
        }
        return (items, failed, leftOut)
    }

    private static func links(in items: [StagedItem]) -> [URL] {
        items.compactMap { if case .link(let url) = $0.item { url } else { nil } }
    }

    /// Most items one share sends. The Share Extension's activation rule asks for no more than
    /// this, but a host can still pass extra, so the loader holds the line too.
    static let maxBatch = 20

    static func isWebLink(_ provider: NSItemProvider) -> Bool {
        provider.hasItemConformingToTypeIdentifier(UTType.url.identifier)
            && !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
    }

    /// Text selected in an app, as opposed to a .txt file shared from Files (which has a name).
    static func isSharedText(_ provider: NSItemProvider) -> Bool {
        provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
            && mediaTypeIdentifier(in: provider) == nil
            && !isWebLink(provider)
            && !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            && provider.suggestedName == nil
    }

    /// Shared plain text, saved as a UTF-8 `.txt` file named after its first line.
    @MainActor
    static func loadText(from provider: NSItemProvider) async throws -> StagedItem {
        let text: String = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, any Error>) in
            _ = provider.loadObject(ofClass: NSString.self) { @Sendable object, error in
                if let string = object as? NSString {
                    continuation.resume(returning: string as String)
                } else {
                    continuation.resume(throwing: error ?? ItemLoaderError.noFile)
                }
            }
        }
        return try stageText(text)
    }

    static func stageText(_ text: String) throws -> StagedItem {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ItemLoaderError.noFile }
        let firstLine = trimmed.split(whereSeparator: \.isNewline).first.map(String.init) ?? "Text"
        let title = String(firstLine.prefix(40)).trimmingCharacters(in: .whitespaces)
        let stored = try OutgoingFiles.write(Data(trimmed.utf8), name: OutgoingFiles.safeFileName(title, fallback: "Text") + ".txt")
        let preview = FlickPreview(thumbnail: nil, title: title.isEmpty ? "Text" : title,
                                   subtitle: "Text · \(trimmed.count) characters", kind: .text)
        return StagedItem(
            item: .file(stored.file, kind: .text, uti: UTType.utf8PlainText.identifier, name: stored.name),
            preview: preview,
            folder: stored.folder
        )
    }

    /// Any share-sheet attachment: a photo or video, a web link, or a file.
    @MainActor
    static func load(from provider: NSItemProvider) async throws -> StagedItem {
        if mediaTypeIdentifier(in: provider) != nil {
            return try await loadMedia(from: provider)
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
           !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            return try await loadLink(from: provider)
        }
        return try await loadFile(from: provider)
    }

    /// The original photo or video file (the picker uses `.current`, so no transcoding).
    @MainActor
    static func loadMedia(from provider: NSItemProvider) async throws -> StagedItem {
        guard let typeID = mediaTypeIdentifier(in: provider) else { throw ItemLoaderError.unsupported }
        let isVideo = UTType(typeID)?.conforms(to: .movie) ?? false
        let kind: ItemKind = isVideo ? .video : .photo
        let stored = try await copyFileRepresentation(
            of: provider,
            typeID: typeID,
            suggestedName: provider.suggestedName,
            fallbackName: isVideo ? "Video" : "Photo",
            fallbackExtension: UTType(typeID)?.preferredFilenameExtension
        )
        return await Task.detached(priority: .userInitiated) {
            let thumbnail: UIImage?
            if isVideo {
                thumbnail = await ItemLoader.videoThumbnail(at: stored.file)
            } else {
                thumbnail = ItemLoader.imageThumbnail(at: stored.file)
            }
            let preview = FlickPreview(
                thumbnail: thumbnail,
                title: stored.name,
                subtitle: ItemLoader.subtitle(kind.displayName, size: ItemLoader.fileSize(at: stored.file)),
                kind: kind
            )
            return StagedItem(
                item: .file(stored.file, kind: kind, uti: typeID, name: stored.name),
                preview: preview,
                folder: stored.folder
            )
        }.value
    }

    /// A file picked with `UIDocumentPickerViewController(asCopy: true)`. The copy is ours, so it
    /// is moved into the outgoing folder.
    @MainActor
    static func loadDocument(at pickedURL: URL) async throws -> StagedItem {
        try await Task.detached(priority: .userInitiated) {
            let isDirectory = (try? pickedURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if isDirectory { throw ItemLoaderError.folder }
            let stored = try OutgoingFiles.moveIn(pickedURL, name: pickedURL.lastPathComponent)
            return ItemLoader.documentItem(stored)
        }.value
    }

    /// A shared file that is neither a photo nor a video.
    @MainActor
    static func loadFile(from provider: NSItemProvider) async throws -> StagedItem {
        let typeID = provider.registeredTypeIdentifiers.first { identifier in
            guard let type = UTType(identifier) else { return false }
            return type.conforms(to: .data) && !type.conforms(to: .directory)
        }
        guard let typeID else { throw ItemLoaderError.unsupported }
        let stored = try await copyFileRepresentation(
            of: provider,
            typeID: typeID,
            suggestedName: provider.suggestedName,
            fallbackName: "Document",
            fallbackExtension: UTType(typeID)?.preferredFilenameExtension
        )
        return await Task.detached(priority: .userInitiated) {
            ItemLoader.documentItem(stored)
        }.value
    }

    /// A shared web link (Safari's share sheet).
    @MainActor
    static func loadLink(from provider: NSItemProvider) async throws -> StagedItem {
        let url: URL = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, any Error>) in
            _ = provider.loadObject(ofClass: URL.self) { @Sendable url, error in
                if let url {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(throwing: error ?? ItemLoaderError.noFile)
                }
            }
        }
        guard let link = LinkValidator.validated(url) else { throw ItemLoaderError.badLink }
        return prepareLink(link)
    }

    // MARK: Helpers

    /// First registered type that is an image or a movie, in the provider's preference order.
    static func mediaTypeIdentifier(in provider: NSItemProvider) -> String? {
        provider.registeredTypeIdentifiers.first { identifier in
            guard let type = UTType(identifier) else { return false }
            return type.conforms(to: .movie) || type.conforms(to: .image)
        }
    }

    /// Loads a file representation and copies it out inside the callback: the system deletes the
    /// provided file as soon as the callback returns.
    @MainActor
    private static func copyFileRepresentation(
        of provider: NSItemProvider,
        typeID: String,
        suggestedName: String?,
        fallbackName: String,
        fallbackExtension: String?
    ) async throws -> OutgoingFiles.Stored {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<OutgoingFiles.Stored, any Error>) in
            // Explicitly @Sendable: the callback runs on a background queue and must not inherit
            // main-actor isolation.
            _ = provider.loadFileRepresentation(forTypeIdentifier: typeID) { @Sendable url, error in
                guard let url else {
                    continuation.resume(throwing: error ?? ItemLoaderError.noFile)
                    return
                }
                do {
                    let ext = url.pathExtension.isEmpty ? (fallbackExtension ?? "") : url.pathExtension
                    let name = ItemLoader.fileName(base: suggestedName, ext: ext, fallback: fallbackName)
                    let stored = try OutgoingFiles.copyIn(url, name: name)
                    continuation.resume(returning: stored)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static func fileName(base: String?, ext: String, fallback: String) -> String {
        let trimmed = (base ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = trimmed.isEmpty ? fallback : trimmed
        guard !ext.isEmpty else { return stem }
        if (stem as NSString).pathExtension.lowercased() == ext.lowercased() { return stem }
        return stem + "." + ext
    }

    static func documentItem(_ stored: OutgoingFiles.Stored) -> StagedItem {
        let type = UTType(filenameExtension: stored.file.pathExtension)
        let uti = type.flatMap { $0.isDynamic ? nil : $0.identifier } ?? UTType.data.identifier
        let thumbnail = (type?.conforms(to: .image) ?? false) ? imageThumbnail(at: stored.file) : nil
        let preview = FlickPreview(
            thumbnail: thumbnail,
            title: stored.name,
            subtitle: subtitle(type?.localizedDescription ?? ItemKind.document.displayName, size: fileSize(at: stored.file)),
            kind: .document
        )
        return StagedItem(
            item: .file(stored.file, kind: .document, uti: uti, name: stored.name),
            preview: preview,
            folder: stored.folder
        )
    }

    static func subtitle(_ label: String, size: Int64?) -> String {
        guard let size else { return label }
        return "\(label) · \(size.formatted(.byteCount(style: .file)))"
    }

    static func fileSize(at url: URL) -> Int64? {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return nil }
        return Int64(size)
    }

    /// Downsampled with ImageIO, so a 48 MP photo never decodes at full size.
    static func imageThumbnail(at url: URL, maxPixelSize: Int = 800) -> UIImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return nil }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        return UIImage(cgImage: image)
    }

    static func videoThumbnail(at url: URL) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 800, height: 800)
        do {
            let frame = try await generator.image(at: CMTime(seconds: 0.1, preferredTimescale: 600))
            return UIImage(cgImage: frame.image)
        } catch {
            return nil
        }
    }
}
