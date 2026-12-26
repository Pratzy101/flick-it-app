import CryptoKit
import Foundation

/// Messages over a record channel, plaintext during the handshake and sealed afterwards.
/// Sending and receiving have separate cipher state, so one task may send while another receives.
final class MessageChannel: @unchecked Sendable {
    let records: any RecordChannel

    private let sendLock = NSLock()
    private var sendCipher: RecordCipher?
    private let receiveLock = NSLock()
    private var receiveCipher: RecordCipher?

    init(_ records: any RecordChannel) {
        self.records = records
    }

    var isEncrypted: Bool {
        sendLock.withLock { sendCipher != nil }
    }

    func enableEncryption(sendKey: SymmetricKey, receiveKey: SymmetricKey) {
        sendLock.withLock { sendCipher = RecordCipher(key: sendKey) }
        receiveLock.withLock { receiveCipher = RecordCipher(key: receiveKey) }
    }

    /// Sends one message and returns its encoded plaintext bytes (used for transcripts).
    @discardableResult
    func send(_ message: Message) async throws -> Data {
        let encoded = try message.encoded()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            // Seal and enqueue under one lock so the counter order always equals the wire order.
            sendLock.lock()
            defer { sendLock.unlock() }
            let record: Data
            do {
                if var cipher = sendCipher {
                    record = try cipher.seal(encoded)
                    sendCipher = cipher
                } else {
                    record = encoded
                }
            } catch {
                continuation.resume(throwing: error)
                return
            }
            records.enqueue(record) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
        return encoded
    }

    /// Receives one message. A timeout closes the channel: a silent peer is a dead peer.
    func receive(timeout: Duration? = nil) async throws -> (message: Message, raw: Data) {
        let record = try await receiveRecord(timeout: timeout)
        let plaintext: Data = try receiveLock.withLock {
            guard var cipher = receiveCipher else { return record }
            let opened = try cipher.open(record)
            receiveCipher = cipher
            return opened
        }
        return (try Message.decode(plaintext), plaintext)
    }

    /// Receives one message and checks its type. An `error` message is thrown as its mapped error.
    func expect(_ type: MessageType, timeout: Duration? = nil) async throws -> (message: Message, raw: Data) {
        let received = try await receive(timeout: timeout)
        if let remote = received.message.remoteError { throw remote }
        guard received.message.type == type else {
            throw FlickError.protocolViolation("expected \(type), got \(received.message.type)")
        }
        return received
    }

    /// Best-effort error report before closing. Never throws.
    func sendErrorAndClose(_ code: WireErrorCode, limit: Int64? = nil) async {
        _ = try? await send(.error(code, limit: limit))
        close()
    }

    func close() {
        records.close()
    }

    private func receiveRecord(timeout: Duration?) async throws -> Data {
        guard let timeout else { return try await records.receive() }
        let records = self.records
        return try await withThrowingTaskGroup(of: Data?.self) { group in
            group.addTask { try await records.receive() }
            group.addTask {
                try await Task.sleep(for: timeout)
                return nil
            }
            do {
                guard let first = try await group.next(), let record = first else {
                    // Timed out: close so the pending receive returns, then report.
                    records.close()
                    group.cancelAll()
                    throw FlickError.timedOut
                }
                group.cancelAll()
                return record
            } catch {
                records.close()
                group.cancelAll()
                throw error
            }
        }
    }
}
