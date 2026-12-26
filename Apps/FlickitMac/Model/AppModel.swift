import AppKit
import FlickCore
import Observation
import OSLog

/// The Mac app's state. Owns the receiver and the desk, and turns receiver events into UI state.
/// Views read this and call its methods; they never talk to FlickCore directly.
@MainActor
@Observable
final class AppModel {
    enum PairingState: Equatable {
        case idle
        /// Waiting for a phone to start pairing.
        case armed(until: Date)
        /// A phone connected; both screens show `request.code`.
        case comparing(PairingRequest)
        case succeeded(peerName: String)
        case failed(message: String)
    }

    struct Toast: Identifiable, Equatable {
        enum State: Equatable {
            case awaitingDecision
            case receiving
            case landed
            case failed(String)
        }

        let id: UUID
        var title: String
        var subtitle: String
        var kind: ItemKind
        var state: State
        /// 0...1
        var progress: Double
    }

    struct Settings: Codable, Equatable {
        var autoAccept = true
        var maxItemGB: Double = 8
        var showToasts = true
        var hotKeyEnabled = true
    }

    private(set) var isListening = false
    private(set) var statusMessage: String?
    private(set) var pairing: PairingState = .idle
    private(set) var trustedPeers: [TrustedPeer] = []
    private(set) var toasts: [Toast] = []
    private(set) var isDeskVisible = true
    private(set) var deskCount = 0

    var settings: Settings {
        didSet { settingsChanged(from: oldValue) }
    }

    let desk: DeskController
    let receivedFolder: URL
    let deviceName: String

    private let receiver: FlickReceiver
    private let trust: any TrustStore
    private var eventTask: Task<Void, Never>?
    private var lastLinkOpened = Date.distantPast
    /// Flicked links reuse one browser tab, so the previous page stops (D42).
    private let linkOpener = LinkOpener()
    private static let linkOpenInterval: TimeInterval = 3
    private static let settingsKey = "settings.v1"
    /// Logs kinds, sizes and IDs only. Never file names, links, codes in release, or content.
    private let log = Logger(subsystem: FlickBundle.logSubsystem, category: "Receiver")

    #if DEBUG
    /// Debug builds only: launch with `-FlickitTestAutoPair YES` to arm pairing and auto-confirm
    /// codes, so the CLI harness can pair without clicks. Compiled out of Release builds.
    /// Read from this launch's arguments only, never from saved or global defaults, so a stray
    /// stored value can't turn an everyday Debug build into "pair with anyone".
    private let testAutoPair = ProcessInfo.processInfo.arguments.contains("-FlickitTestAutoPair")
    #endif

    init() {
        let support = URL.applicationSupportDirectory.appending(path: "Flick-it", directoryHint: .isDirectory)
        let identity = KeychainIdentityStore(service: FlickBundle.service("mac.identity"), fallbackDirectory: support)
        let trust = KeychainTrustStore(service: FlickBundle.service("mac.trust"), fallbackDirectory: support)
        let folder = URL.downloadsDirectory.appending(path: "Flick-it", directoryHint: .isDirectory)
        let partials = URL.cachesDirectory.appending(path: "Partials", directoryHint: .isDirectory)
        let name = Host.current().localizedName ?? "Mac"
        let loaded = Self.loadSettings()

        self.settings = loaded
        self.trust = trust
        self.receivedFolder = folder
        self.deviceName = name
        self.desk = DeskController()
        self.receiver = FlickReceiver(
            identity: identity,
            trust: trust,
            settings: ReceiverSettings(
                autoAccept: loaded.autoAccept,
                maxItemBytes: Self.bytes(fromGB: loaded.maxItemGB),
                deviceName: name
            ),
            storage: ReceivedStorage(folder: folder, partials: partials)
        )
        desk.onChange = { [weak self] count in self?.deskCount = count }
    }

    // MARK: Lifecycle

    func start() {
        guard eventTask == nil else { return }
        // A receiver with no windows must not be quit by macOS for looking idle.
        ProcessInfo.processInfo.disableAutomaticTermination("Flick-it listens for items from paired devices")
        ProcessInfo.processInfo.disableSuddenTermination()
        requestLocalNetworkAccess()
        reloadPeers()
        let events = receiver.events
        eventTask = Task { [weak self] in
            for await event in events {
                self?.handle(event)
            }
        }
        Task {
            do {
                try await receiver.start()
                #if DEBUG
                if testAutoPair {
                    log.notice("TEST MODE: pairing armed with auto-confirm")
                    pairing = .armed(until: Date().addingTimeInterval(3600))
                    await receiver.armPairing(for: .seconds(3600))
                }
                #endif
            } catch {
                statusMessage = error.localizedDescription
                log.error("Receiver failed to start: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// macOS 15 and later only ask for Local Network access when an app reaches out to the local
    /// network. A listener alone never triggers the prompt and is silently cut off from other
    /// devices, while connections from this Mac still work (Docs/DECISIONS.md D18). A short Bonjour
    /// browse for our own service type triggers the prompt once; after "Allow" it never shows again.
    private func requestLocalNetworkAccess() {
        let stream = FlickBrowser().discover()
        let probe = Task { for await _ in stream {} }
        Task {
            try? await Task.sleep(for: .seconds(15))
            probe.cancel()
        }
        log.notice("Requested Local Network access with a short Bonjour browse")
    }

    // MARK: Pairing

    func armPairing() {
        pairing = .armed(until: Date().addingTimeInterval(120))
        Task { await receiver.armPairing(for: .seconds(120)) }
    }

    func cancelPairing() {
        if case .comparing(let request) = pairing {
            Task { await receiver.confirmPairing(request.id, matches: false) }
        }
        pairing = .idle
        Task { await receiver.disarmPairing() }
    }

    func confirmPairing(matches: Bool) {
        guard case .comparing(let request) = pairing else { return }
        Task { await receiver.confirmPairing(request.id, matches: matches) }
        if !matches {
            pairing = .failed(message: "Pairing cancelled. Nothing was saved.")
        }
    }

    func dismissPairingResult() {
        switch pairing {
        case .succeeded, .failed: pairing = .idle
        default: break
        }
    }

    func forget(_ peer: TrustedPeer) {
        try? trust.remove(id: peer.id)
        reloadPeers()
    }

    // MARK: Offers

    func decide(offerID: UUID, accept: Bool) {
        Task { await receiver.decide(offer: offerID, accept: accept) }
        if accept {
            updateToast(offerID) { $0.state = .receiving }
        } else {
            removeToast(offerID)
        }
    }

    func dismissToast(_ id: UUID) {
        removeToast(id)
    }

    // MARK: Desk

    func toggleDesk() {
        setDeskVisible(!isDeskVisible)
    }

    func setDeskVisible(_ visible: Bool) {
        isDeskVisible = visible
        desk.setVisible(visible)
    }

    func clearDesk() {
        desk.clear()
    }

    func openReceivedFolder() {
        try? FileManager.default.createDirectory(at: receivedFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(receivedFolder)
    }

    // MARK: Event handling

    private func handle(_ event: ReceiverEvent) {
        switch event {
        case .listening(let port):
            isListening = true
            statusMessage = nil
            log.notice("Listening on port \(port, privacy: .public)")
        case .stopped(let error):
            isListening = false
            statusMessage = error?.localizedDescription
        case .pairingArmed(let until):
            if case .comparing = pairing { break }
            pairing = .armed(until: until)
        case .pairingDisarmed:
            if case .armed = pairing { pairing = .idle }
        case .pairingRequested(let request):
            pairing = .comparing(request)
            NSApp.activate(ignoringOtherApps: true)
            #if DEBUG
            if testAutoPair {
                log.notice("TEST MODE: auto-confirming pairing code \(request.code, privacy: .public)")
                confirmPairing(matches: true)
            }
            #endif
        case .pairingFinished(_, let result):
            switch result {
            case .success(let peer):
                pairing = .succeeded(peerName: peer.name)
                reloadPeers()
                log.notice("Paired with device fp=\(peer.fingerprint, privacy: .public)")
                #if DEBUG
                if testAutoPair {
                    pairing = .armed(until: Date().addingTimeInterval(3600))
                    Task { await receiver.armPairing(for: .seconds(3600)) }
                }
                #endif
            case .failure(let error):
                pairing = .failed(message: error.localizedDescription)
                log.notice("Pairing failed: \(error.localizedDescription, privacy: .public)")
            }
        case .offerReceived(let offer):
            let toast = Toast(
                id: offer.id,
                title: offer.name,
                subtitle: "From \(offer.peerName)",
                kind: offer.kind,
                state: settings.autoAccept ? .receiving : .awaitingDecision,
                progress: 0
            )
            if settings.showToasts || !settings.autoAccept {
                toasts.append(toast)
            }
        case .progress(let id, let received, let total):
            let fraction = total > 0 ? Double(received) / Double(total) : 1
            updateToast(id) { $0.progress = fraction }
        case .itemReceived(let item):
            log.notice("Landed \(item.kind.rawValue, privacy: .public) id=\(item.id.uuidString, privacy: .public) bytes=\(item.size, privacy: .public) at (\(item.landing.x, privacy: .public), \(item.landing.y, privacy: .public))")
            updateToast(item.id) {
                $0.state = .landed
                $0.progress = 1
            }
            scheduleToastRemoval(item.id, after: .seconds(2))
            if !isDeskVisible { setDeskVisible(true) }
            desk.land(DeskItem(item))
            // At most one automatic tab every few seconds, so a paired device can't flood the
            // browser. Extra links still land as cards and open with a double-click.
            if let link = item.link, Self.isWebLink(link), Date().timeIntervalSince(lastLinkOpened) >= Self.linkOpenInterval {
                lastLinkOpened = Date()
                linkOpener.open(link)
            }
        case .transferFailed(let id, let error):
            log.notice("Transfer \(id.uuidString, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            updateToast(id) { $0.state = .failed(error.localizedDescription) }
            scheduleToastRemoval(id, after: .seconds(5))
        }
    }

    // MARK: Helpers

    /// Second check on top of FlickCore's LinkPolicy: only http and https ever reach NSWorkspace.
    static func isWebLink(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    private func reloadPeers() {
        trustedPeers = ((try? trust.peers()) ?? []).sorted { $0.pairedAt > $1.pairedAt }
    }

    private func updateToast(_ id: UUID, _ change: (inout Toast) -> Void) {
        guard let index = toasts.firstIndex(where: { $0.id == id }) else { return }
        change(&toasts[index])
    }

    private func removeToast(_ id: UUID) {
        toasts.removeAll { $0.id == id }
    }

    private func scheduleToastRemoval(_ id: UUID, after delay: Duration) {
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            self?.removeToast(id)
        }
    }

    private func settingsChanged(from old: Settings) {
        guard settings != old else { return }
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: Self.settingsKey)
        }
        let receiverSettings = ReceiverSettings(
            autoAccept: settings.autoAccept,
            maxItemBytes: Self.bytes(fromGB: settings.maxItemGB),
            deviceName: deviceName
        )
        Task { await receiver.update(settings: receiverSettings) }
    }

    private static func loadSettings() -> Settings {
        guard let data = UserDefaults.standard.data(forKey: settingsKey),
              let settings = try? JSONDecoder().decode(Settings.self, from: data) else {
            return Settings()
        }
        return settings
    }

    private static func bytes(fromGB gb: Double) -> Int64 {
        let clamped = min(max(gb, 0.1), 64)
        return Int64(clamped * 1024 * 1024 * 1024)
    }
}
