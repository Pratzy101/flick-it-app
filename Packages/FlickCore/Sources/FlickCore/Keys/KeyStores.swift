import CryptoKit
import Foundation
import Security

// MARK: - Identity

/// Holds this device's long-term Curve25519 key-agreement key.
public protocol IdentityStore: Sendable {
    /// Returns the stored key, creating and saving one on first use.
    func loadOrCreate() throws -> Curve25519.KeyAgreement.PrivateKey
}

/// For tests and previews. Not persisted.
public struct InMemoryIdentityStore: IdentityStore {
    private let raw: Data

    public init(key: Curve25519.KeyAgreement.PrivateKey = .init()) {
        raw = key.rawRepresentation
    }

    public func loadOrCreate() throws -> Curve25519.KeyAgreement.PrivateKey {
        try .init(rawRepresentation: raw)
    }
}

/// Stores the key in a file readable only by this user (0600), with complete file protection on iOS.
/// Used by the CLI and as the fallback when the Keychain is unavailable (ad-hoc signed Mac builds).
public struct FileIdentityStore: IdentityStore {
    public let fileURL: URL

    public init(directory: URL, fileName: String = "identity.key") {
        fileURL = directory.appending(path: fileName, directoryHint: .notDirectory)
    }

    public func loadOrCreate() throws -> Curve25519.KeyAgreement.PrivateKey {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            // A key that exists but can't be read (permissions, iOS data protection while locked)
            // is an error. Minting a new one here would silently drop every pairing.
            let data: Data
            do {
                data = try Data(contentsOf: fileURL)
            } catch {
                throw FlickError.keyStore("couldn't read the stored identity")
            }
            do {
                return try .init(rawRepresentation: data)
            } catch {
                throw FlickError.keyStore("stored identity is corrupt")
            }
        }
        let key = Curve25519.KeyAgreement.PrivateKey()
        try SecureFile.write(key.rawRepresentation, to: fileURL)
        return key
    }
}

/// Stores the key as a generic-password Keychain item, this device only.
/// If the Keychain refuses for lack of entitlements and `fallbackDirectory` is set, it uses a
/// `FileIdentityStore` there instead (see Docs/DECISIONS.md).
public struct KeychainIdentityStore: IdentityStore {
    public let service: String
    public let accessGroup: String?
    public let fallbackDirectory: URL?

    /// Tests only: replaces the Keychain with a fake.
    private let itemOverride: (any SecretItem)?

    public init(service: String, accessGroup: String? = nil, fallbackDirectory: URL? = nil) {
        self.service = service
        self.accessGroup = accessGroup
        self.fallbackDirectory = fallbackDirectory
        self.itemOverride = nil
    }

    init(item: any SecretItem, fallbackDirectory: URL?) {
        self.service = "test"
        self.accessGroup = nil
        self.fallbackDirectory = fallbackDirectory
        self.itemOverride = item
    }

    public func loadOrCreate() throws -> Curve25519.KeyAgreement.PrivateKey {
        let item = itemOverride ?? KeychainItem(service: service, account: "identity", accessGroup: accessGroup)
        do {
            if let data = try item.read() {
                return try .init(rawRepresentation: data)
            }
            // Without entitlements the Keychain may report "not found" on read yet refuse writes.
            // If an earlier run already fell back to the file, keep using that key.
            if let fallbackDirectory {
                let file = FileIdentityStore(directory: fallbackDirectory)
                if FileManager.default.fileExists(atPath: file.fileURL.path) {
                    return try file.loadOrCreate()
                }
            }
            let key = Curve25519.KeyAgreement.PrivateKey()
            try item.write(key.rawRepresentation)
            return key
        } catch KeychainItem.Failure.unavailable where fallbackDirectory != nil {
            return try FileIdentityStore(directory: fallbackDirectory!).loadOrCreate()
        } catch let error as KeychainItem.Failure {
            throw FlickError.keyStore(error.description)
        }
    }
}

// MARK: - Trust

/// The devices this one has paired with.
public protocol TrustStore: Sendable {
    func peers() throws -> [TrustedPeer]
    /// Adds a peer, replacing any existing entry with the same fingerprint.
    func add(_ peer: TrustedPeer) throws
    func remove(id: String) throws
}

extension TrustStore {
    /// The pinned peer with exactly this public key, if any.
    public func peer(publicKey: Data) -> TrustedPeer? {
        (try? peers())?.first { $0.publicKey == publicKey }
    }

    public func peer(fingerprint: String) -> TrustedPeer? {
        (try? peers())?.first { $0.fingerprint == fingerprint }
    }
}

/// For tests and previews.
public final class InMemoryTrustStore: TrustStore, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [TrustedPeer]

    public init(_ peers: [TrustedPeer] = []) {
        entries = peers
    }

    public func peers() throws -> [TrustedPeer] {
        lock.withLock { entries }
    }

    public func add(_ peer: TrustedPeer) throws {
        lock.withLock {
            entries.removeAll { $0.fingerprint == peer.fingerprint }
            entries.append(peer)
        }
    }

    public func remove(id: String) throws {
        lock.withLock { entries.removeAll { $0.id == id } }
    }
}

/// JSON list in a 0600 file. Used by the CLI and as the Keychain fallback.
public final class FileTrustStore: TrustStore, @unchecked Sendable {
    public let fileURL: URL
    private let lock = NSLock()

    public init(directory: URL, fileName: String = "trusted-peers.json") {
        fileURL = directory.appending(path: fileName, directoryHint: .notDirectory)
    }

    public func peers() throws -> [TrustedPeer] {
        try lock.withLock { try load() }
    }

    public func add(_ peer: TrustedPeer) throws {
        try lock.withLock {
            var list = try load()
            list.removeAll { $0.fingerprint == peer.fingerprint }
            list.append(peer)
            try SecureFile.write(try JSONEncoder().encode(list), to: fileURL)
        }
    }

    public func remove(id: String) throws {
        try lock.withLock {
            var list = try load()
            list.removeAll { $0.id == id }
            try SecureFile.write(try JSONEncoder().encode(list), to: fileURL)
        }
    }

    private func load() throws -> [TrustedPeer] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        // Unreadable is an error, not "empty": treating it as empty would let the next `add`
        // overwrite the list and drop every other pairing.
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            throw FlickError.keyStore("couldn't read the trusted devices list")
        }
        do {
            return try JSONDecoder().decode([TrustedPeer].self, from: data)
        } catch {
            throw FlickError.keyStore("trusted devices list is corrupt")
        }
    }
}

/// JSON list in one Keychain item, with the same file fallback as `KeychainIdentityStore`.
public final class KeychainTrustStore: TrustStore, @unchecked Sendable {
    private let item: any SecretItem
    private let fallback: FileTrustStore?
    private let lock = NSLock()

    public init(service: String, accessGroup: String? = nil, fallbackDirectory: URL? = nil) {
        item = KeychainItem(service: service, account: "trusted-peers", accessGroup: accessGroup)
        fallback = fallbackDirectory.map { FileTrustStore(directory: $0) }
    }

    /// Tests only: replaces the Keychain with a fake.
    init(item: any SecretItem, fallbackDirectory: URL?) {
        self.item = item
        fallback = fallbackDirectory.map { FileTrustStore(directory: $0) }
    }

    public func peers() throws -> [TrustedPeer] {
        try lock.withLock { try load() }
    }

    public func add(_ peer: TrustedPeer) throws {
        try lock.withLock {
            var list = try load()
            list.removeAll { $0.fingerprint == peer.fingerprint }
            list.append(peer)
            try save(list)
        }
    }

    public func remove(id: String) throws {
        try lock.withLock {
            var list = try load()
            list.removeAll { $0.id == id }
            try save(list)
        }
    }

    /// Set once the Keychain refuses us; from then on the file is the only source of truth.
    /// Callers hold `lock`.
    private var usingFallback = false

    private func load() throws -> [TrustedPeer] {
        if usingFallback, let fallback { return try fallback.peers() }
        do {
            guard let data = try item.read() else {
                // Without entitlements the Keychain may say "not found" on read yet refuse writes,
                // so an earlier save may be in the file.
                if let fallback, FileManager.default.fileExists(atPath: fallback.fileURL.path) {
                    usingFallback = true
                    return try fallback.peers()
                }
                return []
            }
            return try JSONDecoder().decode([TrustedPeer].self, from: data)
        } catch KeychainItem.Failure.unavailable where fallback != nil {
            usingFallback = true
            return try fallback!.peers()
        } catch let error as KeychainItem.Failure {
            throw FlickError.keyStore(error.description)
        } catch let error as FlickError {
            throw error
        } catch {
            throw FlickError.keyStore("trusted devices list is corrupt")
        }
    }

    private func save(_ list: [TrustedPeer]) throws {
        let data = try JSONEncoder().encode(list)
        if usingFallback, let fallback {
            try SecureFile.write(data, to: fallback.fileURL)
            return
        }
        do {
            try item.write(data)
        } catch KeychainItem.Failure.unavailable where fallback != nil {
            usingFallback = true
            try SecureFile.write(data, to: fallback!.fileURL)
        } catch let error as KeychainItem.Failure {
            throw FlickError.keyStore(error.description)
        }
    }
}

// MARK: - Plumbing

/// A single stored secret. The Keychain in production; a fake in tests.
protocol SecretItem: Sendable {
    /// The stored bytes, or nil when there is no item. Throws `KeychainItem.Failure`.
    func read() throws -> Data?
    func write(_ data: Data) throws
}

/// One generic-password item in the data-protection Keychain.
struct KeychainItem: SecretItem {
    enum Failure: Error, CustomStringConvertible {
        /// Missing entitlement or no Keychain (for example an ad-hoc signed Mac build).
        case unavailable
        case status(OSStatus)

        var description: String {
            switch self {
            case .unavailable: "Keychain unavailable"
            case .status(let status): "Keychain error \(status)"
            }
        }
    }

    let service: String
    let account: String
    let accessGroup: String?

    private var baseQuery: [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    func read() throws -> Data? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess: return result as? Data
        case errSecItemNotFound: return nil
        default: throw Self.failure(status)
        }
    }

    func write(_ data: Data) throws {
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(baseQuery as CFDictionary, update as CFDictionary)
        switch status {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            var add = baseQuery
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw Self.failure(addStatus) }
        default:
            throw Self.failure(status)
        }
    }

    private static func failure(_ status: OSStatus) -> Failure {
        status == errSecMissingEntitlement || status == errSecNotAvailable ? .unavailable : .status(status)
    }
}

enum SecureFile {
    /// Atomically writes `data` readable only by this user.
    static func write(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: url, options: .atomic)
        #endif
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
