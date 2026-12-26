import AppKit
import FlickCore
import SwiftUI

/// The "Pair New Device" window. One view per `AppModel.PairingState`.
struct PairingView: View {
    let model: AppModel
    @Environment(\.dismissWindow) private var dismissWindow
    /// Set after "Codes Match" until the phone confirms or the attempt ends.
    @State private var waitingForPhone = false

    var body: some View {
        content
            .padding(24)
            .frame(width: 380)
            .fixedSize(horizontal: false, vertical: true)
            .onChange(of: model.pairing) { _, _ in
                waitingForPhone = false
            }
            .onAppear {
                AppActivation.bringToFront()
            }
            .onDisappear {
                // Closing the window mid-pairing cancels it, so a phone is never left waiting
                // on a code nobody can see.
                switch model.pairing {
                case .armed, .comparing: model.cancelPairing()
                case .idle, .succeeded, .failed: break
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        switch model.pairing {
        case .idle:
            idle
        case .armed(let until):
            armed(until: until)
        case .comparing(let request):
            comparing(request)
        case .succeeded(let peerName):
            succeeded(peerName)
        case .failed(let message):
            failed(message)
        }
    }

    // MARK: States

    private var idle: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Pair a Device")
                .font(.title2.weight(.semibold))
            Text("Pairing lets your iPhone send photos, videos, documents and links to this Mac. Both screens show the same six-digit code, and you confirm they match. Devices that aren't paired can't send anything.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Pair New Device") {
                model.armPairing()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)

            Divider()

            Text("Paired Devices")
                .font(.headline)
            PairedDevicesList(model: model)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func armed(until: Date) -> some View {
        VStack(spacing: 14) {
            ProgressView()
                .controlSize(.regular)
                .accessibilityHidden(true)
            Text("Waiting for Your iPhone")
                .font(.title2.weight(.semibold))
            Text("On your iPhone, open Flick-it and choose this Mac.")
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: "This Mac appears as \u{201C}\(model.deviceName)\u{201D}.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            PairingCountdown(until: until)
            Button("Cancel", role: .cancel) {
                model.cancelPairing()
            }
            .keyboardShortcut(.cancelAction)
        }
        .frame(maxWidth: .infinity)
    }

    private func comparing(_ request: PairingRequest) -> some View {
        VStack(spacing: 16) {
            Text("Compare the Codes")
                .font(.title2.weight(.semibold))
            Text(verbatim: Self.grouped(request.code))
                .font(.system(size: 54, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .accessibilityLabel(Text(verbatim: "Verification code \(request.code.map { String($0) }.joined(separator: " "))"))
            Text(verbatim: "Does \(request.peerName) show the same code?")
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)

            if waitingForPhone {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Waiting for the iPhone…")
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            } else {
                HStack(spacing: 12) {
                    Button("They Don't Match", role: .destructive) {
                        model.confirmPairing(matches: false)
                    }
                    .keyboardShortcut(.cancelAction)
                    // No Return shortcut: the window takes focus when a phone connects, and a
                    // stray keystroke must never confirm a pairing the user didn't look at.
                    Button("Codes Match") {
                        waitingForPhone = true
                        model.confirmPairing(matches: true)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .controlSize(.large)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func succeeded(_ peerName: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 44))
                .foregroundStyle(Color(nsColor: .systemGreen))
                .accessibilityHidden(true)
            Text(verbatim: "Paired with \(peerName)")
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
                .lineLimit(2)
            Text("Items flicked from it will land on your desk.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Done") {
                model.dismissPairingResult()
                dismissWindow(id: "pairing")
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        }
        .frame(maxWidth: .infinity)
    }

    private func failed(_ message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 40))
                .foregroundStyle(Color(nsColor: .systemOrange))
                .accessibilityHidden(true)
            Text("Pairing Didn't Finish")
                .font(.title2.weight(.semibold))
            Text(verbatim: message)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button("Close") {
                    model.dismissPairingResult()
                    dismissWindow(id: "pairing")
                }
                .keyboardShortcut(.cancelAction)
                Button("Try Again") {
                    model.armPairing()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// "123456" becomes "123 456". Anything that isn't six characters is shown as is.
    static func grouped(_ code: String) -> String {
        guard code.count == 6 else { return code }
        return "\(code.prefix(3)) \(code.suffix(3))"
    }
}

/// Live "Closes in 1:42" line for the pairing window.
private struct PairingCountdown: View {
    let until: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = max(0, Int(until.timeIntervalSince(context.date).rounded(.up)))
            Text(verbatim: "Closes in \(remaining / 60):\(String(format: "%02d", remaining % 60))")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text(verbatim: "Pairing closes in \(remaining) seconds"))
        }
    }
}

// MARK: - Paired devices (shared with Settings)

struct PairedDevicesList: View {
    let model: AppModel

    var body: some View {
        if model.trustedPeers.isEmpty {
            Text("No paired devices yet.")
                .foregroundStyle(.secondary)
        } else {
            ForEach(model.trustedPeers) { peer in
                PairedDeviceRow(peer: peer) {
                    model.forget(peer)
                }
            }
        }
    }
}

private struct PairedDeviceRow: View {
    let peer: TrustedPeer
    let forget: @MainActor () -> Void
    @State private var confirming = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "iphone")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: peer.name)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(verbatim: "Paired \(peer.pairedAt.formatted(date: .abbreviated, time: .omitted))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Forget…") {
                confirming = true
            }
            .accessibilityLabel(Text(verbatim: "Forget \(peer.name)"))
        }
        .confirmationDialog(Text(verbatim: "Forget \(peer.name)?"), isPresented: $confirming) {
            Button("Forget", role: .destructive) {
                forget()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It will have to pair again before it can send to this Mac.")
        }
    }
}
