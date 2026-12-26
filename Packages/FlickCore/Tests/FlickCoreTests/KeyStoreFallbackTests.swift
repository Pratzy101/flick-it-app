import CryptoKit
import Foundation
import Testing
@testable import FlickCore

/// Behaves like the data-protection Keychain in an ad-hoc signed Mac build:
/// reads say "not found", writes are refused for lack of entitlements.
final class EntitlementlessKeychain: SecretItem, @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    private var writes = 0

    func read() throws -> Data? {
        lock.withLock { reads += 1 }
        return nil
    }

    func write(_ data: Data) throws {
        lock.withLock { writes += 1 }
        throw KeychainItem.Failure.unavailable
    }

    var writeAttempts: Int { lock.withLock { writes } }
}

/// A Keychain that works, for the happy path.
final class WorkingKeychain: SecretItem, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data?
    func read() throws -> Data? { lock.withLock { stored } }
    func write(_ data: Data) throws { lock.withLock { stored = data } }
}

@Suite("Key stores fall back to files when the Keychain refuses writes")
struct KeyStoreFallbackTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "flickit-keystore-\(UUID().uuidString)")

    /// Regression for the bug the live end-to-end run found: a pairing saved to the fallback file
    /// was never read back, so the Mac answered notPaired right after pairing.
    @Test func trustSavedToTheFallbackIsReadBack() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = KeychainTrustStore(item: EntitlementlessKeychain(), fallbackDirectory: directory)
        let peer = TrustedPeer(name: "Phone", publicKey: PrivateKey().publicKey.rawRepresentation)
        try store.add(peer)
        #expect(try store.peers().map(\.fingerprint) == [peer.fingerprint])
        #expect(store.peer(publicKey: peer.publicKey) != nil)
    }

    @Test func aFreshStoreFindsAnEarlierRunsFallbackFile() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let peer = TrustedPeer(name: "Phone", publicKey: PrivateKey().publicKey.rawRepresentation)
        try KeychainTrustStore(item: EntitlementlessKeychain(), fallbackDirectory: directory).add(peer)

        // Next launch: a new store, and the Keychain still says "not found".
        let relaunched = KeychainTrustStore(item: EntitlementlessKeychain(), fallbackDirectory: directory)
        #expect(relaunched.peer(publicKey: peer.publicKey) != nil)
    }

    @Test func secondAddKeepsTheFirst() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = KeychainTrustStore(item: EntitlementlessKeychain(), fallbackDirectory: directory)
        let a = TrustedPeer(name: "A", publicKey: PrivateKey().publicKey.rawRepresentation)
        let b = TrustedPeer(name: "B", publicKey: PrivateKey().publicKey.rawRepresentation)
        try store.add(a)
        try store.add(b)
        #expect(Set(try store.peers().map(\.name)) == ["A", "B"])
    }

    @Test func identityStaysTheSameAcrossLaunches() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try KeychainIdentityStore(item: EntitlementlessKeychain(), fallbackDirectory: directory).loadOrCreate()
        let keychain = EntitlementlessKeychain()
        let second = try KeychainIdentityStore(item: keychain, fallbackDirectory: directory).loadOrCreate()
        #expect(first.publicKey.rawRepresentation == second.publicKey.rawRepresentation)
        // With a fallback file present it doesn't even try the Keychain again.
        #expect(keychain.writeAttempts == 0)
    }

    @Test func withoutAFallbackTheFailureIsReported() {
        let store = KeychainTrustStore(item: EntitlementlessKeychain(), fallbackDirectory: nil)
        let peer = TrustedPeer(name: "Phone", publicKey: PrivateKey().publicKey.rawRepresentation)
        #expect(throws: FlickError.self) { try store.add(peer) }
    }

    @Test func aWorkingKeychainNeverTouchesTheFallback() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = KeychainTrustStore(item: WorkingKeychain(), fallbackDirectory: directory)
        try store.add(TrustedPeer(name: "Phone", publicKey: PrivateKey().publicKey.rawRepresentation))
        #expect(try store.peers().count == 1)
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "trusted-peers.json").path))
    }
}
