import FlickCore
import SwiftUI

/// One-time aim calibration: the user points the phone at the centre of the Mac's screen.
///
/// Only pitch is stored. Pitch is measured against gravity, so it stays valid. Yaw comes from a
/// reference frame whose horizontal axis is arbitrary and resets each time motion updates start,
/// so a stored yaw would be meaningless later; the flick screen instead treats the direction the
/// phone points when it opens as the horizontal centre (tap its aim preview to re-centre).
struct CalibrationView: View {
    let model: SenderModel
    let skipTitle: String
    let onFinish: () -> Void

    @State private var aimer = MotionAimer()

    init(model: SenderModel, skipTitle: String = "Skip", onFinish: @escaping () -> Void) {
        self.model = model
        self.skipTitle = skipTitle
        self.onFinish = onFinish
    }

    var body: some View {
        VStack(spacing: 20) {
            Spacer(minLength: 0)
            illustration
            VStack(spacing: 10) {
                Text("Set the Centre")
                    .font(.title2.bold())
                Text("Hold your iPhone the way you'll flick, point its top at the centre of your Mac's screen, and tap Set Centre.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            status
            Spacer(minLength: 0)
            VStack(spacing: 12) {
                Button(action: setCentre) {
                    Text("Set Centre").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!aimer.isReceivingData)

                Button(action: onFinish) {
                    Text(skipTitle).frame(maxWidth: .infinity)
                }
                .controlSize(.large)

                Text("Left and right are measured from where your iPhone points when the flick screen opens. Without motion data, aiming falls back to the swipe angle.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(24)
        .onAppear {
            aimer.yawAnchor = 0
            aimer.start()
        }
        .onDisappear { aimer.stop() }
    }

    private var illustration: some View {
        ZStack {
            Image(systemName: "laptopcomputer")
                .font(.system(size: 96, weight: .thin))
                .foregroundStyle(.secondary)
            Image(systemName: "scope")
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .offset(y: -10)
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var status: some View {
        if aimer.isReceivingData {
            Label("Motion sensors ready", systemImage: "gyroscope")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.green)
        } else if aimer.isAvailable {
            Label("Starting motion sensors…", systemImage: "gyroscope")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else {
            Label("No motion data here (the Simulator has none), so aiming uses the swipe angle. You can skip this step.", systemImage: "hand.draw")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    private func setCentre() {
        guard let attitude = aimer.currentAttitude else { return }
        model.calibration = AimCalibration(reference: Attitude(yaw: 0, pitch: attitude.pitch))
        Haptics.notify(.success)
        onFinish()
    }
}
