import Foundation
import FlickCore
import Network
import Observation
import OSLog

/// State for the sending side. Shared by the iOS app and the Share Extension.
/// Views read this and call its methods; they never talk to FlickCore directly.
@MainActor
@Observable
final class SenderModel {
    enum Context {
        case app
        case shareExtension
    }

    struct MacRow: Identifiable, Equatable {
        /// Fingerprint when paired, otherwise the Bonjour name.
        let id: String
        let name: String
        let isPaired: Bool
        let isOnline: Bool
    }

    enum PairingState: Equatable {
        case idle
        case connecting(macName: String)
        /// Both screens show `code`; the user compares them.
        case comparing(code: String, macName: String)
        /// This side confirmed; waiting for the Mac user.
        case waitingForMac(macName: String)
        case succeeded(macName: String)
        case failed(String)
    }

    enum TransferState: Equatable {
        case idle
        case active(TransferProgress)
        case landed(itemName: String)
        case failed(String)
    }

    private(set) var macs: [MacRow] = []
    private(set) var pairing: PairingState = .idle
    private(set) var transfer: TransferState = .idle

    var selectedMacID: String? {
        didSet {
            defaults.set(selectedMacID, forKey: Keys.selectedMac)
            // A finished result belongs to the computer it went to; switching starts afresh.
            if selectedMacID != oldValue, !isBusy { resetTransfer() }
        }
    }

    var calibration: AimCalibration? {
        didSet {
            saveCalibration()
            persistAim()
        }
    }

    /// Multiplies the default tilt gains. 0.5...2.
    var aimSensitivity: Double {
        didSet {
            defaults.set(aimSensitivity, forKey: Keys.sensitivity)
            persistAim()
        }
    }

    var deviceName: String {
        didSet { defaults.set(deviceName, forKey: Keys.deviceName) }
    }

    /// Hold the card and flick your wrist to send (on by default). The swipe always works.
    var motionFlickEnabled: Bool {
        didSet {
            defaults.set(motionFlickEnabled, forKey: Keys.motionFlick)
            persistAim()
        }
    }

    /// How the last landed send went: route, size, time. Nil after a failure.
    private(set) var lastReport: SendReport?
    /// The computer the last send went to. The result names this one, not whatever is selected now.
    private(set) var lastTargetName: String?
    /// What the last failed send points to, when it is a connection problem the doctor can explain.
    /// Nil for success, for a failure that is not about reaching the computer, and while idle.
    private(set) var diagnosis: ConnectionDiagnosis?
    /// The OS of the computer the last send went to, as advertised now or remembered from before.
    private(set) var lastTargetOS: ReceiverOS = .unknown

    var selectedMac: MacRow? {
        macs.first { $0.id == selectedMacID }
    }

    /// True when the selected Mac is paired. Bonjour visibility is not required: the phone's list
    /// can blank out for seconds (app switching, Wi-Fi power-save) while the Mac is fine, and the
    /// connection finds the Mac by name anyway. A Mac that is really gone fails with a clear error.
    var canSend: Bool {
        selectedMac?.isPaired ?? false
    }

    var isBusy: Bool {
        if case .active = transfer { return true }
        return false
    }

    let context: Context

    private let sender: FlickSender
    private let trust: any TrustStore
    private let browser = FlickBrowser()
    private let defaults = UserDefaults.standard
    /// Calibration, sensitivity and the wrist-flick switch, shared with the other target through
    /// the keychain group, so the share sheet aims like the app (D31).
    private let aimStore: SharedAimStore
    private var discovered: [DiscoveredMac] = []
    /// When each Mac (row ID) was last in the browse results, and how to reach it.
    private var lastSeen: [String: (mac: DiscoveredMac, at: Date)] = [:]
    /// A Mac missing from the list for less than this still counts as online.
    private static let onlineGrace: TimeInterval = 60
    private var discoveryTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var pairingSession: PairingSession?
    private var currentSend: Task<SendReport, Error>?

    private enum Keys {
        static let selectedMac = "selectedMac"
        static let calibration = "calibration.v1"
        static let sensitivity = "aimSensitivity"
        static let deviceName = "deviceName"
        static let motionFlick = "motionFlickEnabled"
        /// Paired computers' OS by fingerprint, so the doctor knows it while the computer is not visible.
        static let peerOS = "peerOS.v1"
    }

    init(context: Context) {
        self.context = context
        // The app and the extension share one keychain group (team prefix + <bundle prefix>.shared,
        // injected through Info.plist), so the share sheet reuses the app's identity and pairings.
        // If a build lacks the entitlement, each gets its own keychain and pairs separately (D10).
        let group = Bundle.main.object(forInfoDictionaryKey: "FlickitKeychainGroup") as? String
        let accessGroup = (group?.hasPrefix("$(") == false && group?.isEmpty == false) ? group : nil
        let identity = KeychainIdentityStore(service: FlickBundle.service("ios.identity"), accessGroup: accessGroup)
        let trust = KeychainTrustStore(service: FlickBundle.service("ios.trust"), accessGroup: accessGroup)
        let name = UserDefaults.standard.string(forKey: Keys.deviceName)
            ?? (context == .app ? "iPhone" : "iPhone (Share)")

        self.trust = trust
        self.deviceName = name
        self.sender = FlickSender(identity: identity, trust: trust, deviceName: name)
        self.aimStore = SharedAimStore(service: FlickBundle.service("ios.aim"), accessGroup: accessGroup)
        self.selectedMacID = defaults.string(forKey: Keys.selectedMac)
        let shared = aimStore.load()
        if let shared {
            self.calibration = shared.calibration
            self.aimSensitivity = shared.sensitivity
            self.motionFlickEnabled = shared.motionFlick
        } else {
            let storedSensitivity = defaults.double(forKey: Keys.sensitivity)
            self.aimSensitivity = storedSensitivity == 0 ? 1 : storedSensitivity
            self.motionFlickEnabled = defaults.object(forKey: Keys.motionFlick) as? Bool ?? true
            if let data = defaults.data(forKey: Keys.calibration) {
                self.calibration = try? JSONDecoder().decode(AimCalibration.self, from: data)
            }
        }
        // First run after the update: the app copies its existing settings into the shared item.
        if shared == nil, context == .app { persistAim() }
        rebuildRows()
        #if DEBUG
        // Debug builds only: `-FlickitForgetMacs` clears every saved Mac (a clean slate for testing,
        // since a reinstall keeps the keychain).
        if ProcessInfo.processInfo.arguments.contains("-FlickitForgetMacs") {
            for peer in (try? trust.peers()) ?? [] { try? trust.remove(id: peer.id) }
            selectedMacID = nil
            rebuildRows()
        }
        if context == .app, ProcessInfo.processInfo.arguments.contains("-FlickitProbe") {
            Task { await runConnectivityProbe() }
        }
        #endif
    }

    #if DEBUG
    /// Debug builds only, launched with `-FlickitProbe` (for example from `xcrun devicectl`):
    /// finds the Mac and opens one pairing connection, then cancels it. Lets the Mac side be tested
    /// without anyone tapping the phone. Any reply, even "Pair New Device isn't open", proves the
    /// connection reached the Mac app; a timeout means it didn't. It first logs where the phone's
    /// internet goes (see `logPaths`).
    private func runConnectivityProbe() async {
        let log = Logger(subsystem: FlickBundle.logSubsystem, category: "Probe")
        await logPaths(log)
        startDiscovery()
        for _ in 0..<40 where discovered.isEmpty {
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard let mac = discovered.first else {
            log.notice("PROBE: no Mac discovered")
            return
        }
        log.notice("PROBE: connecting to \(mac.name, privacy: .public)")
        do {
            let session = try await sender.beginPairing(with: mac)
            log.notice("PROBE: reached the Mac app; pairing armed, code shown. Cancelling.")
            session.cancel()
        } catch {
            log.notice("PROBE: result \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Logs the path the system would give the phone's own internet traffic (a connection with no
    /// requirements; its first interface is the one used) next to the Wi-Fi path that flicks use.
    /// It only reads the system's path state and opens no connection. Useful when a VPN or a
    /// network without internet moves the default route off Wi-Fi (D19). (Written for the dropped
    /// Windows hotspot plan, D40 and D46.)
    private func logPaths(_ log: Logger) async {
        let monitors = [("internet", NWPathMonitor()), ("wifi", NWPathMonitor(requiredInterfaceType: .wifi))]
        for (_, monitor) in monitors { monitor.start(queue: .global(qos: .utility)) }
        try? await Task.sleep(for: .milliseconds(500))
        for (label, monitor) in monitors {
            let path = monitor.currentPath
            let via = path.availableInterfaces.map { "\($0.name) (\($0.type))" }.joined(separator: ", ")
            let line = "\(label) path \(path.status) via [\(via)]" + (path.isExpensive ? ", expensive" : "")
            log.notice("PROBE: \(line, privacy: .public)")
            monitor.cancel()
        }
    }
    #endif

    // MARK: Discovery

    func startDiscovery() {
        guard discoveryTask == nil else { return }
        DebugLog.write("discovery", "start (\(context == .app ? "app" : "share extension"))")
        let stream = browser.discover()
        discoveryTask = Task { [weak self] in
            for await list in stream {
                DebugLog.write("discovery", "visible: \(list.map { "\"\($0.name)\"" + ($0.directInterface != nil ? " (direct)" : "") }.joined(separator: ", "))")
                self?.discovered = list
                self?.rebuildRows()
            }
        }
        // Re-evaluate the grace period now and then, so a Mac that has really gone shows as offline.
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                self?.rebuildRows()
            }
        }
    }

    func stopDiscovery() {
        discoveryTask?.cancel()
        discoveryTask = nil
        refreshTask?.cancel()
        refreshTask = nil
    }

    // MARK: Pairing

    func pair(macID: String) {
        guard let mac = discoveredMac(for: macID) else {
            pairing = .failed("That Mac isn't visible right now. Make sure Flick-it is running on it.")
            return
        }
        pairing = .connecting(macName: mac.name)
        Task {
            do {
                let session = try await sender.beginPairing(with: mac)
                pairingSession = session
                pairing = .comparing(code: session.code, macName: mac.name)
            } catch {
                pairing = .failed(error.localizedDescription)
            }
        }
    }

    func confirmPairing(matches: Bool) {
        guard case .comparing(_, let macName) = pairing, let session = pairingSession else { return }
        if !matches {
            session.cancel()
            pairingSession = nil
            pairing = .failed("Pairing cancelled. Nothing was saved.")
            return
        }
        pairing = .waitingForMac(macName: macName)
        Task {
            do {
                let peer = try await session.confirm(matches: true)
                pairingSession = nil
                pairing = .succeeded(macName: peer.name)
                selectedMacID = peer.fingerprint
                rebuildRows()
            } catch {
                pairingSession = nil
                pairing = .failed(error.localizedDescription)
            }
        }
    }

    func cancelPairing() {
        pairingSession?.cancel()
        pairingSession = nil
        pairing = .idle
    }

    func dismissPairingResult() {
        switch pairing {
        case .succeeded, .failed: pairing = .idle
        default: break
        }
    }

    func forget(macID: String) {
        try? trust.remove(id: macID)
        forgetOS(of: macID)
        lastSeen[macID] = nil
        if selectedMacID == macID { selectedMacID = nil }
        rebuildRows()
    }

    // MARK: Sending

    /// Sends one item to the selected Mac. Returns true when it landed.
    @discardableResult
    func send(_ item: OutgoingItem, landing: NormalizedPoint, velocity: Vector2) async -> Bool {
        await send([item], landing: landing, velocity: velocity)
    }

    /// Sends everything with one flick (a multi-selection from the share sheet). They land as a
    /// small fanned stack around the aimed point.
    @discardableResult
    func send(_ items: [OutgoingItem], landing: NormalizedPoint, velocity: Vector2) async -> Bool {
        guard let id = selectedMacID, let mac = discoveredMac(for: id) else {
            DebugLog.write("send", "refused: no reachable computer selected")
            diagnosis = nil
            transfer = .failed("Pick a paired Mac that's online first.")
            return false
        }
        transfer = .active(TransferProgress(phase: .preparing, sentBytes: 0, totalBytes: 0))
        lastReport = nil
        lastTargetName = mac.name
        diagnosis = nil
        lastTargetOS = knownOS(of: mac)
        let live = discovered.contains { $0.name == mac.name }
        DebugLog.write("send", "start: \(items.count) item(s) to \"\(mac.name)\", in browse list \(live), direct link seen \(mac.directInterface != nil), os \(lastTargetOS.rawValue)")
        let sender = self.sender
        let work = Task { [weak self] in
            try await sender.send(items, to: mac, landing: landing, velocity: velocity) { progress in
                Task { @MainActor in
                    guard let self, case .active = self.transfer else { return }
                    // Progress hops arrive unordered; never let the bar run backwards.
                    if case .active(let current) = self.transfer,
                       current.phase == progress.phase, current.sentBytes > progress.sentBytes { return }
                    self.transfer = .active(progress)
                }
            }
        }
        currentSend = work
        defer { currentSend = nil }
        do {
            lastReport = try await work.value
            DebugLog.write("send", "landed on \"\(mac.name)\" via \(lastReport?.route.rawValue ?? "-") in \(String(format: "%.2f", lastReport?.seconds ?? 0)) s")
            transfer = .landed(itemName: items.count == 1 ? Self.displayName(of: items[0]) : "\(items.count) items")
            return true
        } catch FlickError.notPaired {
            DebugLog.write("send", "\"\(mac.name)\" says not paired")
            // The Mac no longer trusts this iPhone (it was forgotten there). Drop the stale pin so
            // the Mac shows "Pair" again; re-pairing still needs matching codes on both screens.
            try? trust.remove(id: id)
            lastSeen[id] = nil
            rebuildRows()
            diagnose(FlickError.notPaired, inBrowseList: live)
            transfer = .failed("\(mac.name) doesn't recognise this iPhone any more. Pair again from Manage Macs.")
            return false
        } catch {
            DebugLog.write("send", "failed to \"\(mac.name)\": \(work.isCancelled ? "cancelled" : error.localizedDescription)")
            diagnose(work.isCancelled ? FlickError.cancelled : error, inBrowseList: live)
            transfer = .failed(work.isCancelled ? FlickError.cancelled.localizedDescription : error.localizedDescription)
            return false
        }
    }

    /// Stops the send in progress. The Mac keeps the partial file, so a retry resumes.
    func cancelTransfer() {
        currentSend?.cancel()
    }

    func resetTransfer() {
        transfer = .idle
        diagnosis = nil
    }

    /// Aim input for a release, using the stored calibration and sensitivity.
    func aimInput(attitude: Attitude?, swipeVelocity: Vector2) -> AimInput {
        let sensitivity = min(max(aimSensitivity, 0.5), 2)
        return AimInput(
            attitude: attitude,
            calibration: calibration,
            swipeVelocity: swipeVelocity,
            gainX: 1.4 * sensitivity,
            gainY: 1.6 * sensitivity
        )
    }

    // MARK: Helpers

    /// Works out which connection problem a failed send points to and logs it. Runs while the
    /// transfer is still `.active`, so its last phase says whether the item was already on its way.
    private func diagnose(_ error: Error, inBrowseList: Bool) {
        var reachedTransfer = false
        if case .active(let progress) = transfer {
            reachedTransfer = progress.phase != .preparing && progress.phase != .connecting
        }
        let failure = SendFailure(error, reachedTransfer: reachedTransfer)
        let result = ConnectionDiagnosis.diagnose(inBrowseList: inBrowseList, failure: failure)
        diagnosis = result == .other ? nil : result
        DebugLog.write("doctor", "\(result): failure \(failure), in browse list \(inBrowseList), os \(lastTargetOS.rawValue), item on its way \(reachedTransfer)")
    }

    private func rememberOS(of mac: DiscoveredMac, paired: Bool) {
        // Paired computers only, so strangers' advertisements can't grow the stored list.
        guard paired, mac.os != .unknown, let fingerprint = mac.fingerprint else { return }
        var known = defaults.dictionary(forKey: Keys.peerOS) as? [String: String] ?? [:]
        guard known[fingerprint] != mac.os.rawValue else { return }
        known[fingerprint] = mac.os.rawValue
        defaults.set(known, forKey: Keys.peerOS)
    }

    private func forgetOS(of fingerprint: String) {
        guard var known = defaults.dictionary(forKey: Keys.peerOS) as? [String: String],
              known.removeValue(forKey: fingerprint) != nil else { return }
        defaults.set(known, forKey: Keys.peerOS)
    }

    /// The OS the computer advertises now, else the one remembered from an earlier sighting.
    private func knownOS(of mac: DiscoveredMac) -> ReceiverOS {
        if mac.os != .unknown { return mac.os }
        guard let fingerprint = mac.fingerprint,
              let stored = (defaults.dictionary(forKey: Keys.peerOS) as? [String: String])?[fingerprint] else { return .unknown }
        return ReceiverOS(txtValue: stored)
    }

    /// How to reach a row's Mac: in the live list, else where it was last seen, else (for a paired
    /// Mac) its Bonjour name, which the connection resolves when it starts. The handshake still
    /// checks the Mac's pinned key, so reaching the wrong machine by name can't fool it.
    private func discoveredMac(for rowID: String) -> DiscoveredMac? {
        if let live = discovered.first(where: { $0.fingerprint == rowID }) ?? discovered.first(where: { $0.name == rowID }) {
            return live
        }
        if let remembered = lastSeen[rowID]?.mac {
            return remembered
        }
        guard let peer = try? trust.peers().first(where: { $0.fingerprint == rowID }) else { return nil }
        return DiscoveredMac(
            name: peer.name, fingerprint: peer.fingerprint,
            endpoint: .service(name: peer.name, type: FlickService.type, domain: "local.", interface: nil)
        )
    }

    private func rebuildRows() {
        let peers = (try? trust.peers()) ?? []
        let peerPrints = Set(peers.map(\.fingerprint))
        let now = Date()
        var rows: [MacRow] = []
        var seen = Set<String>()

        for mac in discovered {
            let paired = mac.fingerprint.map { peerPrints.contains($0) } ?? false
            let id = paired ? mac.fingerprint! : mac.name
            lastSeen[id] = (mac, now)
            rememberOS(of: mac, paired: paired)
            guard seen.insert(id).inserted else { continue }
            rows.append(MacRow(id: id, name: mac.name, isPaired: paired, isOnline: true))
        }
        // Paired Macs missing from the list: still "online" for a short grace period, because the
        // phone's Bonjour list routinely blanks out for a few seconds while the Mac is fine.
        for peer in peers where !seen.contains(peer.fingerprint) {
            let recent = lastSeen[peer.fingerprint].map { now.timeIntervalSince($0.at) < Self.onlineGrace } ?? false
            rows.append(MacRow(id: peer.fingerprint, name: peer.name, isPaired: true, isOnline: recent))
        }
        macs = rows.sorted { ($0.isPaired ? 0 : 1, $0.name) < ($1.isPaired ? 0 : 1, $1.name) }

        if selectedMacID == nil || !macs.contains(where: { $0.id == selectedMacID }) {
            selectedMacID = macs.first(where: { $0.isPaired && $0.isOnline })?.id ?? macs.first(where: \.isPaired)?.id
        }
    }

    private func persistAim() {
        aimStore.save(AimPreferences(calibration: calibration, sensitivity: aimSensitivity, motionFlick: motionFlickEnabled))
    }

    private func saveCalibration() {
        if let calibration, let data = try? JSONEncoder().encode(calibration) {
            defaults.set(data, forKey: Keys.calibration)
        } else {
            defaults.removeObject(forKey: Keys.calibration)
        }
    }

    private static func displayName(of item: OutgoingItem) -> String {
        switch item {
        case .file(_, _, _, let name): name
        case .link(let url): url.host() ?? url.absoluteString
        }
    }
}
