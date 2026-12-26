import FlickCore
import SwiftUI
import UIKit

struct SettingsView: View {
    @Bindable var model: SenderModel

    @State private var nameDraft = ""
    @State private var showsCalibration = false

    init(model: SenderModel) {
        _model = Bindable(wrappedValue: model)
    }

    var body: some View {
        Form {
            Section {
                TextField("iPhone name", text: $nameDraft)
                    .textInputAutocapitalization(.words)
                    .submitLabel(.done)
                    .onSubmit(commitName)
            } header: {
                Text("This iPhone")
            } footer: {
                Text("Your Mac shows this name when you pair. A new name is used the next time Flick-it opens.")
            }

            Section {
                Toggle("Flick with your wrist", isOn: $model.motionFlickEnabled)
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Sensitivity")
                        Spacer()
                        Text("\(model.aimSensitivity, specifier: "%.1f")×")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: $model.aimSensitivity, in: 0.5...2, step: 0.1) {
                        Text("Aim sensitivity")
                    } minimumValueLabel: {
                        Image(systemName: "tortoise")
                            .accessibilityLabel(Text("Gentle"))
                    } maximumValueLabel: {
                        Image(systemName: "hare")
                            .accessibilityLabel(Text("Strong"))
                    }
                }
                LabeledContent("Calibration", value: calibrationStatus)
                Button(calibrateTitle) {
                    showsCalibration = true
                }
            } header: {
                Text("Aiming")
            } footer: {
                Text("With wrist flick on, the flick screen listens for 30 seconds after it opens: flick your wrist toward the Mac, no need to touch the phone. Tap the card to listen again. Swiping always works too. Higher sensitivity moves the landing point further for the same tilt. Without calibration or motion data, the swipe angle aims.")
            }

            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Label("1. In Photos or Files, touch and hold, then tap Copy.", systemImage: "doc.on.doc")
                    Label("2. Double-tap the back of your iPhone.", systemImage: "hand.tap")
                    Label("3. Flick your wrist toward the Mac.", systemImage: "arrow.up.forward")
                }
                .font(.subheadline)
                .padding(.vertical, 2)
                Button("Open Flick-it in iOS Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            } header: {
                Text("Copy, then flick")
            } footer: {
                Text("Set it up once: iOS Settings › Accessibility › Touch › Back Tap › Double Tap › Flick What I Copied. If it isn't listed, add the Flick What I Copied action to a new shortcut in the Shortcuts app first. You can also run it from Shortcuts, Spotlight or Siri. To skip iOS's paste question each time, open Flick-it in iOS Settings and set Paste from Other Apps to Allow.")
            }

            Section {
                NavigationLink {
                    MacPickerView(model: model)
                        .navigationTitle("Macs")
                } label: {
                    Label("Manage Macs", systemImage: "laptopcomputer")
                }
            }

            Section {
                Label("Items go straight to your Mac over your local network, end-to-end encrypted. Nothing touches a server.", systemImage: "lock.shield")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                LabeledContent("Version", value: Self.version)
            } header: {
                Text("About")
            }

            #if DEBUG
            Section {
                NavigationLink("Motion Lab") { MotionLabView() }
            } header: {
                Text("Developer")
            } footer: {
                Text("Debug builds only. Records motion traces for tuning the wrist flick.")
            }
            #endif
        }
        .navigationTitle("Settings")
        .onAppear { nameDraft = model.deviceName }
        .onDisappear(perform: commitName)
        .sheet(isPresented: $showsCalibration) {
            CalibrationView(model: model, skipTitle: "Cancel") {
                showsCalibration = false
            }
        }
    }

    private var calibrationStatus: String {
        model.calibration == nil ? "Not set" : "Set"
    }

    private var calibrateTitle: String {
        model.calibration == nil ? "Calibrate" : "Recalibrate"
    }

    private func commitName() {
        let trimmed = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            nameDraft = model.deviceName
            return
        }
        let capped = String(trimmed.prefix(40))
        if capped != model.deviceName {
            model.deviceName = capped
        }
    }

    private static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }
}
