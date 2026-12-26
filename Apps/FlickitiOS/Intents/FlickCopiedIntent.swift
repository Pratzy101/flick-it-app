import AppIntents
import FlickCore
import Foundation
import Observation

/// "Copy, then flick" (D35). Photos and Files don't let other apps add to their long-press menus,
/// but Copy is in the top row of both. This action opens Flick-it with whatever was just copied,
/// armed for a hands-free flick. Run it from Back Tap, Shortcuts, Siri or Spotlight.
struct FlickCopiedIntent: AppIntent {
    static let title: LocalizedStringResource = "Flick What I Copied"
    static let description = IntentDescription(
        "Opens Flick-it with the photos, videos, files, text or link you just copied, ready to flick to your Mac."
    )
    /// The clipboard is read inside the app, on screen, where iOS can ask before it is pasted.
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        DebugLog.write("intent", "Flick What I Copied ran")
        ClipboardFlickRequest.shared.request()
        return .result()
    }
}

/// Makes the action appear in Shortcuts, Spotlight and Siri without any setup, so Back Tap can
/// pick it.
struct FlickitShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: FlickCopiedIntent(),
            phrases: [
                "Flick what I copied with \(.applicationName)",
                "Send my clipboard with \(.applicationName)",
            ],
            shortTitle: "Flick What I Copied",
            systemImageName: "doc.on.clipboard"
        )
    }
}

/// A pending "flick what I copied". The intent sets it, possibly before the app's UI exists; the
/// root view opens the clipboard flick screen and then clears it, so it runs exactly once.
@MainActor
@Observable
final class ClipboardFlickRequest {
    static let shared = ClipboardFlickRequest()

    private(set) var pending: UUID?

    func request() {
        pending = UUID()
    }

    func clear() {
        pending = nil
    }
}
