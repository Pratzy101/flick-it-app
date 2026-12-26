import AppKit
import FlickCore
import SwiftUI

/// The menu-bar menu (`.menuBarExtraStyle(.menu)`): each control becomes a menu item.
struct MenuContent: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Pair New Device…") {
            AppActivation.bringToFront()
            openWindow(id: "pairing")
            // Don't throw away a code comparison that is already on screen.
            if case .comparing = model.pairing { return }
            model.armPairing()
        }

        Divider()

        // The shortcut shown here is the global Carbon hot key; this binding only labels the item.
        Button(deskTitle) {
            model.toggleDesk()
        }
        .keyboardShortcut("d", modifiers: [.control, .option, .command])

        Button("Clear Desk") {
            model.clearDesk()
        }
        .disabled(model.deskCount == 0)

        Button("Open Received Folder") {
            model.openReceivedFolder()
        }

        Divider()

        Text(verbatim: statusLine)

        Divider()

        SettingsLink {
            Text("Settings…")
        }
        .keyboardShortcut(",", modifiers: .command)

        Button("Quit Flick-it") {
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q", modifiers: .command)
    }

    private var deskTitle: String {
        model.isDeskVisible ? "Hide Desk" : "Show Desk"
    }

    private var statusLine: String {
        if let message = model.statusMessage { return message }
        if model.isListening { return "Ready as \(model.deviceName)" }
        return "Starting…"
    }
}
