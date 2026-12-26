import AppKit
import FlickCore
import SwiftUI

/// The Settings window (Command-comma, or Settings… in the menu).
struct SettingsView: View {
    @Bindable var model: AppModel

    var body: some View {
        Form {
            Section {
                Toggle("Accept items from paired devices automatically", isOn: $model.settings.autoAccept)
                Stepper(value: $model.settings.maxItemGB, in: 1...64, step: 1) {
                    Text(verbatim: "Largest item accepted: \(Int(model.settings.maxItemGB.rounded())) GB")
                        .monospacedDigit()
                }
                Toggle("Show a notice for each incoming item", isOn: $model.settings.showToasts)
            } header: {
                Text("Receiving")
            } footer: {
                Text("Items that need your approval always show a notice.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("Desk") {
                Toggle(isOn: $model.settings.hotKeyEnabled) {
                    Text("Show or hide the desk with \u{2303}\u{2325}\u{2318}D")
                }
                .accessibilityLabel(Text("Show or hide the desk with Control-Option-Command-D"))
            }

            Section("Received Folder") {
                LabeledContent {
                    Button("Open") {
                        model.openReceivedFolder()
                    }
                } label: {
                    Text(verbatim: folderPath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(folderPath)
                }
            }

            Section("Paired Devices") {
                PairedDevicesList(model: model)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 500)
        .onAppear {
            AppActivation.bringToFront()
        }
    }

    /// Inside the sandbox the Downloads URL points through the app container; resolving the
    /// symlink shows the real ~/Downloads path.
    private var folderPath: String {
        model.receivedFolder.resolvingSymlinksInPath().path(percentEncoded: false)
    }
}
