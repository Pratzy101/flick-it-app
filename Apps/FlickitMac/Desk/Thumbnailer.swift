import AppKit
import FlickCore
import QuickLookThumbnailing

/// Makes card previews. Photos and videos get a Quick Look thumbnail; anything Quick Look
/// can't render, and every document, gets the Finder icon.
enum Thumbnailer {
    /// The image a card shows, or nil for links (they draw a globe instead).
    @MainActor
    static func preview(for item: DeskItem, size: CGSize, scale: CGFloat) async -> NSImage? {
        guard let url = item.fileURL else { return nil }
        switch item.kind {
        case .photo, .video:
            if let thumbnail = await thumbnail(for: url, size: size, scale: scale) {
                return thumbnail.image
            }
            return icon(for: url)
        case .document, .link, .text:
            return icon(for: url)
        }
    }

    @MainActor
    static func icon(for url: URL) -> NSImage {
        NSWorkspace.shared.icon(forFile: url.path(percentEncoded: false))
    }

    /// Asks Quick Look for a thumbnail no larger than `size`, keeping the aspect ratio.
    /// Runs off the main actor; Quick Look calls back on its own queue.
    static func thumbnail(for url: URL, size: CGSize, scale: CGFloat) async -> ThumbnailImage? {
        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: size,
            scale: scale,
            representationTypes: .thumbnail
        )
        return await withCheckedContinuation { (continuation: CheckedContinuation<ThumbnailImage?, Never>) in
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
                continuation.resume(returning: representation.map { ThumbnailImage(image: $0.nsImage) })
            }
        }
    }
}

/// Carries a freshly made, never-mutated image from Quick Look's queue to the main actor.
struct ThumbnailImage: @unchecked Sendable {
    let image: NSImage
}
