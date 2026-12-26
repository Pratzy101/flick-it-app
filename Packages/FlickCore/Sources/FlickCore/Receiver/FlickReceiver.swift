import CryptoKit
import Foundation
import Network

/// The Mac side: advertises over Bonjour, accepts connections, runs pairing and transfers,
/// and reports everything through `events`.
public actor FlickReceiver: ResponderHost {
    public nonisolated let events: AsyncStream<ReceiverEvent>
    private let continuation: AsyncStream<ReceiverEvent>.Continuation

    private let identityStore: any IdentityStore
    private let trust: any TrustStore
    private let storage: ReceivedStorage
    private var settings: ReceiverSettings

    private var identity: PrivateKey?
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "flickit.receiver")
    private var connectionTasks: [UUID: Task<Void, Never>] = [:]
    private var connectionChannels: [UUID: NetworkRecordChannel] = [:]
    /// Which paired phone each encrypted session belongs to, by connection.
    private var sessionPeers: [UUID: String] = [:]
    private var restartTask: Task<Void, Never>?

    private var pairingArmedUntil: Date?
    private var pairingSlotTaken = false
    private var disarmTask: Task<Void, Never>?
    private var pairingWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var offerWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var partialsInUse: Set<String> = []
    private var connectionCounter = 0
    /// Cleared if the preferred port turns out to be taken.
    private var usePreferredPort = true

    static let maxConnections = 8
    static let offerDecisionTimeout: Duration = .seconds(60)

    /// False only in tests: listen without advertising over Bonjour.
    private let advertises: Bool

    public init(identity: any IdentityStore, trust: any TrustStore, settings: ReceiverSettings, storage: ReceivedStorage) {
        self.init(identity: identity, trust: trust, settings: settings, storage: storage, advertises: true)
    }

    init(identity: any IdentityStore, trust: any TrustStore, settings: ReceiverSettings, storage: ReceivedStorage, advertises: Bool) {
        self.identityStore = identity
        self.trust = trust
        self.settings = settings
        self.storage = storage
        self.advertises = advertises
        (events, continuation) = AsyncStream.makeStream(of: ReceiverEvent.self, bufferingPolicy: .unbounded)
    }

    // MARK: Lifecycle

    public func start() throws {
        guard listener == nil else { return }
        let key: PrivateKey
        do {
            key = try identity ?? identityStore.loadOrCreate()
        } catch let error as FlickError {
            throw error
        } catch {
            throw FlickError.keyStore(error.localizedDescription)
        }
        identity = key
        storage.removeStalePartials()

        // A fixed port first: on the owner's network, traffic from the iPhone to the random high
        // ports the system hands out never arrived, while a fixed lower port did (D19). Bonjour
        // advertises whichever port is in use, so the fallback still works for the phone.
        let listener: NWListener
        do {
            if advertises, usePreferredPort, let port = NWEndpoint.Port(rawValue: FlickService.preferredPort) {
                listener = try NWListener(using: FlickNetwork.listenerParameters(), on: port)
            } else {
                listener = try NWListener(using: FlickNetwork.listenerParameters())
            }
        } catch {
            if usePreferredPort {
                usePreferredPort = false
                FlickLog.network.notice("Port \(FlickService.preferredPort, privacy: .public) unavailable; using a system-chosen port")
                return try start()
            }
            throw FlickError.connectionFailed("couldn't open a listening socket")
        }
        let txt = NWTXTRecord([
            "v": String(FlickService.protocolVersion),
            "fp": Fingerprint.of(key.publicKey.rawRepresentation),
            "os": "mac", // lets the phone's connection doctor show Mac fixes (D51); Windows sends "windows"
        ])
        if advertises {
            listener.service = NWListener.Service(name: settings.deviceName, type: FlickService.type, domain: nil, txtRecord: txt)
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { await self?.accept(connection) }
        }
        listener.stateUpdateHandler = { [weak self] state in
            Task { await self?.listenerStateChanged(state) }
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    public func stop() {
        restartTask?.cancel()
        restartTask = nil
        listener?.cancel()
        listener = nil
        for task in connectionTasks.values { task.cancel() }
        for channel in connectionChannels.values { channel.close() }
        connectionTasks.removeAll()
        connectionChannels.removeAll()
        sessionPeers.removeAll()
        resolveAllWaiters()
        continuation.yield(.stopped(nil))
    }

    public func update(settings newSettings: ReceiverSettings) {
        let nameChanged = newSettings.deviceName != settings.deviceName
        settings = newSettings
        if nameChanged, listener != nil {
            listener?.cancel()
            listener = nil
            try? start()
        }
    }

    // MARK: Pairing control

    public func armPairing(for duration: Duration) {
        let until = Date().addingTimeInterval(duration.timeInterval)
        pairingArmedUntil = until
        continuation.yield(.pairingArmed(until: until))
        disarmTask?.cancel()
        disarmTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            await self?.disarmIfExpired()
        }
    }

    public func disarmPairing() {
        disarmTask?.cancel()
        disarmTask = nil
        pairingArmedUntil = nil
        for (id, waiter) in pairingWaiters {
            waiter.resume(returning: false)
            pairingWaiters[id] = nil
        }
        continuation.yield(.pairingDisarmed)
    }

    public func confirmPairing(_ id: PairingRequest.ID, matches: Bool) {
        pairingWaiters.removeValue(forKey: id)?.resume(returning: matches)
    }

    public func decide(offer id: UUID, accept: Bool) {
        offerWaiters.removeValue(forKey: id)?.resume(returning: accept)
    }

    // MARK: ResponderHost

    func currentSettings() async -> ReceiverSettings {
        settings
    }

    func reservePairingSlot() async -> Bool {
        guard let until = pairingArmedUntil, until > Date(), !pairingSlotTaken else { return false }
        pairingSlotTaken = true
        return true
    }

    func releasePairingSlot(succeeded: Bool) async {
        pairingSlotTaken = false
        if succeeded {
            disarmTask?.cancel()
            disarmTask = nil
            pairingArmedUntil = nil
        }
    }

    func decidePairing(_ request: PairingRequest) async -> Bool {
        continuation.yield(.pairingRequested(request))
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiter in
                // If cancellation already happened, the handler below found no waiter to resolve.
                if Task.isCancelled {
                    waiter.resume(returning: false)
                } else {
                    pairingWaiters[request.id] = waiter
                }
            }
        } onCancel: {
            Task { await self.confirmPairing(request.id, matches: false) }
        }
    }

    func decideOffer(_ offer: IncomingOffer) async -> Bool {
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: Self.offerDecisionTimeout)
            guard !Task.isCancelled else { return }
            await self?.decide(offer: offer.id, accept: false)
        }
        defer { timeout.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiter in
                if Task.isCancelled {
                    waiter.resume(returning: false)
                } else {
                    // The ID comes from the peer. A second offer reusing a pending ID must not
                    // overwrite (and so orphan) the first waiter, which would hang its connection
                    // and hold one of the few connection slots for good. Decline the older one.
                    offerWaiters.removeValue(forKey: offer.id)?.resume(returning: false)
                    offerWaiters[offer.id] = waiter
                }
            }
        } onCancel: {
            Task { await self.decide(offer: offer.id, accept: false) }
        }
    }

    func emit(_ event: ReceiverEvent) async {
        continuation.yield(event)
    }

    func reservePartial(_ key: String) async -> Bool {
        partialsInUse.insert(key).inserted
    }

    func sessionOpened(peer: TrustedPeer, connection: UUID) async {
        let stale = sessionPeers.filter { $0.key != connection && $0.value == peer.id }.map(\.key)
        sessionPeers[connection] = peer.id
        for id in stale {
            FlickLog.network.notice("Closing an older connection from the same device; a newer one took over")
            connectionChannels[id]?.close()
            sessionPeers[id] = nil
            // Wait (briefly) for it to wind down and release its partial file, so the new
            // connection can resume that file instead of being told "busy".
            for _ in 0..<20 where connectionTasks[id] != nil {
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    func releasePartial(_ key: String) async {
        partialsInUse.remove(key)
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection) {
        connectionCounter += 1
        let number = connectionCounter
        FlickLog.network.notice("Incoming connection #\(number, privacy: .public) from \(String(describing: connection.endpoint), privacy: .private)")
        guard let identity, connectionTasks.count < Self.maxConnections else {
            FlickLog.network.notice("Connection #\(number, privacy: .public) refused: too many open connections")
            connection.cancel()
            return
        }
        let id = UUID()
        let channel = NetworkRecordChannel(connection: connection, queue: queue)
        let responder = Responder(
            channel: MessageChannel(channel), identity: identity, deviceName: settings.deviceName,
            trust: trust, storage: storage, host: self, connectionID: id
        )
        connectionChannels[id] = channel
        connectionTasks[id] = Task { [weak self] in
            do {
                try await channel.start()
                // Names tell the routes apart: en0 is the Wi-Fi network, awdl0/llw0 the direct link.
                let interfaces = connection.currentPath?.availableInterfaces
                    .map { "\($0.name) (\($0.type))" }.joined(separator: ", ") ?? "?"
                FlickLog.network.notice("Connection #\(number, privacy: .public) ready via \(interfaces, privacy: .public)")
                await responder.run()
                FlickLog.network.notice("Connection #\(number, privacy: .public) finished")
            } catch {
                FlickLog.network.notice("Connection #\(number, privacy: .public) failed to start: \(error.localizedDescription, privacy: .public)")
                channel.close()
            }
            await self?.connectionEnded(id)
        }
    }

    private func connectionEnded(_ id: UUID) {
        connectionTasks[id] = nil
        connectionChannels[id] = nil
        sessionPeers[id] = nil
    }

    private func listenerStateChanged(_ state: NWListener.State) {
        switch state {
        case .ready:
            continuation.yield(.listening(port: listener?.port?.rawValue ?? 0))
        case .failed(let error):
            if case .posix(.EADDRINUSE) = error, usePreferredPort {
                usePreferredPort = false
                FlickLog.network.notice("Port \(FlickService.preferredPort, privacy: .public) in use; using a system-chosen port")
            }
            continuation.yield(.stopped(.connectionFailed(error.localizedDescription)))
            listener?.cancel()
            listener = nil
            scheduleRestart()
        default:
            break
        }
    }

    private func scheduleRestart() {
        restartTask?.cancel()
        restartTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            try? await self?.start()
        }
    }

    private func disarmIfExpired() {
        guard let until = pairingArmedUntil, until <= Date(), !pairingSlotTaken else { return }
        pairingArmedUntil = nil
        continuation.yield(.pairingDisarmed)
    }

    private func resolveAllWaiters() {
        for waiter in pairingWaiters.values { waiter.resume(returning: false) }
        pairingWaiters.removeAll()
        for waiter in offerWaiters.values { waiter.resume(returning: false) }
        offerWaiters.removeAll()
    }
}
