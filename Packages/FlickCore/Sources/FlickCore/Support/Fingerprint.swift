import CryptoKit
import Foundation

/// Short, human-checkable identifier for a static public key.
public enum Fingerprint {
    /// Hex of the first 8 bytes of SHA-256(publicKey). 16 lowercase hex characters.
    public static func of(_ publicKey: Data) -> String {
        let digest = SHA256.hash(data: publicKey)
        return Hex.encode(Data(digest.prefix(8)))
    }

    /// True for exactly 16 lowercase hex characters.
    public static func isWellFormed(_ value: String) -> Bool {
        value.count == 16 && value.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }
}

enum Hex {
    static func encode(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    static func encode<D: Sequence>(_ bytes: D) -> String where D.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// True for a 64-character lowercase hex SHA-256 digest.
    static func isSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

extension Data {
    mutating func appendUInt32BE(_ value: UInt32) {
        append(UInt8(truncatingIfNeeded: value >> 24))
        append(UInt8(truncatingIfNeeded: value >> 16))
        append(UInt8(truncatingIfNeeded: value >> 8))
        append(UInt8(truncatingIfNeeded: value))
    }

    mutating func appendUInt64BE(_ value: UInt64) {
        for shift in stride(from: 56, through: 0, by: -8) {
            append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
        }
    }

    /// Reads a big-endian UInt32 at `offset` relative to `startIndex`, or nil if out of range.
    func readUInt32BE(at offset: Int) -> UInt32? {
        guard offset >= 0, count >= offset + 4 else { return nil }
        let i = startIndex + offset
        return UInt32(self[i]) << 24 | UInt32(self[i + 1]) << 16 | UInt32(self[i + 2]) << 8 | UInt32(self[i + 3])
    }

    static func random(count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}
