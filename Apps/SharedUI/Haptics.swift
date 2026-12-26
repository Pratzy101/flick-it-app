import UIKit

/// Small haptic helpers. Lives in SharedUI (not the app's Support folder) because the flick
/// screen uses it and is compiled into the Share Extension too. UIKit feedback generators are
/// extension-safe.
@MainActor
enum Haptics {
    private static let mediumImpact = UIImpactFeedbackGenerator(style: .medium)

    /// Call when a gesture starts so the release haptic fires without a delay.
    static func prepareImpact() {
        mediumImpact.prepare()
    }

    static func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .medium) {
        if style == .medium {
            mediumImpact.impactOccurred()
        } else {
            UIImpactFeedbackGenerator(style: style).impactOccurred()
        }
    }

    static func notify(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        UINotificationFeedbackGenerator().notificationOccurred(type)
    }

    static func selection() {
        UISelectionFeedbackGenerator().selectionChanged()
    }
}
