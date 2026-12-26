import Foundation

/// How a failed send looked from the phone, reduced to what the connection doctor needs.
public enum SendFailure: Sendable, Equatable {
    /// Timed out, unreachable, or nothing came back before the handshake finished.
    case noAnswer
    /// The network refused the connection (ECONNREFUSED) or the computer refused the handshake.
    case refused
    /// Anything else: a bad item, a digest mismatch, a cancel, a drop in the middle of a transfer.
    case other

    /// `reachedTransfer` is true once the handshake was done and the item was on its way. A drop
    /// after that is not a reachability problem, so it never becomes `.noAnswer`.
    public init(_ error: Error, reachedTransfer: Bool) {
        switch error as? FlickError {
        case .notPaired, .pairingRejected:
            self = .refused
        case .connectionFailed(let detail):
            if detail.contains(Self.refusedMarker) {
                self = .refused
            } else {
                self = reachedTransfer ? .other : .noAnswer
            }
        case .timedOut, .connectionClosed:
            self = reachedTransfer ? .other : .noAnswer
        default:
            self = .other
        }
    }

    /// `NetworkRecordChannel.describe` prints the POSIX code's name, so a refusal carries this.
    static let refusedMarker = "ECONNREFUSED"
}

/// Which problem a failed send points to, so the phone can show the fix instead of an error code.
public enum ConnectionDiagnosis: Sendable, Equatable {
    /// The computer wasn't in the browse list when the send started.
    case notVisible
    /// It was listed, but nothing answered (a firewall dropping packets).
    case visibleNoAnswer
    /// It answered and turned the phone away.
    case refused
    /// Not a connection problem; no doctor card.
    case other

    public static func diagnose(inBrowseList: Bool, failure: SendFailure) -> ConnectionDiagnosis {
        switch failure {
        case .other: .other
        case .refused: .refused
        case .noAnswer: inBrowseList ? .visibleNoAnswer : .notVisible
        }
    }

    /// The fix to show, or nil when there is none for this case. An unknown OS (including any
    /// value a stranger put in the TXT record) gets the lines for both.
    public func advice(for os: ReceiverOS) -> ConnectionAdvice? {
        switch self {
        case .notVisible:
            ConnectionAdvice(
                headline: "Not visible on this network",
                steps: [
                    "Check that Flick-it is running and both devices are on the same Wi-Fi.",
                    "On this iPhone, Settings > Flick-it > Local Network must be on.",
                ] + Self.lines(os,
                    windows: "Open the Flick-it tray menu and choose Fix Firewall, or allow Flick-it in Windows Firewall.",
                    mac: "Turn on System Settings > Privacy & Security > Local Network > Flick-it.")
            )
        case .visibleNoAnswer:
            ConnectionAdvice(
                headline: "Found it, but it didn't answer",
                steps: Self.lines(os,
                    windows: "Windows Firewall is probably blocking port \(FlickService.preferredPort). Choose Fix Firewall in the Flick-it tray menu.",
                    mac: "The macOS firewall is probably blocking Flick-it. Allow it in System Settings > Network > Firewall.")
            )
        case .refused:
            ConnectionAdvice(
                headline: "The computer turned this iPhone away",
                steps: [
                    "Pair again from this iPhone (Manage Macs). The computer may have forgotten it.",
                    "If it still fails, check that Flick-it is running there.",
                ]
            )
        case .other:
            nil
        }
    }

    private static func lines(_ os: ReceiverOS, windows: String, mac: String) -> [String] {
        switch os {
        case .windows: [windows]
        case .mac: [mac]
        case .unknown: ["Windows: \(windows)", "Mac: \(mac)"]
        }
    }
}

/// A short heading and the steps to try, in order.
public struct ConnectionAdvice: Sendable, Equatable {
    public let headline: String
    public let steps: [String]
}
