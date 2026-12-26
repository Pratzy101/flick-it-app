import FlickCore
import SwiftUI

@main
struct FlickitiOSApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = SenderModel(context: .app)

    init() {
        // Copies left by an earlier run (killed mid-send, or a screen closed while busy).
        // Nothing is sending yet at launch, so this is safe.
        OutgoingFiles.removeAll()
    }

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            DebugLog.write("app", "scene \(phase)")
            switch phase {
            case .active:
                model.startDiscovery()
            case .background:
                model.stopDiscovery()
            default:
                break
            }
        }
    }
}
