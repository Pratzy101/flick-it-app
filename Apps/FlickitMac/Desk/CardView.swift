import AppKit
import FlickCore
import SwiftUI

// MARK: - Metrics

/// Fixed card geometry. Heights are fixed per kind so a panel never has to resize after a
/// thumbnail loads.
enum CardMetrics {
    static let width: CGFloat = 220
    static let cornerRadius: CGFloat = 14
    static let footerHeight: CGFloat = 50
    static let mediaHeight: CGFloat = 148
    static let documentHeight: CGFloat = 100
    static let linkHeight: CGFloat = 84
    static let textHeight: CGFloat = 110
    static let gripSize: CGFloat = 24
    static let gripInset: CGFloat = 7
    /// Resting tilt range, in degrees.
    static let maxRestingTilt: Double = 6
    /// The most a card tilts and grows while it lands; the panel margin leaves room for both.
    static let maxAnimatedTilt: Double = 12
    static let maxAnimatedScale: CGFloat = 1.05

    static func size(for kind: ItemKind) -> CGSize {
        let media: CGFloat = switch kind {
        case .photo, .video: mediaHeight
        case .document: documentHeight
        case .link: linkHeight
        case .text: textHeight
        }
        return CGSize(width: width, height: media + footerHeight)
    }

    /// Transparent space around the card so the tilted, scaled card is never clipped.
    static func margin(for size: CGSize) -> CGFloat {
        let angle = CGFloat(maxAnimatedTilt) * .pi / 180
        let rotatedWidth = (size.width * cos(angle) + size.height * sin(angle)) * maxAnimatedScale
        let rotatedHeight = (size.width * sin(angle) + size.height * cos(angle)) * maxAnimatedScale
        return ceil(max(rotatedWidth - size.width, rotatedHeight - size.height) / 2) + 4
    }

    /// Hit area of the drag-out grip in card coordinates (origin top-left, y down).
    /// A little larger than the drawn grip so it is easy to catch.
    static func gripHitRect(in size: CGSize) -> CGRect {
        let side = gripSize + gripInset * 2 + 6
        return CGRect(x: size.width - side, y: 0, width: side, height: side)
    }

    /// Hit area of the hover × (top-left, opposite the grip), in card coordinates.
    static func closeHitRect(in size: CGSize) -> CGRect {
        let side = gripSize + gripInset * 2 + 6
        return CGRect(x: 0, y: 0, width: side, height: side)
    }
}

// MARK: - Kind presentation

extension ItemKind {
    var symbolName: String {
        switch self {
        case .photo: "photo"
        case .video: "video"
        case .document: "doc"
        case .link: "link"
        case .text: "text.alignleft"
        }
    }

    var displayName: String {
        switch self {
        case .photo: "Photo"
        case .video: "Video"
        case .document: "Document"
        case .link: "Link"
        case .text: "Text"
        }
    }
}

// MARK: - State and actions

/// What the SwiftUI card reads. The panel drives tilt and scale for the landing settle.
@MainActor
@Observable
final class CardState {
    var thumbnail: NSImage?
    /// Degrees, clockwise.
    var tilt: Double
    var scale: CGFloat = 1
    /// The pointer is over the card: shows the × in the top-left corner.
    var isHovered = false
    /// Part of the desk's selection (Command- or Shift-click): drawn with an accent ring.
    var isSelected = false

    init(tilt: Double) {
        self.tilt = tilt
    }
}

/// Card commands, exposed to VoiceOver as accessibility actions.
struct CardActions {
    var open: @MainActor () -> Void
    var reveal: @MainActor () -> Void
    var copy: @MainActor () -> Void
    var remove: @MainActor () -> Void
}

// MARK: - Views

/// The whole panel content: the card, tilted and centred in the panel's transparent margin.
/// Mouse handling lives in AppKit (`CardHostView`); this view only draws and describes.
struct CardView: View {
    let item: DeskItem
    let state: CardState
    let actions: CardActions

    var body: some View {
        CardBody(item: item, thumbnail: state.thumbnail, showsClose: state.isHovered, isSelected: state.isSelected)
            .scaleEffect(state.scale)
            .rotationEffect(.degrees(state.tilt))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: accessibilityText))
            .accessibilityAddTraits(state.isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { actions.open() }
            .accessibilityActions {
                if item.fileURL != nil {
                    Button("Reveal in Finder") { actions.reveal() }
                }
                Button(copyTitle) { actions.copy() }
                Button("Remove from Desk") { actions.remove() }
            }
    }

    private var copyTitle: String {
        item.kind == .link ? "Copy Link" : "Copy"
    }

    private var accessibilityText: String {
        "\(item.kind.displayName) \(item.title) from \(item.peerName). Double-click to open."
    }
}

/// The card itself, unrotated: media area on top, kind icon, title and sender below.
struct CardBody: View {
    let item: DeskItem
    let thumbnail: NSImage?
    var showsClose = false
    var isSelected = false

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: CardMetrics.cornerRadius, style: .continuous)
    }

    var body: some View {
        let size = CardMetrics.size(for: item.kind)
        VStack(spacing: 0) {
            media
                .frame(width: size.width, height: size.height - CardMetrics.footerHeight)
            footer
                .frame(width: size.width, height: CardMetrics.footerHeight)
        }
        .frame(width: size.width, height: size.height)
        .background {
            // The material alone can look washed out over a busy desktop; the tint underneath
            // keeps text readable in both appearances.
            shape.fill(Color(nsColor: .windowBackgroundColor).opacity(0.6))
            shape.fill(.regularMaterial)
        }
        .clipShape(shape)
        .overlay {
            if isSelected {
                shape.strokeBorder(Color.accentColor, lineWidth: 3)
            } else {
                shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
            }
        }
        .overlay(alignment: .topTrailing) {
            grip.padding(CardMetrics.gripInset)
        }
        .overlay(alignment: .topLeading) {
            if showsClose {
                closeButton
                    .padding(CardMetrics.gripInset)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.12), value: showsClose)
    }

    /// Click to take this card off the desk (the file stays in the received folder). The click is
    /// handled by `CardHostView`; this only draws it.
    private var closeButton: some View {
        Image(systemName: "xmark")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.primary)
            .frame(width: CardMetrics.gripSize, height: CardMetrics.gripSize)
            .background(.thinMaterial, in: Circle())
            .overlay(Circle().strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5))
    }

    @ViewBuilder
    private var media: some View {
        switch item.kind {
        case .photo, .video:
            ZStack {
                Color.primary.opacity(0.06)
                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else {
                    ProgressView().controlSize(.small)
                }
                if item.kind == .video {
                    Image(systemName: "play.fill")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(Color.black.opacity(0.45), in: Circle())
                }
            }
        case .document:
            Group {
                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 64, height: 64)
                } else {
                    Image(systemName: "doc")
                        .font(.system(size: 40, weight: .light))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .text:
            Text(verbatim: item.textExcerpt ?? item.title)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .lineLimit(6)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.horizontal, 14)
                .padding(.top, 12)
                // Leave room for the grip in the top-right corner.
                .padding(.trailing, CardMetrics.gripSize)
        case .link:
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "globe")
                    .font(.system(size: 26, weight: .regular))
                    .foregroundStyle(Color.accentColor)
                Text(verbatim: item.link?.absoluteString ?? item.title)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Leave room for the grip in the top-right corner.
                    .padding(.trailing, CardMetrics.gripSize)
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Image(systemName: item.kind.symbolName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: item.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: "from \(item.peerName)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
    }

    /// Drag this to save a copy (Option-dragging the card does the same).
    private var grip: some View {
        Image(systemName: "square.and.arrow.down")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.primary)
            .frame(width: CardMetrics.gripSize, height: CardMetrics.gripSize)
            .background(.thinMaterial, in: Circle())
            .overlay(Circle().strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5))
    }
}
