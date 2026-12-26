import Foundation

/// Which kind of computer a receiver is, from the `os` key of its Bonjour TXT record.
/// The record comes from anyone on the network, so only the exact values below are accepted;
/// anything else, including a missing key (older Mac builds), is `.unknown`.
public enum ReceiverOS: String, Sendable, Hashable {
    case windows
    case mac
    case unknown

    public init(txtValue: String?) {
        switch txtValue {
        case "windows": self = .windows
        case "mac": self = .mac
        default: self = .unknown
        }
    }
}
