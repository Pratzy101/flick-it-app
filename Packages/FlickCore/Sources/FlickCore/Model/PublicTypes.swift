import Foundation

/// What kind of thing is being flicked.
public enum ItemKind: String, Codable, Sendable, CaseIterable {
    case photo
    case video
    case document
    case link
    /// Plain text, sent as a UTF-8 `.txt` file so it reuses the file path (limits, digest, storage).
    case text
}

/// A point in normalized screen space. Origin is top-left; both axes run 0...1.
public struct NormalizedPoint: Codable, Sendable, Hashable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public static let center = NormalizedPoint(x: 0.5, y: 0.5)

    /// Returns a copy with non-finite values replaced by 0.5 and both axes clamped to 0...1.
    public var clamped: NormalizedPoint {
        NormalizedPoint(x: Self.clamp(x), y: Self.clamp(y))
    }

    private static func clamp(_ value: Double) -> Double {
        guard value.isFinite else { return 0.5 }
        return min(1, max(0, value))
    }
}

/// A 2D vector. For flick velocity it is in screen-heights per second, y pointing down
/// (an upward flick has negative dy).
public struct Vector2: Codable, Sendable, Hashable {
    public var dx: Double
    public var dy: Double

    public init(dx: Double, dy: Double) {
        self.dx = dx
        self.dy = dy
    }

    public static let zero = Vector2(dx: 0, dy: 0)

    public var length: Double { (dx * dx + dy * dy).squareRoot() }

    /// Returns a copy with non-finite components zeroed and the length capped at `maxLength`.
    public func sanitized(maxLength: Double = 20) -> Vector2 {
        guard dx.isFinite, dy.isFinite else { return .zero }
        let len = length
        guard len > maxLength, len > 0 else { return self }
        let scale = maxLength / len
        return Vector2(dx: dx * scale, dy: dy * scale)
    }
}

/// A device this one has paired with. Stored by both sides after a successful pairing.
public struct TrustedPeer: Codable, Sendable, Hashable, Identifiable {
    /// Hex fingerprint of the peer's static public key (first 8 bytes of its SHA-256).
    public var id: String { fingerprint }
    public var name: String
    /// Raw 32-byte Curve25519 key-agreement public key.
    public var publicKey: Data
    public var pairedAt: Date

    public init(name: String, publicKey: Data, pairedAt: Date = Date()) {
        self.name = name
        self.publicKey = publicKey
        self.pairedAt = pairedAt
    }

    public var fingerprint: String { Fingerprint.of(publicKey) }
}

/// Errors surfaced to the apps. Messages are safe to show in UI.
public enum FlickError: Error, Sendable, Equatable, LocalizedError {
    case notPaired
    case pairingClosed
    case pairingRejected
    case verificationFailed
    case peerMismatch
    case protocolViolation(String)
    case connectionFailed(String)
    case connectionClosed
    case timedOut
    case cancelled
    case declined
    case tooLarge(limit: Int64)
    case badOffer(String)
    case hashMismatch
    case fileError(String)
    case unsupportedLink
    case keyStore(String)
    case remote(code: String, message: String)

    public var errorDescription: String? {
        switch self {
        case .notPaired: "This device isn't paired with the Mac yet."
        case .pairingClosed: "The Mac isn't accepting new devices. Choose Pair New Device on the Mac first."
        case .pairingRejected: "Pairing was cancelled."
        case .verificationFailed: "The verification codes didn't match, or the exchange was tampered with."
        case .peerMismatch: "The Mac answered with a different identity than the one you paired with."
        case .protocolViolation(let detail): "The other device sent something unexpected (\(detail))."
        case .connectionFailed(let detail): "Couldn't connect (\(detail))."
        case .connectionClosed: "The connection closed."
        case .timedOut: "The other device stopped responding."
        case .cancelled: "Cancelled."
        case .declined: "The Mac declined the item."
        case .tooLarge(let limit): "The item is larger than the Mac's limit of \(ByteCountFormatter.string(fromByteCount: limit, countStyle: .file))."
        case .badOffer(let detail): "The item was rejected (\(detail))."
        case .hashMismatch: "The item arrived damaged and was discarded."
        case .fileError(let detail): "File error (\(detail))."
        case .unsupportedLink: "Only http and https links can be sent."
        case .keyStore(let detail): "Couldn't access the device key (\(detail))."
        case .remote(_, let message): message
        }
    }
}

// MARK: - Receiver (Mac) types

/// Settings the Mac receiver can change at runtime.
public struct ReceiverSettings: Sendable, Equatable {
    /// When true, items from paired devices are accepted without asking.
    public var autoAccept: Bool
    /// Largest item accepted, in bytes.
    public var maxItemBytes: Int64
    /// Name advertised over Bonjour and shown on the phone.
    public var deviceName: String

    public init(autoAccept: Bool = true, maxItemBytes: Int64 = 8 * 1024 * 1024 * 1024, deviceName: String) {
        self.autoAccept = autoAccept
        self.maxItemBytes = maxItemBytes
        self.deviceName = deviceName
    }
}

/// A pairing attempt waiting for the Mac user to compare codes.
public struct PairingRequest: Sendable, Hashable, Identifiable {
    public let id: UUID
    public let peerName: String
    /// Six digits, zero-padded. Must match the code on the phone.
    public let code: String
}

/// An item a paired device wants to send. Shown in the accept toast.
public struct IncomingOffer: Sendable, Hashable, Identifiable {
    public let id: UUID
    public let peerName: String
    public let kind: ItemKind
    public let name: String
    public let size: Int64
    public let landing: NormalizedPoint
    public let velocity: Vector2
    public let link: URL?
}

/// An item that arrived intact and is ready to land on the desk.
public struct ReceivedItem: Sendable, Hashable, Identifiable {
    public let id: UUID
    public let kind: ItemKind
    /// Final location in the received folder. Nil for links.
    public let fileURL: URL?
    /// The validated http(s) URL. Nil for files.
    public let link: URL?
    /// Display name (sanitized file name, or the link's host).
    public let name: String
    public let size: Int64
    public let landing: NormalizedPoint
    public let velocity: Vector2
    public let peerName: String
    public let receivedAt: Date
}

/// Everything the Mac app needs to react to.
public enum ReceiverEvent: Sendable {
    case listening(port: UInt16)
    case stopped(FlickError?)
    case pairingArmed(until: Date)
    case pairingDisarmed
    case pairingRequested(PairingRequest)
    case pairingFinished(PairingRequest.ID, Result<TrustedPeer, FlickError>)
    case offerReceived(IncomingOffer)
    case progress(UUID, received: Int64, total: Int64)
    case itemReceived(ReceivedItem)
    case transferFailed(UUID, FlickError)
}

// MARK: - Sender (iPhone, extension, CLI) types

/// What the phone sends.
public enum OutgoingItem: Sendable {
    /// A local file. It is streamed from disk; it must stay readable until `send` returns.
    case file(URL, kind: ItemKind, uti: String, name: String)
    /// An http or https link.
    case link(URL)

    public var kind: ItemKind {
        switch self {
        case .file(_, let kind, _, _): kind
        case .link: .link
        }
    }
}

/// How a send reached the Mac.
public enum SendRoute: String, Sendable, Equatable {
    /// Through the Wi-Fi network (the router).
    case wifi
    /// Straight to the Mac over the peer-to-peer link AirDrop uses (AWDL), no router involved.
    case direct
}

/// What a finished send took, for the sender's status line and logs.
public struct SendReport: Sendable, Equatable {
    public let route: SendRoute
    /// Bytes of all items in the flick (a resumed item counts in full).
    public let bytes: Int64
    /// From the first connection attempt to the last item's landing.
    public let seconds: Double
    /// 1, or 2 when the first connection dropped and the send resumed on a new one.
    public let attempts: Int

    public init(route: SendRoute, bytes: Int64, seconds: Double, attempts: Int) {
        self.route = route
        self.bytes = bytes
        self.seconds = seconds
        self.attempts = attempts
    }
}

/// Progress of one transfer, reported on the sender.
public struct TransferProgress: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case preparing      // hashing the file
        case connecting
        case waitingForMac  // offer sent, waiting for accept
        case sending
        case verifying      // complete sent, waiting for the final ack
        case landed
    }

    public var phase: Phase
    public var sentBytes: Int64
    public var totalBytes: Int64
    /// Zero-based position of the item being sent when one flick sends several.
    public var itemIndex: Int
    public var itemCount: Int

    public init(phase: Phase, sentBytes: Int64, totalBytes: Int64, itemIndex: Int = 0, itemCount: Int = 1) {
        self.phase = phase
        self.sentBytes = sentBytes
        self.totalBytes = totalBytes
        self.itemIndex = itemIndex
        self.itemCount = itemCount
    }

    /// 0...1. Links and empty files report 1 once sending starts.
    public var fraction: Double {
        guard totalBytes > 0 else { return phase == .landed || phase == .sending || phase == .verifying ? 1 : 0 }
        return min(1, Double(sentBytes) / Double(totalBytes))
    }
}
