import Foundation

/// Message types on the wire. Raw values are part of protocol v1.
enum MessageType: UInt8, Sendable {
    case hello = 1
    case pairRequest = 2
    case pairConfirm = 3
    case offer = 4
    case accept = 5
    case chunk = 6
    case complete = 7
    case ack = 8
    case cancel = 9
    case error = 10
}

/// Size limits for protocol v1.
enum ProtocolLimits {
    static let maxHeaderLength = 16 * 1024
    static let chunkSize = 256 * 1024
    static let maxPayloadLength = chunkSize
    /// type + header length + header + payload + Poly1305 tag, rounded up.
    static let maxRecordLength = 300_000
    static let ackInterval: Int64 = 4 * 1024 * 1024
    static let sendWindow: Int64 = 16 * 1024 * 1024
    static let maxNameLength = 64
}

/// One protocol message: `UInt8 type | UInt32 BE header length | JSON header | payload`.
struct Message: Sendable, Equatable {
    var type: MessageType
    var header: Data
    var payload: Data

    init(type: MessageType, header: Data, payload: Data = Data()) {
        self.type = type
        self.header = header
        self.payload = payload
    }

    init<H: Encodable>(_ type: MessageType, _ header: H, payload: Data = Data()) throws {
        self.init(type: type, header: try Self.encoder.encode(header), payload: payload)
    }

    func decodeHeader<H: Decodable>(_: H.Type) throws -> H {
        do {
            return try Self.decoder.decode(H.self, from: header)
        } catch {
            throw FlickError.protocolViolation("malformed \(type) header")
        }
    }

    func encoded() throws -> Data {
        guard header.count <= ProtocolLimits.maxHeaderLength else {
            throw FlickError.protocolViolation("header too large")
        }
        guard payload.count <= ProtocolLimits.maxPayloadLength else {
            throw FlickError.protocolViolation("payload too large")
        }
        var data = Data(capacity: 5 + header.count + payload.count)
        data.append(type.rawValue)
        data.appendUInt32BE(UInt32(header.count))
        data.append(header)
        data.append(payload)
        return data
    }

    /// Parses and validates one message. Throws `protocolViolation` on anything malformed.
    static func decode(_ data: Data) throws -> Message {
        guard data.count >= 5 else { throw FlickError.protocolViolation("truncated message") }
        guard let type = MessageType(rawValue: data[data.startIndex]) else {
            throw FlickError.protocolViolation("unknown message type")
        }
        guard let rawLength = data.readUInt32BE(at: 1) else {
            throw FlickError.protocolViolation("truncated message")
        }
        let headerLength = Int(rawLength)
        guard headerLength >= 2, headerLength <= ProtocolLimits.maxHeaderLength, data.count >= 5 + headerLength else {
            throw FlickError.protocolViolation("bad header length")
        }
        let headerStart = data.startIndex + 5
        let header = Data(data[headerStart ..< headerStart + headerLength])
        let payload = Data(data[(headerStart + headerLength)...])

        guard payload.count <= ProtocolLimits.maxPayloadLength else {
            throw FlickError.protocolViolation("payload too large")
        }
        if type != .chunk, !payload.isEmpty {
            throw FlickError.protocolViolation("unexpected payload")
        }
        // The header must be a JSON object, nothing else.
        guard header.first == UInt8(ascii: "{"),
              (try? JSONSerialization.jsonObject(with: header)) is [String: Any] else {
            throw FlickError.protocolViolation("header is not a JSON object")
        }
        return Message(type: type, header: header, payload: payload)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    private static let decoder = JSONDecoder()
}

// MARK: - Headers

enum HandshakeMode: String, Codable, Sendable {
    case pair
    case session
}

struct HelloHeader: Codable, Sendable, Equatable {
    var v: Int
    var mode: HandshakeMode
    var name: String
    /// Static public key, 32 bytes.
    var s: Data
    /// Ephemeral public key, 32 bytes.
    var e: Data
    /// Responder's commitment in pair mode, 32 bytes.
    var commit: Data?
}

struct NonceHeader: Codable, Sendable {
    var n: Data
}

struct ConfirmHeader: Codable, Sendable {
    var ok: Bool
}

struct OfferHeader: Codable, Sendable, Equatable {
    var id: UUID
    var kind: ItemKind
    var name: String
    var uti: String
    var size: Int64
    var sha256: String
    var landing: NormalizedPoint
    var velocity: Vector2
    var url: String?
}

struct AcceptHeader: Codable, Sendable {
    var id: UUID
    var resumeOffset: Int64
}

struct ChunkHeader: Codable, Sendable {
    var id: UUID
    var offset: Int64
}

struct IDHeader: Codable, Sendable {
    var id: UUID
}

struct AckHeader: Codable, Sendable {
    var id: UUID
    var offset: Int64
    var complete: Bool
}

/// Error codes on the wire. Receivers map known codes to local text and never display
/// free-form text from the other side.
enum WireErrorCode: String, Codable, Sendable {
    case notPaired
    case pairingClosed
    case pairingRejected
    case declined
    case tooLarge
    case noSpace
    case badOffer
    case hashMismatch
    case busy
    case cancelled
    case protocolError
    case internalError
}

struct ErrorHeader: Codable, Sendable {
    var code: String
    var message: String
    var limit: Int64?

    init(code: WireErrorCode, message: String = "", limit: Int64? = nil) {
        self.code = code.rawValue
        self.message = message
        self.limit = limit
    }

    /// Maps the remote error to a local error with local text.
    var flickError: FlickError {
        switch WireErrorCode(rawValue: code) {
        case .notPaired: .notPaired
        case .pairingClosed: .pairingClosed
        case .pairingRejected: .pairingRejected
        case .declined: .declined
        case .tooLarge: .tooLarge(limit: max(0, limit ?? 0))
        case .noSpace: .fileError("the Mac is out of disk space")
        case .badOffer: .badOffer("the Mac rejected the item's details")
        case .hashMismatch: .hashMismatch
        case .busy: .remote(code: code, message: "The Mac is busy receiving this item already.")
        case .cancelled: .cancelled
        case .protocolError: .protocolViolation("the other device reported a protocol error")
        case .internalError, .none: .remote(code: String(code.prefix(32)), message: "The other device reported an error.")
        }
    }
}

extension Message {
    static func error(_ code: WireErrorCode, _ message: String = "", limit: Int64? = nil) -> Message {
        // Encoding a fixed struct cannot fail; fall back to a minimal header if it somehow does.
        (try? Message(.error, ErrorHeader(code: code, message: message, limit: limit)))
            ?? Message(type: .error, header: Data(#"{"code":"internalError","message":""}"#.utf8))
    }

    /// If this is an `error` message, the mapped local error.
    var remoteError: FlickError? {
        guard type == .error else { return nil }
        return (try? decodeHeader(ErrorHeader.self))?.flickError ?? .protocolViolation("malformed error")
    }
}
