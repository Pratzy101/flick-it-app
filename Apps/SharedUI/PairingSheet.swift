import SwiftUI

/// Pairing by numeric comparison: both screens show the same six digits, the user confirms on
/// both. Shows `model.pairing`; presented by `MacPickerView`.
struct PairingSheet: View {
    let model: SenderModel
    @ScaledMetric(relativeTo: .largeTitle) private var codeSize: CGFloat = 54

    init(model: SenderModel) {
        self.model = model
    }

    var body: some View {
        NavigationStack {
            content
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("Pair with Mac")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if isInProgress {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { model.cancelPairing() }
                        }
                    }
                }
        }
        .interactiveDismissDisabled(isInProgress)
        .onChange(of: model.pairing) { _, state in
            switch state {
            case .succeeded: Haptics.notify(.success)
            case .failed: Haptics.notify(.error)
            default: break
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.pairing {
        case .idle:
            Color.clear
        case .connecting(let macName):
            connecting(macName)
        case .comparing(let code, let macName):
            comparing(code: code, macName: macName)
        case .waitingForMac(let macName):
            waiting(macName)
        case .succeeded(let macName):
            succeeded(macName)
        case .failed(let message):
            failed(message)
        }
    }

    private func connecting(_ macName: String) -> some View {
        VStack(spacing: 20) {
            Spacer()
            ProgressView()
                .controlSize(.large)
            Text("Connecting to \(macName)…")
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
            Self.pairNewDeviceHint
            Spacer()
        }
        .accessibilityElement(children: .combine)
    }

    private func comparing(code: String, macName: String) -> some View {
        VStack(spacing: 24) {
            Spacer()
            Text("Does \(macName) show the same code?")
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
            Text(Self.grouped(code))
                .font(.system(size: codeSize, weight: .bold, design: .monospaced))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .textSelection(.disabled)
                .accessibilityLabel(Text("Code \(code.map { String($0) }.joined(separator: " "))"))
            Text("Only continue if every digit matches. A different code means another device may be listening on this network.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
            VStack(spacing: 12) {
                Button {
                    model.confirmPairing(matches: true)
                } label: {
                    Text("Codes Match").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button(role: .destructive) {
                    model.confirmPairing(matches: false)
                } label: {
                    Text("They Don't Match").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
        }
    }

    private func waiting(_ macName: String) -> some View {
        VStack(spacing: 20) {
            Spacer()
            ProgressView()
                .controlSize(.large)
            Text("Confirm on your Mac")
                .font(.title3.weight(.semibold))
            Text("Click Codes Match on \(macName) to finish pairing.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .accessibilityElement(children: .combine)
    }

    private func succeeded(_ macName: String) -> some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 72))
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            Text("Paired with \(macName)")
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
            Text("You can now flick items to this Mac.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                model.dismissPairingResult()
            } label: {
                Text("Done").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
    }

    private func failed(_ message: String) -> some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 72))
                .foregroundStyle(.red)
                .accessibilityHidden(true)
            Text("Pairing Didn't Finish")
                .font(.title3.weight(.semibold))
            Text(message)
                .font(.subheadline)
                .multilineTextAlignment(.center)
            Self.pairNewDeviceHint
            Spacer()
            Button {
                model.dismissPairingResult()
            } label: {
                Text("Close").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
    }

    private static var pairNewDeviceHint: some View {
        Text("Your Mac must have Pair New Device open first: click the Flick-it icon in the menu bar and choose Pair New Device.")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
    }

    private var isInProgress: Bool {
        switch model.pairing {
        case .connecting, .comparing, .waitingForMac: true
        case .idle, .succeeded, .failed: false
        }
    }

    /// "123456" -> "123 456".
    static func grouped(_ code: String) -> String {
        guard code.count == 6 else { return code }
        return "\(code.prefix(3)) \(code.suffix(3))"
    }
}
