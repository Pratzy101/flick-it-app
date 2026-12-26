import AppKit
import FlickCore
import Observation
import os
import SwiftUI

@main
struct FlickitMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model: AppModel

    init() {
        let model = AppModel()
        _model = State(initialValue: model)
        // Start at launch, not when the menu first opens.
        AppDelegate.attach(model)
    }

    var body: some Scene {
        MenuBarExtra("Flick-it", systemImage: "rectangle.stack") {
            MenuContent(model: model)
        }
        .menuBarExtraStyle(.menu)

        Window("Pair New Device", id: "pairing") {
            PairingView(model: model)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Settings {
            SettingsView(model: model)
        }
    }
}

/// Starts the model and the launch-time services exactly once, when both the model exists
/// and AppKit has finished launching (whichever happens second).
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static var model: AppModel?
    private static var didFinishLaunching = false
    private static var services: AppServices?

    static func attach(_ model: AppModel) {
        guard self.model == nil else { return }
        self.model = model
        startIfReady()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.didFinishLaunching = true
        Self.startIfReady()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Clicking a desk card makes Flick-it the active app, so a habitual ⌘Q meant for another app
    /// quit the receiver and the iPhone could no longer connect (23 Nov 2026). A quit typed on the
    /// keyboard now asks first; the menu's Quit, logging out and shutting down are not affected.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard NSApp.currentEvent?.type == .keyDown else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Quit Flick-it?"
        alert.informativeText = "Your Mac stops receiving from your iPhone until you open Flick-it again."
        alert.addButton(withTitle: "Keep Running")
        alert.addButton(withTitle: "Quit")
        NSApp.activate()
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    private static func startIfReady() {
        guard didFinishLaunching, services == nil, let model else { return }
        model.start()
        services = AppServices(model: model)
        closeStrayPairingWindow(model)
    }

    /// SwiftUI can open the pairing window by itself at launch (window restoration, or on
    /// systems that present the first `Window` scene). Pairing is only armed from the menu,
    /// so an idle pairing window this early was not asked for.
    private static func closeStrayPairingWindow(_ model: AppModel) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            guard model.pairing == .idle else { return }
            for window in NSApp.windows where window.isVisible && (window.identifier?.rawValue.hasPrefix("pairing") ?? false) {
                window.close()
            }
        }
    }
}

/// Launch-time pieces that live for the whole session: the toast panel and the global
/// Show/Hide Desk shortcut, which follows `settings.hotKeyEnabled`.
@MainActor
final class AppServices {
    private let model: AppModel
    private let toasts: ToastController
    private let hotKey: HotKey
    private let logger = Logger(subsystem: FlickBundle.logSubsystem, category: "UI")

    init(model: AppModel) {
        self.model = model
        self.toasts = ToastController(model: model)
        self.hotKey = HotKey.deskToggle { [weak model] in
            model?.toggleDesk()
        }
        syncHotKey()
    }

    private func syncHotKey() {
        let enabled = withObservationTracking {
            model.settings.hotKeyEnabled
        } onChange: { [weak self] in
            Task { @MainActor in self?.syncHotKey() }
        }
        if enabled {
            if !hotKey.register() {
                logger.error("Could not register Control-Option-Command-D; another app may own it.")
            }
        } else {
            hotKey.unregister()
        }
    }
}
