import CryptoKit
import Foundation

typealias PrivateKey = Curve25519.KeyAgreement.PrivateKey
typealias PublicKey = Curve25519.KeyAgreement.PublicKey

/// Directional keys for one connection.
struct SessionKeys: Sendable {
    let initiatorToResponder: SymmetricKey
    let responderToInitiator: SymmetricKey
}

/// The pure cryptographic pieces of the handshake (see Docs/ARCHITECTURE.md, "Handshake").
/// CryptoKit only; no primitives are implemented here.
enum HandshakeCrypto {
    static let nonceLength = 32

    /// Responder's commitment to its keys and nonce, sent before it learns the initiator's nonce.
    static func commitment(
        responderStatic sR: Data, responderEphemeral eR: Data,
        initiatorStatic sI: Data, initiatorEphemeral eI: Data,
        responderNonce nR: Data
    ) -> Data {
        var hasher = SHA256()
        hasher.update(data: Data("flickit/v1/commit".utf8))
        for part in [sR, eR, sI, eI, nR] {
            hasher.update(data: lengthPrefixed(part))
        }
        return Data(hasher.finalize())
    }

    /// SHA-256 over a label and the exact encoded handshake messages, each length-prefixed.
    static func transcriptHash(label: String, messages: [Data]) -> Data {
        var hasher = SHA256()
        hasher.update(data: Data(label.utf8))
        for message in messages {
            hasher.update(data: lengthPrefixed(message))
        }
        return Data(hasher.finalize())
    }

    /// The 6-digit verification code both screens show during pairing.
    static func verificationCode(transcript: Data) -> String {
        let bytes = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: transcript),
            info: Data("flickit/v1 sas".utf8),
            outputByteCount: 4
        ).withUnsafeBytes { Data($0) }
        let value = bytes.readUInt32BE(at: 0) ?? 0
        return String(format: "%06u", value % 1_000_000)
    }

    /// Initiator side: `DH(eI,eR) || DH(sI,eR) || DH(eI,sR)` through HKDF, salted with the transcript.
    static func initiatorKeys(
        staticKey sI: PrivateKey, ephemeralKey eI: PrivateKey,
        responderStatic sR: PublicKey, responderEphemeral eR: PublicKey,
        transcript: Data
    ) throws -> SessionKeys {
        let ikm = try concat([
            eI.sharedSecretFromKeyAgreement(with: eR),
            sI.sharedSecretFromKeyAgreement(with: eR),
            eI.sharedSecretFromKeyAgreement(with: sR),
        ])
        return derive(ikm: ikm, transcript: transcript)
    }

    /// Responder side of the same three DH operations, in the same order.
    static func responderKeys(
        staticKey sR: PrivateKey, ephemeralKey eR: PrivateKey,
        initiatorStatic sI: PublicKey, initiatorEphemeral eI: PublicKey,
        transcript: Data
    ) throws -> SessionKeys {
        let ikm = try concat([
            eR.sharedSecretFromKeyAgreement(with: eI),
            eR.sharedSecretFromKeyAgreement(with: sI),
            sR.sharedSecretFromKeyAgreement(with: eI),
        ])
        return derive(ikm: ikm, transcript: transcript)
    }

    /// Parses a raw 32-byte public key, rejecting wrong lengths and the all-zero key.
    static func publicKey(_ raw: Data) throws -> PublicKey {
        guard raw.count == 32, raw.contains(where: { $0 != 0 }) else {
            throw FlickError.protocolViolation("bad public key")
        }
        do {
            return try PublicKey(rawRepresentation: raw)
        } catch {
            throw FlickError.protocolViolation("bad public key")
        }
    }

    private static func derive(ikm: Data, transcript: Data) -> SessionKeys {
        let okm = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm),
            salt: transcript,
            info: Data("flickit/v1 keys".utf8),
            outputByteCount: 64
        ).withUnsafeBytes { Data($0) }
        return SessionKeys(
            initiatorToResponder: SymmetricKey(data: okm.prefix(32)),
            responderToInitiator: SymmetricKey(data: okm.suffix(32))
        )
    }

    /// Concatenates DH outputs, rejecting any all-zero result (a low-order public key).
    private static func concat(_ secrets: [SharedSecret]) throws -> Data {
        var ikm = Data()
        for secret in secrets {
            let bytes = secret.withUnsafeBytes { Data($0) }
            guard bytes.contains(where: { $0 != 0 }) else {
                throw FlickError.verificationFailed
            }
            ikm.append(bytes)
        }
        return ikm
    }

    private static func lengthPrefixed(_ data: Data) -> Data {
        var out = Data(capacity: data.count + 4)
        out.appendUInt32BE(UInt32(data.count))
        out.append(data)
        return out
    }
}

/// ChaCha20-Poly1305 for one direction. The nonce is an implicit counter, so a replayed,
/// dropped or reordered record fails to open.
struct RecordCipher: Sendable {
    private let key: SymmetricKey
    private(set) var counter: UInt64 = 0
    private static let associatedData = Data("flickit/v1".utf8)
    static let tagLength = 16

    init(key: SymmetricKey) {
        self.key = key
    }

    mutating func seal(_ plaintext: Data) throws -> Data {
        let box = try ChaChaPoly.seal(plaintext, using: key, nonce: try nextNonce(), authenticating: Self.associatedData)
        counter += 1
        return box.ciphertext + box.tag
    }

    mutating func open(_ record: Data) throws -> Data {
        guard record.count >= Self.tagLength else {
            throw FlickError.protocolViolation("record too short")
        }
        do {
            let box = try ChaChaPoly.SealedBox(
                nonce: try nextNonce(),
                ciphertext: record.prefix(record.count - Self.tagLength),
                tag: record.suffix(Self.tagLength)
            )
            let plaintext = try ChaChaPoly.open(box, using: key, authenticating: Self.associatedData)
            counter += 1
            return plaintext
        } catch {
            throw FlickError.protocolViolation("record failed authentication")
        }
    }

    private func nextNonce() throws -> ChaChaPoly.Nonce {
        guard counter < UInt64.max else { throw FlickError.protocolViolation("nonce exhausted") }
        var bytes = Data(repeating: 0, count: 4)
        bytes.appendUInt64BE(counter)
        return try ChaChaPoly.Nonce(data: bytes)
    }
}
