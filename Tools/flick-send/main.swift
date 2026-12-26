// flick-send: a command-line sender for testing the Mac receiver without an iPhone.
//
//   flick-send list
//   flick-send pair [--to NAME] [--yes]
//   flick-send send <file-or-url>... [--text STRING] [--to NAME] [--x 0.5] [--y 0.5] [--kind photo|video|document]
//   (several items go in one flick and land as a fanned stack)
//
// Options: --state DIR (default ~/Library/Application Support/flick-send), --name DEVICE-NAME
//          --host HOST [--port N] [--fp FINGERPRINT]: skip Bonjour and connect to HOST directly, for
//          receivers that don't advertise, such as the .NET headless receiver (Tools/e2e-dotnet.sh).
import FlickCore
import Foundation
import Network
import UniformTypeIdentifiers

struct Options {
    var command = ""
    var targets: [String] = []
    var texts: [String] = []
    var macName: String?
    var stateDir = URL.applicationSupportDirectory.appending(path: "flick-send", directoryHint: .isDirectory)
    var deviceName = "flick-send"
    var x = 0.5
    var y = 0.5
    var kind: ItemKind?
    var autoYes = false
    var host: String?
    var port: UInt16 = 8765
    var fingerprint: String?

    static func parse(_ arguments: [String]) throws -> Options {
        var options = Options()
        var rest = arguments.makeIterator()
        func value(_ flag: String) throws -> String {
            guard let next = rest.next() else { throw Usage("\(flag) needs a value") }
            return next
        }
        while let argument = rest.next() {
            switch argument {
            case "--to": options.macName = try value(argument)
            case "--state": options.stateDir = URL(filePath: try value(argument), directoryHint: .isDirectory)
            case "--name": options.deviceName = try value(argument)
            case "--x": options.x = Double(try value(argument)) ?? 0.5
            case "--y": options.y = Double(try value(argument)) ?? 0.5
            case "--kind":
                guard let kind = ItemKind(rawValue: try value(argument)), kind != .link else { throw Usage("bad --kind") }
                options.kind = kind
            case "--yes": options.autoYes = true
            case "--host": options.host = try value(argument)
            case "--port":
                guard let port = UInt16(try value(argument)), port > 0 else { throw Usage("bad --port") }
                options.port = port
            case "--fp": options.fingerprint = try value(argument)
            case "--text": options.texts.append(try value(argument))
            case "-h", "--help": throw Usage(nil)
            default:
                if options.command.isEmpty { options.command = argument }
                else { options.targets.append(argument) }
            }
        }
        return options
    }
}

struct Usage: Error {
    let message: String?
    init(_ message: String?) { self.message = message }
}

func printUsage(_ message: String?) {
    if let message { print("error: \(message)\n") }
    print("""
    usage:
      flick-send list
      flick-send pair [--to NAME] [--yes]
      flick-send send <file-or-url>... [--text STRING] [--to NAME] [--x 0.5] [--y 0.5] [--kind photo|video|document]
    options: --state DIR  --name DEVICE-NAME  --host HOST [--port N] [--fp FINGERPRINT]
    """)
}

/// Collects Bonjour results for a few seconds.
func discover(for seconds: Double = 3) async -> [DiscoveredMac] {
    let stream = FlickBrowser().discover()
    let task = Task { () -> [DiscoveredMac] in
        var latest: [DiscoveredMac] = []
        for await list in stream {
            latest = list
        }
        return latest
    }
    try? await Task.sleep(for: .seconds(seconds))
    task.cancel()
    return await task.value
}

func pickMac(_ macs: [DiscoveredMac], named name: String?) throws -> DiscoveredMac {
    if let name {
        guard let mac = macs.first(where: { $0.name == name }) else { throw Usage("no Mac named \(name) found") }
        return mac
    }
    guard let mac = macs.first else { throw Usage("no Macs found. Is Flick-it running?") }
    return mac
}

/// The receiver to use: the one at --host when given, else one found over Bonjour.
func target(_ options: Options, trust: any TrustStore, forSending: Bool) async throws -> DiscoveredMac {
    guard let host = options.host else { return try pickMac(await discover(), named: options.macName) }
    guard let port = NWEndpoint.Port(rawValue: options.port) else { throw Usage("bad --port") }
    var fingerprint = options.fingerprint
    if forSending, fingerprint == nil {
        // Sending needs the pinned key: with one paired receiver, that's the one.
        let peers = try trust.peers()
        guard peers.count == 1 else { throw Usage("with --host, give --fp when \(peers.count) receivers are paired") }
        fingerprint = peers[0].fingerprint
    }
    return DiscoveredMac(name: "\(host):\(port)", fingerprint: fingerprint, endpoint: .hostPort(host: NWEndpoint.Host(host), port: port))
}

func outgoingItem(for target: String, kind override: ItemKind?) throws -> OutgoingItem {
    if target.hasPrefix("http://") || target.hasPrefix("https://") {
        guard let url = LinkPolicy.validate(target) else { throw Usage("not a valid http(s) link") }
        return .link(url)
    }
    let url = URL(filePath: target)
    guard FileManager.default.fileExists(atPath: url.path) else { throw Usage("no such file \(target)") }
    let type = UTType(filenameExtension: url.pathExtension) ?? .data
    let kind = override ?? (type.conforms(to: .image) ? .photo : type.conforms(to: .movie) ? .video : .document)
    return .file(url, kind: kind, uti: type.identifier, name: url.lastPathComponent)
}

func run() async -> Int32 {
    let options: Options
    do {
        options = try Options.parse(Array(CommandLine.arguments.dropFirst()))
    } catch let usage as Usage {
        printUsage(usage.message)
        return 2
    } catch {
        return 2
    }

    let identity = FileIdentityStore(directory: options.stateDir)
    let trust = FileTrustStore(directory: options.stateDir)
    let sender = FlickSender(identity: identity, trust: trust, deviceName: options.deviceName)

    do {
        switch options.command {
        case "list":
            let paired = Set((try trust.peers()).map(\.fingerprint))
            let macs = await discover()
            if macs.isEmpty { print("No Macs found.") }
            for mac in macs {
                let state = mac.fingerprint.map { paired.contains($0) } == true ? "paired" : "not paired"
                print("\(mac.name)  [\(state)]  fp=\(mac.fingerprint ?? "-")")
            }
        case "pair":
            let mac = try await target(options, trust: trust, forSending: false)
            print("Pairing with \(mac.name)…")
            let session = try await sender.beginPairing(with: mac)
            print("Verification code: \(session.code)")
            var matches = options.autoYes
            if !options.autoYes {
                print("Does the Mac show the same code? [y/N] ", terminator: "")
                matches = readLine()?.lowercased().hasPrefix("y") == true
            }
            let peer = try await session.confirm(matches: matches)
            print("Paired with \(peer.name) (fp \(peer.fingerprint)).")
        case "send":
            guard !options.targets.isEmpty || !options.texts.isEmpty else { throw Usage("send needs a file, URL or --text") }
            var items = try options.targets.map { try outgoingItem(for: $0, kind: options.kind) }
            for (index, text) in options.texts.enumerated() {
                let url = FileManager.default.temporaryDirectory.appending(path: "flick-send-text-\(index).txt")
                try Data(text.utf8).write(to: url)
                items.append(.file(url, kind: .text, uti: "public.utf8-plain-text", name: "Text \(index + 1).txt"))
            }
            let mac = try await target(options, trust: trust, forSending: true)
            let started = Date()
            try await sender.send(items, to: mac, landing: NormalizedPoint(x: options.x, y: options.y), velocity: Vector2(dx: 0, dy: -2.5)) { progress in
                let percent = Int(progress.fraction * 100)
                print("\r\(progress.phase) \(progress.itemIndex + 1)/\(progress.itemCount)  \(percent)%   ", terminator: "")
                fflush(stdout)
            }
            print("\nLanded on \(mac.name) in \(String(format: "%.1f", Date().timeIntervalSince(started))) s.")
        default:
            printUsage(options.command.isEmpty ? nil : "unknown command \(options.command)")
            return 2
        }
        return 0
    } catch let usage as Usage {
        printUsage(usage.message)
        return 2
    } catch {
        print("\nerror: \(error.localizedDescription)")
        return 1
    }
}

exit(await run())
