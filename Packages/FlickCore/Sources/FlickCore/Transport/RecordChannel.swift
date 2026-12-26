import Foundation

/// A bidirectional stream of length-delimited records. One reader at a time.
protocol RecordChannel: AnyObject, Sendable {
    /// Queues one record. Records go out in the order this is called. `completion` runs once the
    /// record has been handed to the network (or failed), which gives the caller backpressure.
    func enqueue(_ record: Data, completion: @escaping @Sendable (Error?) -> Void)
    /// Waits for the next record. Throws `FlickError.connectionClosed` at end of stream.
    func receive() async throws -> Data
    /// Closes both directions and fails any pending `receive`.
    func close()
}

extension RecordChannel {
    func send(_ record: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            enqueue(record) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }
}

/// An in-process pair of channels, used by tests and by nothing in production.
final class InMemoryRecordChannel: RecordChannel, @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: [Data] = []
    private var waiters: [CheckedContinuation<Data, Error>] = []
    private var isClosed = false
    private var peer: InMemoryRecordChannel?

    /// Lets a test rewrite or drop outgoing records. Return nil to drop.
    var outgoingFilter: (@Sendable (Data, Int) -> Data?)? {
        get { lock.withLock { _outgoingFilter } }
        set { lock.withLock { _outgoingFilter = newValue } }
    }
    private var _outgoingFilter: (@Sendable (Data, Int) -> Data?)?
    private var sentCount = 0

    static func pair() -> (InMemoryRecordChannel, InMemoryRecordChannel) {
        let a = InMemoryRecordChannel()
        let b = InMemoryRecordChannel()
        a.peer = b
        b.peer = a
        return (a, b)
    }

    func enqueue(_ record: Data, completion: @escaping @Sendable (Error?) -> Void) {
        let (target, filter, index, closed): (InMemoryRecordChannel?, (@Sendable (Data, Int) -> Data?)?, Int, Bool) = lock.withLock {
            defer { sentCount += 1 }
            return (peer, _outgoingFilter, sentCount, isClosed)
        }
        guard !closed, let target else {
            completion(FlickError.connectionClosed)
            return
        }
        if let filtered = filter.map({ $0(record, index) }) ?? record {
            target.deliver(filtered)
        }
        completion(nil)
    }

    func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !buffer.isEmpty {
                let record = buffer.removeFirst()
                lock.unlock()
                continuation.resume(returning: record)
            } else if isClosed {
                lock.unlock()
                continuation.resume(throwing: FlickError.connectionClosed)
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func close() {
        let peer = shutDown()
        peer?.shutDown()
    }

    /// Raw injection for hostile-input tests: delivers bytes as if the peer had sent them.
    func injectIncoming(_ record: Data) {
        deliver(record)
    }

    private func deliver(_ record: Data) {
        lock.lock()
        guard !isClosed else {
            lock.unlock()
            return
        }
        if waiters.isEmpty {
            buffer.append(record)
            lock.unlock()
        } else {
            let waiter = waiters.removeFirst()
            lock.unlock()
            waiter.resume(returning: record)
        }
    }

    @discardableResult
    private func shutDown() -> InMemoryRecordChannel? {
        lock.lock()
        guard !isClosed else {
            lock.unlock()
            return nil
        }
        isClosed = true
        let pending = waiters
        waiters.removeAll()
        let peer = self.peer
        self.peer = nil
        lock.unlock()
        for waiter in pending {
            waiter.resume(throwing: FlickError.connectionClosed)
        }
        return peer
    }
}
