import Foundation
import Network

/// A connection and the route it took.
struct RoutedChannel: Sendable {
    let channel: NetworkRecordChannel
    let route: SendRoute
}

/// Opens the connection for a send (D29). When the Mac was also found over the direct link (AWDL,
/// what AirDrop uses), both routes are tried at once and the direct link is preferred: near the
/// Mac it is usually far faster than a weak Wi-Fi network, and it doesn't depend on the router.
/// If Wi-Fi connects first, the direct link gets a short grace period to catch up; if it fails,
/// Wi-Fi is used. Without a direct sighting this is exactly the old Wi-Fi-only connection.
enum RouteRacer {
    /// How long a ready Wi-Fi connection waits for the direct link before it is used instead.
    static let directGrace: Duration = .milliseconds(800)

    /// The routes to try, preferred first. `avoiding` drops a route that just failed when there is
    /// another one to use.
    static func plan(for mac: DiscoveredMac, avoiding: SendRoute?) -> [SendRoute] {
        var routes: [SendRoute] = mac.directInterface == nil ? [.wifi] : [.direct, .wifi]
        if let avoiding, routes.count > 1 { routes.removeAll { $0 == avoiding } }
        return routes
    }

    static func connect(to mac: DiscoveredMac, avoiding: SendRoute?) async throws -> RoutedChannel {
        let routes = plan(for: mac, avoiding: avoiding)
        if routes.count == 1 {
            let channel = try await open(routes[0], to: mac)
            log(channel, route: routes[0])
            return RoutedChannel(channel: channel, route: routes[0])
        }

        enum Event: Sendable {
            case opened(SendRoute, NetworkRecordChannel)
            case failed(SendRoute, Error)
            case graceOver
        }
        return try await withThrowingTaskGroup(of: Event.self) { group in
            for route in routes {
                group.addTask {
                    do {
                        return .opened(route, try await open(route, to: mac))
                    } catch {
                        return .failed(route, error)
                    }
                }
            }
            var winner: RoutedChannel?
            var heldWifi: NetworkRecordChannel?
            var directFailed = false
            var wifiError: Error?
            var failures = 0
            while winner == nil, let event = try await group.next() {
                switch event {
                case .opened(.direct, let channel):
                    winner = RoutedChannel(channel: channel, route: .direct)
                case .opened(.wifi, let channel):
                    if directFailed {
                        winner = RoutedChannel(channel: channel, route: .wifi)
                    } else {
                        heldWifi = channel
                        group.addTask {
                            try? await Task.sleep(for: directGrace)
                            return .graceOver
                        }
                    }
                case .graceOver:
                    if let heldWifi { winner = RoutedChannel(channel: heldWifi, route: .wifi) }
                case .failed(let route, let error):
                    failures += 1
                    if route == .direct {
                        directFailed = true
                        FlickLog.transfer.notice("Direct link didn't connect: \(error.localizedDescription, privacy: .public)")
                        if let heldWifi { winner = RoutedChannel(channel: heldWifi, route: .wifi) }
                    } else {
                        wifiError = error
                    }
                    if winner == nil, failures == routes.count { throw wifiError ?? error }
                }
            }
            // Stop the loser and close it if it connected after all.
            group.cancelAll()
            while let event = try await group.next() {
                if case .opened(_, let channel) = event, channel !== winner?.channel { channel.close() }
            }
            if let heldWifi, heldWifi !== winner?.channel { heldWifi.close() }
            guard let winner else { throw wifiError ?? FlickError.connectionClosed }
            log(winner.channel, route: winner.route)
            return winner
        }
    }

    private static func open(_ route: SendRoute, to mac: DiscoveredMac) async throws -> NetworkRecordChannel {
        switch route {
        case .wifi:
            return try await NetworkRecordChannel.connect(to: mac.endpoint)
        case .direct:
            guard let interface = mac.directInterface,
                  case let .service(name, type, domain, _) = mac.endpoint else {
                throw FlickError.connectionFailed("no direct link to this Mac")
            }
            return try await NetworkRecordChannel.connect(
                to: .service(name: name, type: type, domain: domain, interface: interface),
                using: FlickNetwork.directConnectionParameters(interface: interface)
            )
        }
    }

    private static func log(_ channel: NetworkRecordChannel, route: SendRoute) {
        FlickLog.transfer.notice("Connected via \(route.rawValue, privacy: .public): \(channel.interfaceSummary, privacy: .public)")
    }
}
