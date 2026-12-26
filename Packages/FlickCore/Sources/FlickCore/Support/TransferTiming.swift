import Foundation

/// Per-item timing on the receiving side, logged so a slow send shows where the time went: the
/// free-space check (the Mac's disk), the wait for the first chunk (the phone or the route), the
/// data itself (the network) or verifying and saving (the Mac's disk again). Logs the item kind
/// and numbers only, never names or content.
struct TransferTiming {
    let kind: ItemKind
    let size: Int64
    private let offeredAt = ContinuousClock.now
    private var capacityAt: ContinuousClock.Instant?
    private var acceptedAt: ContinuousClock.Instant?
    private var firstDataAt: ContinuousClock.Instant?
    private var dataDoneAt: ContinuousClock.Instant?
    private var startOffset: Int64 = 0
    private var receivedUpTo: Int64 = 0

    init(kind: ItemKind, size: Int64) {
        self.kind = kind
        self.size = size
    }

    mutating func capacityChecked() { capacityAt = .now }

    mutating func accepted(resumingAt offset: Int64) {
        acceptedAt = .now
        startOffset = offset
        receivedUpTo = offset
    }

    mutating func received(upTo offset: Int64) {
        if firstDataAt == nil { firstDataAt = .now }
        receivedUpTo = offset
    }

    mutating func dataComplete() { dataDoneAt = .now }

    func logFinished() {
        FlickLog.transfer.notice("Received \(kind.rawValue, privacy: .public): \(summary(at: .now), privacy: .public)")
    }

    func logStopped(_ error: FlickError) {
        let reason = Responder.wireCode(for: error).rawValue
        FlickLog.transfer.notice("Stopped \(kind.rawValue, privacy: .public) (\(reason, privacy: .public)): \(summary(at: .now), privacy: .public)")
    }

    /// For example: "3196892 B; space check 2 ms; first data 40 ms after accept; 3196892 B in
    /// 1.20 s (2.54 MB/s); verify and save 15 ms; total 1.26 s".
    func summary(at now: ContinuousClock.Instant) -> String {
        var parts = ["\(size) B"]
        if startOffset > 0 { parts.append("resumed at \(startOffset) B") }
        if let capacityAt { parts.append("space check \(Self.ms(offeredAt.duration(to: capacityAt))) ms") }
        if let acceptedAt {
            if let firstDataAt {
                parts.append("first data \(Self.ms(acceptedAt.duration(to: firstDataAt))) ms after accept")
            }
            let bytes = receivedUpTo - startOffset
            let seconds = acceptedAt.duration(to: dataDoneAt ?? now).timeInterval
            let rate = seconds > 0 ? Double(bytes) / seconds / 1_000_000 : 0
            parts.append("\(bytes) B in \(String(format: "%.2f", seconds)) s (\(String(format: "%.2f", rate)) MB/s)")
        }
        if let dataDoneAt { parts.append("verify and save \(Self.ms(dataDoneAt.duration(to: now))) ms") }
        parts.append("total \(String(format: "%.2f", offeredAt.duration(to: now).timeInterval)) s")
        return parts.joined(separator: "; ")
    }

    private static func ms(_ duration: Duration) -> Int {
        Int((duration.timeInterval * 1000).rounded())
    }
}
