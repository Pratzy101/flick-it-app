import Foundation
import Network

/// A Mac found over Bonjour.
public struct DiscoveredMac: Sendable, Hashable, Identifiable {
    /// The Bonjour service name. Stable while the Mac keeps its computer name.
    public var id: String { name }
    public let name: String
    /// Fingerprint from the TXT record (`fp`), used to match a paired Mac before connecting.
    public let fingerprint: String?
    public let endpoint: NWEndpoint
    /// The direct-link interface (AWDL) the Mac was also found on, if any: a send can then try the
    /// link AirDrop uses as well as the Wi-Fi network (D29).
    public let directInterface: NWInterface?
    /// From the TXT record (`os`); `.unknown` unless the receiver advertises exactly `windows` or `mac`.
    public let os: ReceiverOS

    public init(
        name: String, fingerprint: String?, endpoint: NWEndpoint,
        directInterface: NWInterface? = nil, os: ReceiverOS = .unknown
    ) {
        self.name = name
        self.fingerprint = fingerprint
        self.endpoint = endpoint
        self.directInterface = directInterface
        self.os = os
    }

    /// The same Mac seen on another interface: keeps whatever either sighting knew.
    func merged(with other: DiscoveredMac) -> DiscoveredMac {
        DiscoveredMac(
            name: name, fingerprint: fingerprint ?? other.fingerprint,
            endpoint: endpoint, directInterface: directInterface ?? other.directInterface,
            os: os == .unknown ? other.os : os
        )
    }
}

/// Bonjour constants shared by both sides.
public enum FlickService {
    public static let type = "_flickit._tcp"
    public static let protocolVersion = 1
    /// The Mac listens here when it can; Bonjour always advertises the real port.
    public static let preferredPort: UInt16 = 8765
}
