import CryptoKit
import Foundation
import Network

/// The phone side (also used by the Share Extension and the CLI): pairs with a Mac and sends items.
public actor FlickSender {
    /// Opens a connection to the Mac for a send, avoiding a route that just failed if it can.
    typealias Connector = @Sendable (DiscoveredMac, _ avoiding: SendRoute?) async throws -> (channel: any RecordChannel, route: SendRoute)

    private let identityStore: any IdentityStore
    private let trust: any TrustStore
    private let deviceName: String
    private let connector: Connector
    private var identity: PrivateKey?

    /// A send whose connection drops gets one more connection, which resumes where it stopped.
    static let maxAttempts = 2

    public init(identity: any IdentityStore, trust: any TrustStore, deviceName: String) {
        self.init(identity: identity, trust: trust, deviceName: deviceName) { mac, avoiding in
            let routed = try await RouteRacer.connect(to: mac, avoiding: avoiding)
            return (routed.channel, routed.route)
        }
    }

    init(identity: any IdentityStore, trust: any TrustStore, deviceName: String, connector: @escaping Connector) {
        self.identityStore = identity
        self.trust = trust
        self.deviceName = deviceName
        self.connector = connector
    }

    /// Connects in pair mode. The Mac must have pairing armed. On return, show `session.code`.
    public func beginPairing(with mac: DiscoveredMac) async throws -> PairingSession {
        let key = try loadIdentity()
        let channel = MessageChannel(try await NetworkRecordChannel.connect(to: mac.endpoint))
        do {
            return try await Initiator(channel: channel, identity: key, deviceName: deviceName).beginPairing(trust: trust)
        } catch {
            channel.close()
            throw error
        }
    }

    /// Sends one item to a paired Mac. Hashes files first, then connects, then streams.
    @discardableResult
    public func send(
        _ item: OutgoingItem, to mac: DiscoveredMac, landing: NormalizedPoint, velocity: Vector2,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws -> SendReport {
        try await send([item], to: mac, landing: landing, velocity: velocity, progress: progress)
    }

    /// Sends several items with one flick, one after another over a single connection. Each lands
    /// slightly offset from the one before, so they fan into a stack around the aimed point.
    ///
    /// If the connection drops (a weak Wi-Fi network, a route that went away), the send connects
    /// once more, on the other route when there is one, skips the items that already landed and
    /// resumes the interrupted one from the Mac's partial file (D30).
    @discardableResult
    public func send(
        _ items: [OutgoingItem], to mac: DiscoveredMac, landing: NormalizedPoint, velocity: Vector2,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws -> SendReport {
        guard !items.isEmpty else { return SendReport(route: .wifi, bytes: 0, seconds: 0, attempts: 0) }
        let key = try loadIdentity()
        guard let peer = pinnedPeer(for: mac) else { throw FlickError.notPaired }
        let count = items.count

        progress(TransferProgress(phase: .preparing, sentBytes: 0, totalBytes: 0, itemIndex: 0, itemCount: count))
        let prepared = try await Task.detached(priority: .userInitiated) { try items.map(PreparedItem.prepare) }.value
        let totalBytes = prepared.reduce(Int64(0)) { $0 + $1.size }

        let started = ContinuousClock.now
        var next = 0
        var attempt = 0
        var failedRoute: SendRoute?
        while true {
            attempt += 1
            try Task.checkCancellation()
            progress(TransferProgress(phase: .connecting, sentBytes: 0, totalBytes: prepared[next].size, itemIndex: next, itemCount: count))
            let route: SendRoute
            let channel: MessageChannel
            do {
                let opened = try await connector(mac, failedRoute)
                route = opened.route
                channel = MessageChannel(opened.channel)
            } catch {
                if Task.isCancelled { throw FlickError.cancelled }
                DebugLog.write("send", "connect failed, attempt \(attempt): \(error.localizedDescription)")
                throw error
            }
            DebugLog.write("send", "connected via \(route.rawValue), attempt \(attempt), \(count) item(s), \(totalBytes) B")
            let initiator = Initiator(channel: channel, identity: key, deviceName: deviceName)
            // A pending network read ignores task cancellation, so cancelling closes the connection.
            // The Mac keeps its partial file and a later send resumes from it.
            do {
                try await withTaskCancellationHandler {
                    try await initiator.openSession(expected: peer)
                    while next < count {
                        try Task.checkCancellation()
                        let index = next
                        let isLast = index == count - 1
                        try await initiator.transfer(
                            prepared[index], landing: Self.fanned(landing, index: index), velocity: velocity
                        ) { step in
                            var step = step
                            step.itemIndex = index
                            step.itemCount = count
                            // Only the last item's landing ends the flick.
                            if step.phase == .landed, !isLast { step.phase = .sending }
                            progress(step)
                        }
                        next = index + 1
                    }
                } onCancel: {
                    channel.close()
                }
                channel.close()
                let seconds = started.duration(to: .now).timeInterval
                FlickLog.transfer.notice("Sent \(count, privacy: .public) item(s), \(totalBytes, privacy: .public) B via \(route.rawValue, privacy: .public) in \(String(format: "%.2f", seconds), privacy: .public) s, attempt \(attempt, privacy: .public)")
                return SendReport(route: route, bytes: totalBytes, seconds: seconds, attempts: attempt)
            } catch {
                channel.close()
                if Task.isCancelled { throw FlickError.cancelled }
                DebugLog.write("send", "dropped at item \(next + 1) of \(count): \(error.localizedDescription)")
                guard attempt < Self.maxAttempts, Self.isWorthRetrying(error) else { throw error }
                FlickLog.transfer.notice("Connection via \(route.rawValue, privacy: .public) dropped at item \(next + 1, privacy: .public) of \(count, privacy: .public); connecting again to resume")
                failedRoute = route
            }
        }
    }

    /// Only a lost connection is worth another try; a refusal or a bad item would fail again.
    static func isWorthRetrying(_ error: Error) -> Bool {
        switch error as? FlickError {
        case .connectionFailed, .connectionClosed, .timedOut: true
        default: false
        }
    }

    /// Landing point for the n-th item of a batch: a small diagonal offset per item, wrapping
    /// after eight so a big batch stays a stack instead of walking off the screen.
    static func fanned(_ point: NormalizedPoint, index: Int) -> NormalizedPoint {
        guard index > 0 else { return point }
        let step = Double(index % 8)
        let layer = Double(index / 8)
        return NormalizedPoint(x: point.x + 0.02 * step - 0.01 * layer, y: point.y + 0.025 * step + 0.01 * layer).clamped
    }

    /// The pinned peer for a discovered Mac: by fingerprint from the TXT record, else by name.
    /// The handshake still checks the Mac's actual key against this pin.
    func pinnedPeer(for mac: DiscoveredMac) -> TrustedPeer? {
        if let fingerprint = mac.fingerprint {
            return trust.peer(fingerprint: fingerprint)
        }
        return (try? trust.peers())?.first { $0.name == mac.name }
    }

    private func loadIdentity() throws -> PrivateKey {
        if let identity { return identity }
        do {
            let key = try identityStore.loadOrCreate()
            identity = key
            return key
        } catch let error as FlickError {
            throw error
        } catch {
            throw FlickError.keyStore(error.localizedDescription)
        }
    }
}

/// Finds Macs advertising `_flickit._tcp`.
public final class FlickBrowser: Sendable {
    public init() {}

    /// Starts browsing; yields the full list whenever it changes. Browsing stops when the
    /// consumer stops iterating. If iOS fails the browse (Wi-Fi power-save, an interface change),
    /// it restarts by itself and keeps the last list instead of blanking it.
    public func discover() -> AsyncStream<[DiscoveredMac]> {
        AsyncStream { continuation in
            let session = BrowseSession(continuation: continuation)
            continuation.onTermination = { _ in session.stop() }
            session.start()
        }
    }

    static func mac(from result: NWBrowser.Result) -> DiscoveredMac? {
        guard case let .service(rawName, _, _, _) = result.endpoint else { return nil }
        // Bonjour names come from anyone on the network: strip bidi overrides and controls
        // so a lookalike can't pose as your Mac in the picker. The endpoint keeps the raw name.
        let name = Initiator.cleanName(rawName)
        var fingerprint: String?
        var os = ReceiverOS.unknown
        if case let .bonjour(txt) = result.metadata {
            if let fp = txt["fp"], Fingerprint.isWellFormed(fp) { fingerprint = fp }
            os = ReceiverOS(txtValue: txt["os"])
        }
        let direct = result.interfaces.first(where: FlickNetwork.isDirectLink)
        return DiscoveredMac(name: name, fingerprint: fingerprint, endpoint: result.endpoint, directInterface: direct, os: os)
    }

    /// One entry per Mac. With peer-to-peer browsing the same Mac can be reported once per
    /// interface (Wi-Fi and the direct link); those sightings are merged by name.
    static func macs(from results: Set<NWBrowser.Result>) -> [DiscoveredMac] {
        var byName: [String: DiscoveredMac] = [:]
        // Wi-Fi sightings first, so the merged entry keeps a plain endpoint for the Wi-Fi route.
        let isDirect = { (result: NWBrowser.Result) in result.interfaces.contains(where: FlickNetwork.isDirectLink) }
        let ordered = results.sorted { !isDirect($0) && isDirect($1) }
        for result in ordered {
            guard let mac = mac(from: result) else { continue }
            byName[mac.name] = byName[mac.name].map { $0.merged(with: mac) } ?? mac
        }
        return byName.values.sorted { $0.name < $1.name }
    }
}

/// One self-healing Bonjour browse. All state lives on `queue`.
private final class BrowseSession: @unchecked Sendable {
    private let queue = DispatchQueue(label: "flickit.browser")
    private let continuation: AsyncStream<[DiscoveredMac]>.Continuation
    private var browser: NWBrowser?
    private var stopped = false
    private static let restartDelay: TimeInterval = 1

    init(continuation: AsyncStream<[DiscoveredMac]>.Continuation) {
        self.continuation = continuation
    }

    func start() {
        queue.async { self.startOnQueue() }
    }

    func stop() {
        queue.async {
            self.stopped = true
            self.browser?.cancel()
            self.browser = nil
        }
    }

    private func startOnQueue() {
        guard !stopped, browser == nil else { return }
        let browser = NWBrowser(
            for: .bonjourWithTXTRecord(type: FlickService.type, domain: nil),
            using: FlickNetwork.browserParameters()
        )
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            self?.continuation.yield(FlickBrowser.macs(from: results))
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            guard let self, case .failed = state else { return }
            // Runs on `queue`. Replace the failed browser; the consumer keeps its last list.
            browser?.cancel()
            if self.browser === browser { self.browser = nil }
            self.queue.asyncAfter(deadline: .now() + Self.restartDelay) { self.startOnQueue() }
        }
        self.browser = browser
        browser.start(queue: queue)
    }
}
