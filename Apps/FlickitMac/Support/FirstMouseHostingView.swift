import AppKit
import SwiftUI

/// An `NSHostingView` that takes the first click, so buttons in a non-activating panel
/// work without first activating Flick-it.
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Brings Flick-it forward before it shows a window. It is an `LSUIElement` app, so without
/// this its windows open behind whatever app is in front.
enum AppActivation {
    @MainActor
    static func bringToFront() {
        NSApp.activate(ignoringOtherApps: true)
    }
}
