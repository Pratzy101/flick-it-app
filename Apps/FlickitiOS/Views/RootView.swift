import FlickCore
import SwiftUI
import UIKit

/// What was on the clipboard when Flick What I Copied ran (D35).
private struct ClipboardFlick: Identifiable {
    let id: UUID
    /// The pasteboard's change count when read: the same count means the same copy.
    let changeCount: Int
    let providers: [NSItemProvider]
}

/// Onboarding until a Mac is paired, then home: pick content, then the flick screen.
struct RootView: View {
    enum Route: Hashable {
        case flick(StagedItem)
        case macs
        case settings
    }

    private enum PickerSheet: String, Identifiable {
        case photo
        case document
        case link
        var id: String { rawValue }
    }

    let model: SenderModel

    /// Same key is read directly in `init`.
    @AppStorage("onboardingDone") private var onboardingDone = false
    @State private var showOnboarding: Bool
    @State private var path: [Route] = []
    @State private var pickerSheet: PickerSheet?
    /// Set while a sheet is closing; pushed from the sheet's onDismiss.
    @State private var pendingItem: StagedItem?
    /// The load in progress. A result with another ID was cancelled and is discarded.
    @State private var loadingID: UUID?
    @State private var loadError: String?
    @State private var showsLoadError = false
    @State private var showsCalibration = false
    @State private var clipboardFlick: ClipboardFlick?
    @Environment(\.scenePhase) private var scenePhase
    @State private var isClosingForClipboard = false

    init(model: SenderModel) {
        self.model = model
        let done = UserDefaults.standard.bool(forKey: "onboardingDone")
        let paired = model.macs.contains(where: \.isPaired)
        _showOnboarding = State(initialValue: !(done && paired))
    }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if showOnboarding {
                    OnboardingView(model: model, onFinish: finishOnboarding)
                } else {
                    home
                }
            }
            .navigationDestination(for: Route.self) { route in
                destination(for: route)
            }
        }
        .environment(\.doctorPresenter, DoctorPresenter { AnyView(DoctorView(model: $0)) })
        .onChange(of: hasPairedMac) { _, _ in refreshOnboarding() }
        .onChange(of: path) { old, new in pathChanged(from: old, to: new) }
        // Flick What I Copied: Back Tap, Shortcuts or Siri ran the action (it may have launched the app).
        .onChange(of: ClipboardFlickRequest.shared.pending, initial: true) { _, _ in openPendingClipboardFlick() }
        // iOS hands out the clipboard only to the active app, and the action can run before that.
        .onChange(of: scenePhase) { _, _ in openPendingClipboardFlick() }
        .sheet(item: $clipboardFlick, onDismiss: clipboardSheetDismissed) { flick in
            BatchFlickView(
                model: model,
                providers: flick.providers,
                fallbackText: nil,
                errorTitle: "Nothing to flick",
                emptyMessage: "Nothing is copied. In Photos or Files, touch and hold an item, tap Copy, then run Flick What I Copied again. If iOS asks to paste, choose Allow Paste.",
                finish: { clipboardFlick = nil },
                cancel: { clipboardFlick = nil }
            )
        }
    }

    // MARK: Clipboard

    /// Reads the clipboard now, on the user's request, and opens the flick screen with it.
    /// `numberOfItems` doesn't trigger iOS's paste prompt; reading the items does, and only here.
    ///
    /// A second run while a flick screen is already up never stacks or swaps sheets mid-air: it is
    /// dropped during a send or when the clipboard hasn't changed, and otherwise the old screen
    /// closes first and its `onDismiss` opens the new one.
    private func openPendingClipboardFlick() {
        guard ClipboardFlickRequest.shared.pending != nil, scenePhase == .active, !isClosingForClipboard else { return }
        let pasteboard = UIPasteboard.general
        if let open = clipboardFlick {
            if model.isBusy || open.changeCount == pasteboard.changeCount {
                DebugLog.write("clipboard", "run ignored: \(model.isBusy ? "a send is in progress" : "already showing this clipboard")")
                ClipboardFlickRequest.shared.clear()
            } else {
                DebugLog.write("clipboard", "new clipboard: closing the open screen first")
                isClosingForClipboard = true
                clipboardFlick = nil
            }
            return
        }
        if pickerSheet != nil {
            // One sheet at a time: close the picker, then come back for the clipboard.
            pickerSheet = nil
            Task {
                try? await Task.sleep(for: .milliseconds(600))
                openPendingClipboardFlick()
            }
            return
        }
        let providers = pasteboard.numberOfItems > 0 ? pasteboard.itemProviders : []
        DebugLog.write("clipboard", "opening with \(pasteboard.numberOfItems) item(s), \(providers.count) provider(s)")
        model.resetTransfer()
        clipboardFlick = ClipboardFlick(id: UUID(), changeCount: pasteboard.changeCount, providers: providers)
        ClipboardFlickRequest.shared.clear()
    }

    private func clipboardSheetDismissed() {
        isClosingForClipboard = false
        openPendingClipboardFlick()
    }

    // MARK: Home

    private var home: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                macHeader

                if let reason = cannotSendReason {
                    Label {
                        Text(reason)
                    } icon: {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(.orange)
                    }
                    .font(.subheadline)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .accessibilityElement(children: .combine)
                }

                VStack(spacing: 12) {
                    ContentButton(title: "Photo or Video", subtitle: "Originals, never compressed", symbol: "photo.on.rectangle.angled") {
                        pickerSheet = .photo
                    }
                    ContentButton(title: "Document", subtitle: "Any file from Files", symbol: "doc.fill") {
                        pickerSheet = .document
                    }
                    ContentButton(title: "Link", subtitle: "Opens as a tab on your Mac", symbol: "link") {
                        pickerSheet = .link
                    }
                }
                .disabled(!model.canSend || loadingID != nil)

                aimingRow
            }
            .padding()
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("Flick-it")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    path.append(.settings)
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel(Text("Settings"))
            }
        }
        .sheet(item: $pickerSheet, onDismiss: pushPendingItem) { sheet in
            pickerView(for: sheet)
        }
        .overlay {
            if loadingID != nil {
                preparingOverlay
            }
        }
        .alert("Couldn't Open That Item", isPresented: $showsLoadError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(loadError ?? "")
        }
    }

    private var macHeader: some View {
        let mac = model.selectedMac
        let name = mac?.name ?? "No Mac selected"
        let isOnline = mac?.isOnline ?? false
        let status: String = mac == nil ? "Pair or choose a Mac" : (isOnline ? "Online" : "Looking for it on Wi-Fi…")
        let pairedMacs = model.macs.filter(\.isPaired)

        return Menu {
            Section("Paired Macs") {
                ForEach(pairedMacs) { row in
                    Button {
                        model.selectedMacID = row.id
                    } label: {
                        if row.id == model.selectedMacID {
                            Label(row.name, systemImage: "checkmark")
                        } else {
                            Text(row.isOnline ? row.name : "\(row.name) (searching)")
                        }
                    }
                }
            }
            Button {
                path.append(.macs)
            } label: {
                Label("Manage Macs", systemImage: "laptopcomputer")
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "laptopcomputer")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 48, height: 48)
                    .background(Color.accentColor.opacity(0.15), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sending to")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(name)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Circle()
                            .fill(isOnline ? Color.green : Color.secondary)
                            .frame(width: 8, height: 8)
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(14)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .accessibilityLabel(Text("Sending to \(name), \(status)"))
        .accessibilityHint(Text("Switch Macs or manage them."))
    }

    private var aimingRow: some View {
        let calibrated = model.calibration != nil
        let title: String = calibrated ? "Tilt and swipe aim" : "Swipe angle aims"
        let symbol = calibrated ? "scope" : "hand.draw"
        return HStack {
            Label(title, systemImage: symbol)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer()
            if !calibrated {
                Button("Calibrate") { showsCalibration = true }
                    .font(.footnote.weight(.semibold))
            }
        }
        .padding(.horizontal, 4)
        .sheet(isPresented: $showsCalibration) {
            CalibrationView(model: model, skipTitle: "Cancel") {
                showsCalibration = false
            }
        }
    }

    private var preparingOverlay: some View {
        ZStack {
            Color.black.opacity(0.25)
                .ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView()
                    .controlSize(.large)
                Text("Preparing…")
                    .font(.headline)
                Text("Large videos can take a moment.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("Cancel", role: .cancel) {
                    loadingID = nil
                }
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .padding(40)
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }

    // MARK: Pickers

    @ViewBuilder
    private func pickerView(for sheet: PickerSheet) -> some View {
        switch sheet {
        case .photo:
            PhotoPicker(onOutcome: handle)
                .ignoresSafeArea()
        case .document:
            DocumentPicker(onOutcome: handle)
                .ignoresSafeArea()
        case .link:
            NavigationStack {
                LinkEntryView(
                    onNext: { url in present(ItemLoader.prepareLink(url)) },
                    onCancel: { pickerSheet = nil }
                )
            }
        }
    }

    private func handle(_ outcome: PickerOutcome) {
        switch outcome {
        case .cancelled:
            pickerSheet = nil
        case .loading(let id):
            loadingID = id
            pickerSheet = nil
        case .picked(let id, let staged):
            guard id == loadingID else {
                staged.discardFiles()
                return
            }
            loadingID = nil
            present(staged)
        case .failed(let id, let message):
            guard id == loadingID else { return }
            loadingID = nil
            loadError = message
            showsLoadError = true
        }
    }

    /// Pushes the flick screen, waiting for an open sheet to close first.
    private func present(_ staged: StagedItem) {
        if pickerSheet == nil {
            path.append(.flick(staged))
        } else {
            pendingItem = staged
            pickerSheet = nil
        }
    }

    private func pushPendingItem() {
        guard let staged = pendingItem else { return }
        pendingItem = nil
        path.append(.flick(staged))
    }

    // MARK: Navigation

    @ViewBuilder
    private func destination(for route: Route) -> some View {
        switch route {
        case .flick(let staged):
            FlickScreen(model: model, item: staged.item, preview: staged.preview) {
                path.removeAll()
            }
        case .macs:
            MacPickerView(model: model)
                .navigationTitle("Macs")
        case .settings:
            SettingsView(model: model)
        }
    }

    private func pathChanged(from old: [Route], to new: [Route]) {
        // Delete the temporary copy once its flick screen is closed. The back button is hidden
        // while sending; if something still is, the copy stays and launch cleanup removes it.
        for route in old where !new.contains(route) {
            if case .flick(let staged) = route, !model.isBusy {
                staged.discardFiles()
            }
        }
        refreshOnboarding()
    }

    // MARK: Onboarding

    private var hasPairedMac: Bool {
        model.macs.contains(where: \.isPaired)
    }

    /// Back to onboarding when the last Mac is forgotten, but only once back at the root,
    /// so Manage Macs isn't yanked away mid-edit.
    private func refreshOnboarding() {
        if !hasPairedMac && path.isEmpty && !showOnboarding {
            showOnboarding = true
        }
    }

    private func finishOnboarding() {
        onboardingDone = true
        showOnboarding = false
    }

    private var cannotSendReason: String? {
        guard !model.canSend else { return nil }
        if let mac = model.selectedMac {
            if !mac.isPaired { return "Pair with \(mac.name) before sending to it." }
            return "\(mac.name) isn't on the network. Open Flick-it on the Mac and keep both devices on the same Wi-Fi."
        }
        if hasPairedMac { return "Choose a Mac to send to." }
        return "Pair a Mac to start flicking."
    }
}

// MARK: - Onboarding

private struct OnboardingView: View {
    private enum Step {
        case welcome
        case pair
        case calibrate
    }

    let model: SenderModel
    let onFinish: () -> Void

    @State private var step: Step = .welcome

    var body: some View {
        Group {
            switch step {
            case .welcome:
                welcome
            case .pair:
                pair
            case .calibrate:
                CalibrationView(model: model, onFinish: onFinish)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: step)
        .toolbar(.hidden, for: .navigationBar)
    }

    private var welcome: some View {
        VStack(spacing: 24) {
            Spacer()
            Image(systemName: "laptopcomputer.and.iphone")
                .font(.system(size: 72, weight: .light))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            VStack(spacing: 12) {
                Text("Flick-it")
                    .font(.largeTitle.bold())
                Text("Flick photos, videos, documents and links from your iPhone onto your Mac's screen, right where you aim.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Spacer()
            Button {
                step = .pair
            } label: {
                Text("Get Started").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(24)
    }

    private var pair: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                Text("Pair Your Mac")
                    .font(.title2.bold())
                Text("On your Mac, click the Flick-it icon in the menu bar and choose Pair New Device. Then tap Pair next to your Mac below.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 24)
            .padding(.top, 24)
            .padding(.bottom, 8)

            MacPickerView(model: model)

            Button {
                if model.calibration == nil {
                    step = .calibrate
                } else {
                    onFinish()
                }
            } label: {
                Text("Continue").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!model.macs.contains(where: \.isPaired))
            .padding(24)
        }
        .background(Color(uiColor: .systemGroupedBackground))
    }
}

// MARK: - Pieces

private struct ContentButton: View {
    let title: String
    let subtitle: String
    let symbol: String
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Image(systemName: symbol)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(Color.accentColor.gradient, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 88)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.45)
    }
}
