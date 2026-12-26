import FlickCore
import SwiftUI
import UIKit

/// Compact flow: pair if needed, pick the Mac, flick everything given in one go. Used by the Share
/// Extension (what was shared) and by the app's Flick What I Copied (what is on the clipboard).
struct BatchFlickView: View {
    let model: SenderModel
    let providers: [NSItemProvider]
    let fallbackText: String?
    /// Shown when the items can't be read or there are none.
    var errorTitle = "Can't share this"
    var emptyMessage = "There was nothing to send."
    let finish: () -> Void
    let cancel: () -> Void

    @State private var staged: [StagedItem] = []
    @State private var skipped = 0
    @State private var leftOut = 0
    @State private var isLoading = true
    @State private var loadError: String?

    private var hasPairedMac: Bool { model.macs.contains(where: \.isPaired) }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Flick-it")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            discardAll()
                            cancel()
                        }
                        .disabled(model.isBusy)
                    }
                    if hasPairedMac {
                        ToolbarItem(placement: .primaryAction) { macMenu }
                    }
                }
        }
        .task { await load() }
    }

    @ViewBuilder
    private var content: some View {
        if let loadError {
            ContentUnavailableView {
                Label(errorTitle, systemImage: "exclamationmark.triangle")
            } description: {
                Text(verbatim: loadError)
            }
        } else if !hasPairedMac {
            VStack(spacing: 12) {
                Text("Pair with your Mac once. On the Mac choose Pair New Device, then pick it below.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                MacPickerView(model: model)
            }
            .padding(.top)
        } else if isLoading {
            ProgressView("Preparing…")
        } else {
            VStack(spacing: 0) {
                if skipped > 0 {
                    Text(verbatim: skipped == 1 ? "1 item couldn't be read and was left out." : "\(skipped) items couldn't be read and were left out.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.top, 8)
                }
                if leftOut > 0 {
                    Text(verbatim: "Flick-it sends up to \(ItemLoader.maxBatch) items at a time; the other \(leftOut) were left out.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                        .padding(.top, 8)
                }
                FlickScreen(
                    model: model,
                    items: staged.map(\.item),
                    preview: .batch(staged.map(\.preview)),
                    doneTitle: "Done"
                ) {
                    discardAll()
                    finish()
                }
            }
        }
    }

    private var macMenu: some View {
        Menu {
            ForEach(model.macs.filter(\.isPaired)) { mac in
                Button {
                    model.selectedMacID = mac.id
                } label: {
                    if mac.id == model.selectedMacID {
                        Label(mac.name, systemImage: "checkmark")
                    } else {
                        Text(verbatim: mac.isOnline ? mac.name : "\(mac.name) (searching)")
                    }
                }
            }
        } label: {
            Label(model.selectedMac?.name ?? "Mac", systemImage: "laptopcomputer")
        }
        .disabled(model.isBusy)
    }

    private func discardAll() {
        for item in staged { item.discardFiles() }
    }

    @MainActor
    private func load() async {
        guard staged.isEmpty, loadError == nil else { return }
        DebugLog.write("batch", "loading \(providers.count) provider(s)")
        let result = await ItemLoader.loadAll(from: providers, fallbackText: fallbackText)
        DebugLog.write("batch", "loaded \(result.items.count), failed \(result.failed), left out \(result.leftOut)")
        staged = result.items
        skipped = result.failed
        leftOut = result.leftOut
        isLoading = false
        if staged.isEmpty {
            loadError = result.failed > 0 ? "The items couldn't be read." : emptyMessage
        }
    }
}
