import Foundation
import Network

/// Length-prefixed records over TCP: `UInt32 BE length | bytes`. Oversized or empty records fail
/// the connection before any bytes are buffered for them.
final class FlickFramer: NWProtocolFramerImplementation {
    static let definition = NWProtocolFramer.Definition(implementation: FlickFramer.self)
    static let label = "Flickit"

    required init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult { .ready }
    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        guard messageLength > 0, messageLength <= ProtocolLimits.maxRecordLength else {
            framer.markFailed(error: .posix(.EMSGSIZE))
            return
        }
        var header = Data(capacity: 4)
        header.appendUInt32BE(UInt32(messageLength))
        framer.writeOutput(data: header)
        do {
            try framer.writeOutputNoCopy(length: messageLength)
        } catch {
            framer.markFailed(error: .posix(.EIO))
        }
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        while true {
            var length: UInt32 = 0
            let parsed = framer.parseInput(minimumIncompleteLength: 4, maximumLength: 4) { buffer, _ in
                guard let buffer, buffer.count >= 4 else { return 0 }
                length = UInt32(buffer[0]) << 24 | UInt32(buffer[1]) << 16 | UInt32(buffer[2]) << 8 | UInt32(buffer[3])
                return 4
            }
            guard parsed else { return 4 }
            guard length > 0, length <= UInt32(ProtocolLimits.maxRecordLength) else {
                framer.markFailed(error: .posix(.EMSGSIZE))
                return 0
            }
            let message = NWProtocolFramer.Message(definition: Self.definition)
            if !framer.deliverInputNoCopy(length: Int(length), message: message, isComplete: true) {
                return 0
            }
        }
    }
}

enum FlickNetwork {
    /// TCP with the Flick-it framer, over the local network only. The Wi-Fi route leaves
    /// peer-to-peer off; the direct route (AWDL, the link AirDrop uses) is a separate connection
    /// on its own interface (Docs/DECISIONS.md D17, D29).
    static let allowsPeerToPeer = false

    static func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 10
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.includePeerToPeer = allowsPeerToPeer
        let framer = NWProtocolFramer.Options(definition: FlickFramer.definition)
        parameters.defaultProtocolStack.applicationProtocols.insert(framer, at: 0)
        return parameters
    }

    /// The Mac's listener: the Wi-Fi network and, since D29, the direct link too, so a phone nearby
    /// can reach it over AWDL even when the Wi-Fi network is weak. Peers still have to pass the
    /// pinned-key handshake whichever way they arrive.
    static func listenerParameters() -> NWParameters {
        let parameters = parameters()
        parameters.includePeerToPeer = true
        return parameters
    }

    /// True for the interfaces of the direct link: `awdl0` (Apple Wireless Direct Link) and
    /// `llw0` (its low-latency companion). Recognised by name: their reported type isn't documented.
    static func isDirectLink(_ interface: NWInterface) -> Bool {
        interface.name.hasPrefix("awdl") || interface.name.hasPrefix("llw")
    }

    /// The direct route: peer-to-peer on, pinned to the direct-link interface the Mac was found on.
    /// AWDL addresses are IPv6 link-local, so no IPv4 rule here.
    static func directConnectionParameters(interface: NWInterface) -> NWParameters {
        let parameters = parameters()
        parameters.includePeerToPeer = true
        parameters.requiredInterface = interface
        return parameters
    }

    /// Parameters for the sender's outgoing connection. On a real iPhone it is Wi-Fi and IPv4 only:
    /// left to choose, the system could pick the USB/device-pairing link or an IPv6 address that the
    /// home network doesn't pass, and the connection hung while Safari reached the Mac over Wi-Fi
    /// IPv4 at once (Docs/DECISIONS.md D19). The Simulator and the Mac CLI keep the defaults.
    static func connectionParameters() -> NWParameters {
        let parameters = parameters()
        #if os(iOS) && !targetEnvironment(simulator)
        parameters.requiredInterfaceType = .wifi
        if let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
        #endif
        return parameters
    }

    /// Parameters for Bonjour browsing. Peer-to-peer is on, so a result can carry the direct-link
    /// interface. The Wi-Fi route doesn't depend on where a result was found (its own parameters
    /// require Wi-Fi and IPv4), so on the iPhone only cellular is ruled out here.
    static func browserParameters() -> NWParameters {
        let parameters = NWParameters()
        #if os(iOS) && !targetEnvironment(simulator)
        parameters.includePeerToPeer = true
        parameters.prohibitedInterfaceTypes = [.cellular]
        #else
        parameters.includePeerToPeer = allowsPeerToPeer
        #endif
        return parameters
    }
}

/// A `RecordChannel` over an `NWConnection` using `FlickFramer`.
final class NetworkRecordChannel: RecordChannel, @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue

    init(connection: NWConnection, queue: DispatchQueue = DispatchQueue(label: "flickit.connection")) {
        self.connection = connection
        self.queue = queue
    }

    /// Outbound: connect to `endpoint` and wait until ready.
    static func connect(
        to endpoint: NWEndpoint, using parameters: NWParameters = FlickNetwork.connectionParameters(),
        timeout: Duration = .seconds(10)
    ) async throws -> NetworkRecordChannel {
        let channel = NetworkRecordChannel(connection: NWConnection(to: endpoint, using: parameters))
        try await channel.start(timeout: timeout)
        return channel
    }

    /// Starts the connection and waits for `.ready`. Fails on `.failed`, `.cancelled`, timeout, or
    /// task cancellation (which cancels the connection, so a losing route in a race ends at once).
    func start(timeout: Duration = .seconds(10)) async throws {
        try await withTaskCancellationHandler {
            try await waitUntilReady(timeout: timeout)
        } onCancel: { [connection] in
            connection.cancel()
        }
    }

    /// The interfaces the connection is using, for logs: "en0 (wifi)".
    var interfaceSummary: String {
        connection.currentPath?.availableInterfaces.map { "\($0.name) (\($0.type))" }.joined(separator: ", ") ?? "?"
    }

    private func waitUntilReady(timeout: Duration) async throws {
        let once = ResumeOnce()
        let lastWait = LastWaitReason()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { [connection] state in
                switch state {
                case .ready:
                    once.run { continuation.resume() }
                case .failed(let error):
                    once.run { continuation.resume(throwing: FlickError.connectionFailed(Self.describe(error))) }
                case .cancelled:
                    once.run { continuation.resume(throwing: FlickError.connectionClosed) }
                case .waiting(let error):
                    // No route yet. Keep waiting until the timeout, unless it is a hard refusal,
                    // but remember why: it becomes the error the user sees.
                    lastWait.set(Self.describe(error))
                    if case .posix(let code) = error, code == .ECONNREFUSED {
                        once.run { continuation.resume(throwing: FlickError.connectionFailed(Self.describe(error))) }
                        connection.cancel()
                    }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout.timeInterval) { [connection] in
                once.run {
                    // A silent timeout is the signature of something dropping packets (a firewall,
                    // Local Network permission, Wi-Fi client isolation), so say so instead of
                    // "stopped responding".
                    let path = connection.currentPath
                    let route = path.map { p in
                        let via = p.availableInterfaces.map { "\($0.name) (\($0.type))" }.joined(separator: ", ")
                        return "path \(p.status) via \(via.isEmpty ? "no interface" : via)"
                    } ?? "no path"
                    let reason = lastWait.value ?? "no answer within \(Int(timeout.timeInterval)) s; \(route)"
                    continuation.resume(throwing: FlickError.connectionFailed(reason))
                    connection.cancel()
                }
            }
        }
    }

    /// Short, human-readable reason for a network error, including the system's own wording.
    static func describe(_ error: NWError) -> String {
        switch error {
        case .posix(let code):
            // POSIXErrorCode prints as a number; the doctor (D51) matches this name.
            if code == .ECONNREFUSED { return "ECONNREFUSED – \(error.localizedDescription)" }
            return "\(code) – \(error.localizedDescription)"
        case .dns(let code):
            return code == -65570 ? "Local Network access is turned off for Flick-it (DNS \(code))" : "DNS error \(code)"
        case .tls(let status):
            return "TLS error \(status)"
        default:
            // Wi-Fi Aware and any later error kinds: the system's own wording.
            return error.localizedDescription
        }
    }

    func enqueue(_ record: Data, completion: @escaping @Sendable (Error?) -> Void) {
        let message = NWProtocolFramer.Message(definition: FlickFramer.definition)
        let context = NWConnection.ContentContext(identifier: "record", metadata: [message])
        connection.send(content: record, contentContext: context, isComplete: true, completion: .contentProcessed { error in
            completion(error.map { FlickError.connectionFailed($0.localizedDescription) })
        })
    }

    func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receiveMessage { content, _, isComplete, error in
                if let error {
                    if case .posix(let code) = error, code == .ECANCELED || code == .ECONNRESET {
                        continuation.resume(throwing: FlickError.connectionClosed)
                    } else {
                        continuation.resume(throwing: FlickError.connectionFailed(error.localizedDescription))
                    }
                } else if let content, !content.isEmpty {
                    continuation.resume(returning: content)
                } else {
                    continuation.resume(throwing: FlickError.connectionClosed)
                }
                _ = isComplete
            }
        }
    }

    func close() {
        connection.cancel()
    }
}

/// The most recent reason a connection reported while waiting for a route.
final class LastWaitReason: @unchecked Sendable {
    private let lock = NSLock()
    private var reason: String?
    func set(_ value: String) { lock.withLock { reason = value } }
    var value: String? { lock.withLock { reason } }
}

/// Runs a closure at most once, from any thread.
final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func run(_ body: () -> Void) {
        lock.lock()
        guard !done else {
            lock.unlock()
            return
        }
        done = true
        lock.unlock()
        body()
    }
}

extension Duration {
    var timeInterval: TimeInterval {
        let (seconds, attoseconds) = components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}
