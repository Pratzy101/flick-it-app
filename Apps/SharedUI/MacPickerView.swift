import SwiftUI

/// Macs found on the network plus paired Macs that are away. Compact so the Share Extension can
/// use it too. Presents `PairingSheet` while a pairing is in progress.
/// The caller sets the navigation title; discovery is started by whoever owns the model.
struct MacPickerView: View {
    let model: SenderModel
    @State private var showsPairing = false

    init(model: SenderModel) {
        self.model = model
    }

    var body: some View {
        List {
            if model.macs.isEmpty {
                Section {
                    emptyState
                }
            } else {
                Section {
                    ForEach(model.macs) { mac in
                        row(for: mac)
                    }
                } footer: {
                    Text("To pair, choose Pair New Device in Flick-it on your Mac, then tap Pair here. Swipe left on a paired Mac to forget it.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .sheet(isPresented: $showsPairing, onDismiss: pairingSheetClosed) {
            PairingSheet(model: model)
        }
        .onChange(of: model.pairing, initial: true) { _, state in
            showsPairing = state != .idle
        }
    }

    @ViewBuilder
    private func row(for mac: SenderModel.MacRow) -> some View {
        if mac.isPaired {
            pairedRow(mac)
        } else {
            unpairedRow(mac)
        }
    }

    private func pairedRow(_ mac: SenderModel.MacRow) -> some View {
        let isSelected = mac.id == model.selectedMacID
        let status: String = mac.isOnline ? "Paired" : "Looking for it on Wi-Fi…"
        let hint: String = mac.isOnline ? "Sends to this Mac." : "Not seen on Wi-Fi recently. You can still try sending. Swipe left to forget."
        return Button {
            model.selectedMacID = mac.id
            Haptics.selection()
        } label: {
            HStack(spacing: 12) {
                MacIcon(isOnline: mac.isOnline)
                VStack(alignment: .leading, spacing: 2) {
                    Text(mac.name)
                        .foregroundStyle(mac.isOnline ? Color.primary : Color.secondary)
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(mac.isOnline ? 1 : 0.6)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                model.forget(macID: mac.id)
            } label: {
                Label("Forget", systemImage: "trash")
            }
        }
        // Swipe actions are exposed to VoiceOver as custom actions, so Forget needs nothing extra.
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint(Text(hint))
    }

    private func unpairedRow(_ mac: SenderModel.MacRow) -> some View {
        HStack(spacing: 12) {
            MacIcon(isOnline: true)
            VStack(alignment: .leading, spacing: 2) {
                Text(mac.name)
                Text("Not paired")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Pair") {
                model.pair(macID: mac.id)
            }
            .buttonStyle(.bordered)
            .disabled(model.pairing != .idle)
            .accessibilityLabel(Text("Pair with \(mac.name)"))
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            ProgressView()
            Text("Looking for Macs…")
                .font(.headline)
            Text("Open Flick-it on your Mac. Both devices must be on the same Wi-Fi.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text("Still nothing? Check that Local Network access is on for Flick-it in Settings > Privacy & Security > Local Network.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
        .accessibilityElement(children: .combine)
    }

    private func pairingSheetClosed() {
        switch model.pairing {
        case .idle:
            break
        case .succeeded, .failed:
            model.dismissPairingResult()
        case .connecting, .comparing, .waitingForMac:
            model.cancelPairing()
        }
    }
}

private struct MacIcon: View {
    let isOnline: Bool

    var body: some View {
        Image(systemName: "laptopcomputer")
            .font(.title3)
            .foregroundStyle(isOnline ? Color.accentColor : Color.secondary)
            .frame(width: 32)
            .accessibilityHidden(true)
    }
}
