import CryptoKit
import Foundation

/// The sending side of the protocol (phone, Share Extension, CLI) over any record channel.
struct Initiator: Sendable {
    let channel: MessageChannel
    let identity: PrivateKey
    let deviceName: String

    static let handshakeTimeout: Duration = .seconds(15)
    static let decisionTimeout: Duration = .seconds(90)
    static let pairingTimeout: Duration = .seconds(180)
    static let ackTimeout: Duration = .seconds(60)

    // MARK: Pairing

    /// Runs pairing steps 1 to 6. On return both screens show `code`; the user decides next.
    func beginPairing(trust: any TrustStore) async throws -> PairingSession {
        let ephemeral = PrivateKey()
        let hello = HelloHeader(
            v: FlickService.protocolVersion, mode: .pair, name: deviceName,
            s: identity.publicKey.rawRepresentation, e: ephemeral.publicKey.rawRepresentation, commit: nil
        )
        let m1 = try await channel.send(Message(.hello, hello))
        let (reply, m2) = try await channel.expect(.hello, timeout: Self.handshakeTimeout)
        let responder = try reply.decodeHeader(HelloHeader.self)
        try Self.validate(responder, expectedMode: .pair)
        guard let commit = responder.commit, commit.count == 32 else {
            throw FlickError.protocolViolation("missing commitment")
        }
        guard responder.s != hello.s else { throw FlickError.verificationFailed }
        let sR = try HandshakeCrypto.publicKey(responder.s)
        let eR = try HandshakeCrypto.publicKey(responder.e)

        // Our nonce goes out only after the commitment is in hand.
        let nI = Data.random(count: HandshakeCrypto.nonceLength)
        let m3 = try await channel.send(Message(.pairRequest, NonceHeader(n: nI)))
        let (nonceMessage, m4) = try await channel.expect(.pairRequest, timeout: Self.handshakeTimeout)
        let nR = try nonceMessage.decodeHeader(NonceHeader.self).n
        guard nR.count == HandshakeCrypto.nonceLength else { throw FlickError.protocolViolation("bad nonce") }

        let expected = HandshakeCrypto.commitment(
            responderStatic: responder.s, responderEphemeral: responder.e,
            initiatorStatic: hello.s, initiatorEphemeral: hello.e, responderNonce: nR
        )
        guard expected == commit else { throw FlickError.verificationFailed }

        let transcript = HandshakeCrypto.transcriptHash(label: "flickit/v1/pair", messages: [m1, m2, m3, m4])
        let keys = try HandshakeCrypto.initiatorKeys(
            staticKey: identity, ephemeralKey: ephemeral, responderStatic: sR, responderEphemeral: eR, transcript: transcript
        )
        channel.enableEncryption(sendKey: keys.initiatorToResponder, receiveKey: keys.responderToInitiator)

        let peer = TrustedPeer(name: Self.cleanName(responder.name), publicKey: responder.s)
        return PairingSession(
            code: HandshakeCrypto.verificationCode(transcript: transcript),
            peer: peer, channel: channel, trust: trust
        )
    }

    // MARK: Session

    /// Session handshake against a pinned Mac. Throws `peerMismatch` if the Mac's key isn't `expected`.
    func openSession(expected: TrustedPeer) async throws {
        let ephemeral = PrivateKey()
        let hello = HelloHeader(
            v: FlickService.protocolVersion, mode: .session, name: deviceName,
            s: identity.publicKey.rawRepresentation, e: ephemeral.publicKey.rawRepresentation, commit: nil
        )
        let m1 = try await channel.send(Message(.hello, hello))
        let (reply, m2) = try await channel.expect(.hello, timeout: Self.handshakeTimeout)
        let responder = try reply.decodeHeader(HelloHeader.self)
        try Self.validate(responder, expectedMode: .session)
        guard responder.s == expected.publicKey else { throw FlickError.peerMismatch }

        let transcript = HandshakeCrypto.transcriptHash(label: "flickit/v1/session", messages: [m1, m2])
        let keys = try HandshakeCrypto.initiatorKeys(
            staticKey: identity, ephemeralKey: ephemeral,
            responderStatic: try HandshakeCrypto.publicKey(responder.s),
            responderEphemeral: try HandshakeCrypto.publicKey(responder.e),
            transcript: transcript
        )
        channel.enableEncryption(sendKey: keys.initiatorToResponder, receiveKey: keys.responderToInitiator)
    }

    // MARK: Transfer

    /// Sends one prepared item over an open session.
    func transfer(
        _ item: PreparedItem, landing: NormalizedPoint, velocity: Vector2,
        progress: @Sendable (TransferProgress) -> Void
    ) async throws {
        let total = item.size
        try await channel.send(Message(.offer, item.offer(landing: landing, velocity: velocity)))
        progress(TransferProgress(phase: .waitingForMac, sentBytes: 0, totalBytes: total))

        let (acceptMessage, _) = try await channel.expect(.accept, timeout: Self.decisionTimeout)
        let accept = try acceptMessage.decodeHeader(AcceptHeader.self)
        guard accept.id == item.id, accept.resumeOffset >= 0, accept.resumeOffset <= total else {
            throw FlickError.protocolViolation("bad accept")
        }

        var sent = accept.resumeOffset
        var acknowledged = accept.resumeOffset
        progress(TransferProgress(phase: .sending, sentBytes: sent, totalBytes: total))

        if let url = item.fileURL, sent < total {
            let handle: FileHandle
            do {
                handle = try FileHandle(forReadingFrom: url)
                try handle.seek(toOffset: UInt64(sent))
            } catch {
                throw FlickError.fileError("couldn't read the file")
            }
            defer { try? handle.close() }

            var lastReport = sent
            while sent < total {
                try Task.checkCancellation()
                let want = Int(min(Int64(ProtocolLimits.chunkSize), total - sent))
                let chunk: Data? = try autoreleasepool { try handle.read(upToCount: want) }
                guard let chunk, !chunk.isEmpty else { throw FlickError.fileError("the file changed while sending") }
                do {
                    try await channel.send(Message(.chunk, ChunkHeader(id: item.id, offset: sent), payload: chunk))
                } catch {
                    throw await surfaceRemoteError(or: error)
                }
                sent += Int64(chunk.count)

                // Flow control: never run more than the window ahead of the receiver's acks.
                while sent - acknowledged > ProtocolLimits.sendWindow {
                    acknowledged = try await readAck(for: item.id, current: acknowledged, limit: sent).offset
                }
                if sent - lastReport >= 512 * 1024 || sent == total {
                    progress(TransferProgress(phase: .sending, sentBytes: sent, totalBytes: total))
                    lastReport = sent
                }
            }
        }

        try await channel.send(Message(.complete, IDHeader(id: item.id)))
        progress(TransferProgress(phase: .verifying, sentBytes: total, totalBytes: total))
        while true {
            let ack = try await readAck(for: item.id, current: acknowledged, limit: total)
            acknowledged = ack.offset
            if ack.complete {
                guard ack.offset == total else { throw FlickError.protocolViolation("short final ack") }
                break
            }
        }
        progress(TransferProgress(phase: .landed, sentBytes: total, totalBytes: total))
    }

    // MARK: Helpers

    private func readAck(for id: UUID, current: Int64, limit: Int64) async throws -> AckHeader {
        let (message, _) = try await channel.expect(.ack, timeout: Self.ackTimeout)
        let ack = try message.decodeHeader(AckHeader.self)
        guard ack.id == id, ack.offset >= current, ack.offset <= limit else {
            throw FlickError.protocolViolation("bad ack")
        }
        return ack
    }

    /// When a send fails, the Mac may have explained why just before closing. Read it briefly.
    private func surfaceRemoteError(or error: Error) async -> Error {
        if let received = try? await channel.receive(timeout: .seconds(1)), let remote = received.message.remoteError {
            return remote
        }
        return error
    }

    static func validate(_ hello: HelloHeader, expectedMode: HandshakeMode) throws {
        guard hello.v == FlickService.protocolVersion else { throw FlickError.protocolViolation("unsupported version") }
        guard hello.mode == expectedMode else { throw FlickError.protocolViolation("unexpected mode") }
        guard hello.s.count == 32, hello.e.count == 32 else { throw FlickError.protocolViolation("bad key length") }
        guard hello.name.utf8.count <= 256 else { throw FlickError.protocolViolation("name too long") }
    }

    /// Strips control characters and caps the length of a peer-supplied device name.
    static func cleanName(_ raw: String) -> String {
        let scalars = raw.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: false
            default: true
            }
        }
        let cleaned = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        let capped = String(cleaned.prefix(ProtocolLimits.maxNameLength))
        return capped.isEmpty ? "Unnamed device" : capped
    }
}

/// A pairing in progress on the phone. Both screens show `code`; call `confirm(matches:)` once
/// the user has compared them.
public final class PairingSession: Sendable {
    public let code: String
    public let macName: String
    let peer: TrustedPeer
    private let channel: MessageChannel
    private let trust: any TrustStore
    private let remoteDecision: Task<Bool, Error>

    init(code: String, peer: TrustedPeer, channel: MessageChannel, trust: any TrustStore) {
        self.code = code
        self.macName = peer.name
        self.peer = peer
        self.channel = channel
        self.trust = trust
        // Start listening now: the Mac user may answer before ours does.
        remoteDecision = Task {
            let (message, _) = try await channel.expect(.pairConfirm, timeout: Initiator.pairingTimeout)
            return try message.decodeHeader(ConfirmHeader.self).ok
        }
    }

    /// Sends our answer and waits for the Mac's. Pins the Mac only if both said yes.
    public func confirm(matches: Bool) async throws -> TrustedPeer {
        guard matches else {
            await sendNoAndClose()
            throw FlickError.pairingRejected
        }
        defer { channel.close() }
        // The Mac may already have said no and closed, which makes our send fail. Its answer
        // explains the failure better than the closed socket does, so read it either way.
        var sendError: Error?
        do {
            try await channel.send(Message(.pairConfirm, ConfirmHeader(ok: true)))
        } catch {
            sendError = error
        }
        let remoteOK: Bool
        do {
            remoteOK = try await remoteDecision.value
        } catch {
            throw sendError ?? error
        }
        guard remoteOK else { throw FlickError.pairingRejected }
        // The Mac said yes but never got ours, so it won't pin us. Don't pin it either.
        if let sendError { throw sendError }
        try trust.add(peer)
        return peer
    }

    /// Abandons pairing. Nothing is stored.
    public func cancel() {
        Task { await sendNoAndClose() }
    }

    private func sendNoAndClose() async {
        _ = try? await channel.send(Message(.pairConfirm, ConfirmHeader(ok: false)))
        channel.close()
        remoteDecision.cancel()
    }
}
