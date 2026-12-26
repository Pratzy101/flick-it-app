import CryptoKit
import Foundation

/// What the responder protocol needs from its owner (`FlickReceiver`, or a test double).
protocol ResponderHost: Sendable {
    func currentSettings() async -> ReceiverSettings
    /// Takes the single pairing slot if pairing is armed and free.
    func reservePairingSlot() async -> Bool
    func releasePairingSlot(succeeded: Bool) async
    /// Shows the code to the Mac user and waits for their answer. Must return false if cancelled.
    func decidePairing(_ request: PairingRequest) async -> Bool
    /// Asks the Mac user about an offer (only called when auto-accept is off). False if cancelled.
    func decideOffer(_ offer: IncomingOffer) async -> Bool
    func emit(_ event: ReceiverEvent) async
    /// Prevents two connections from writing the same partial file.
    func reservePartial(_ key: String) async -> Bool
    func releasePartial(_ key: String) async
    /// A paired phone opened an encrypted session on `connection`. A phone sends one flick at a
    /// time, so its older connections are stale (a route that died silently): the host closes
    /// them and returns once they have let go of their partial files, so a resume isn't "busy".
    func sessionOpened(peer: TrustedPeer, connection: UUID) async
}

/// The receiving side of the protocol (the Mac) for one connection.
struct Responder: Sendable {
    let channel: MessageChannel
    let identity: PrivateKey
    let deviceName: String
    let trust: any TrustStore
    let storage: ReceivedStorage
    let host: any ResponderHost
    /// Identifies this connection to the host (see `ResponderHost.sessionOpened`).
    var connectionID = UUID()

    static let helloTimeout: Duration = .seconds(15)
    static let idleTimeout: Duration = .seconds(30)
    static let pairingTimeout: Duration = .seconds(180)
    static let progressInterval: Int64 = 1024 * 1024

    /// Handles the connection until it closes. Never throws; failures are reported and logged as events.
    func run() async {
        defer { channel.close() }
        do {
            let (first, m1) = try await channel.receive(timeout: Self.helloTimeout)
            guard first.type == .hello else { throw FlickError.protocolViolation("expected hello") }
            let hello = try first.decodeHeader(HelloHeader.self)
            guard hello.v == FlickService.protocolVersion else { throw FlickError.protocolViolation("unsupported version") }
            guard hello.s.count == 32, hello.e.count == 32, hello.commit == nil else {
                throw FlickError.protocolViolation("bad hello")
            }
            switch hello.mode {
            case .pair: try await runPairing(hello, m1)
            case .session: try await runSession(hello, m1)
            }
        } catch FlickError.connectionClosed {
            // Peer went away; nothing to report.
        } catch let error as FlickError {
            FlickLog.network.notice("Responder ending with \(Self.wireCode(for: error).rawValue, privacy: .public)")
            await channel.sendErrorAndClose(Self.wireCode(for: error), limit: Self.limit(for: error))
        } catch {
            await channel.sendErrorAndClose(.internalError)
        }
    }

    // MARK: Pairing

    private func runPairing(_ hello: HelloHeader, _ m1: Data) async throws {
        FlickLog.network.notice("Pairing hello received")
        guard await host.reservePairingSlot() else {
            FlickLog.network.notice("Pairing refused: Pair New Device is not open")
            await channel.sendErrorAndClose(.pairingClosed)
            return
        }
        var succeeded = false
        var request: PairingRequest?
        do {
            let peer = try await pair(hello, m1, request: &request)
            succeeded = true
            await host.releasePairingSlot(succeeded: true)
            if let request { await host.emit(.pairingFinished(request.id, .success(peer))) }
        } catch {
            if !succeeded { await host.releasePairingSlot(succeeded: false) }
            if let request {
                let flick = (error as? FlickError) ?? .verificationFailed
                await host.emit(.pairingFinished(request.id, .failure(flick == .connectionClosed ? .pairingRejected : flick)))
            }
            throw error
        }
    }

    private func pair(_ hello: HelloHeader, _ m1: Data, request: inout PairingRequest?) async throws -> TrustedPeer {
        guard hello.s != identity.publicKey.rawRepresentation else { throw FlickError.verificationFailed }
        let sI = try HandshakeCrypto.publicKey(hello.s)
        let eI = try HandshakeCrypto.publicKey(hello.e)
        let ephemeral = PrivateKey()
        let nR = Data.random(count: HandshakeCrypto.nonceLength)
        let commit = HandshakeCrypto.commitment(
            responderStatic: identity.publicKey.rawRepresentation, responderEphemeral: ephemeral.publicKey.rawRepresentation,
            initiatorStatic: hello.s, initiatorEphemeral: hello.e, responderNonce: nR
        )
        let reply = HelloHeader(
            v: FlickService.protocolVersion, mode: .pair, name: deviceName,
            s: identity.publicKey.rawRepresentation, e: ephemeral.publicKey.rawRepresentation, commit: commit
        )
        let m2 = try await channel.send(Message(.hello, reply))
        let (nonceMessage, m3) = try await channel.expect(.pairRequest, timeout: Self.helloTimeout)
        let nI = try nonceMessage.decodeHeader(NonceHeader.self).n
        guard nI.count == HandshakeCrypto.nonceLength else { throw FlickError.protocolViolation("bad nonce") }
        let m4 = try await channel.send(Message(.pairRequest, NonceHeader(n: nR)))

        let transcript = HandshakeCrypto.transcriptHash(label: "flickit/v1/pair", messages: [m1, m2, m3, m4])
        let keys = try HandshakeCrypto.responderKeys(
            staticKey: identity, ephemeralKey: ephemeral, initiatorStatic: sI, initiatorEphemeral: eI, transcript: transcript
        )
        channel.enableEncryption(sendKey: keys.responderToInitiator, receiveKey: keys.initiatorToResponder)

        let pending = PairingRequest(
            id: UUID(), peerName: Initiator.cleanName(hello.name),
            code: HandshakeCrypto.verificationCode(transcript: transcript)
        )
        request = pending

        // Both answers are needed; either "no" ends it at once. The Mac says "yes" on the wire only
        // after both users agreed and it has pinned the phone, so the phone (which pins on receiving
        // that yes) always pins last. If the final message is lost, the Mac holds an extra key for a
        // device that really owns it, which is harmless; the reverse would strand the phone.
        try await withThrowingTaskGroup(of: PairAnswer.self) { group in
            group.addTask { [host] in .local(await host.decidePairing(pending)) }
            group.addTask { [channel] in
                let (message, _) = try await channel.expect(.pairConfirm, timeout: Self.pairingTimeout)
                return .remote(try message.decodeHeader(ConfirmHeader.self).ok)
            }
            // Once the phone has answered nobody reads the socket, so without a deadline an
            // unanswered code would hold the single pairing slot forever, and a late "Codes Match"
            // would pin a phone that gave up (and stopped showing its code) long ago.
            group.addTask {
                try await Task.sleep(for: Self.pairingTimeout)
                throw FlickError.timedOut
            }
            var local: Bool?
            var remote: Bool?
            while local != true || remote != true {
                guard let answer = try await group.next() else { break }
                switch answer {
                case .local(let ok):
                    local = ok
                    if !ok {
                        _ = try? await channel.send(Message(.pairConfirm, ConfirmHeader(ok: false)))
                        group.cancelAll()
                        throw FlickError.pairingRejected
                    }
                case .remote(let ok):
                    remote = ok
                    if !ok { group.cancelAll(); throw FlickError.pairingRejected }
                }
            }
            group.cancelAll()
        }

        let peer = TrustedPeer(name: pending.peerName, publicKey: hello.s)
        try trust.add(peer)
        try await channel.send(Message(.pairConfirm, ConfirmHeader(ok: true)))
        return peer
    }

    private enum PairAnswer: Sendable {
        case local(Bool)
        case remote(Bool)
    }

    // MARK: Session

    private func runSession(_ hello: HelloHeader, _ m1: Data) async throws {
        guard let peer = trust.peer(publicKey: hello.s) else {
            await channel.sendErrorAndClose(.notPaired)
            return
        }
        let sI = try HandshakeCrypto.publicKey(hello.s)
        let eI = try HandshakeCrypto.publicKey(hello.e)
        let ephemeral = PrivateKey()
        let reply = HelloHeader(
            v: FlickService.protocolVersion, mode: .session, name: deviceName,
            s: identity.publicKey.rawRepresentation, e: ephemeral.publicKey.rawRepresentation, commit: nil
        )
        let m2 = try await channel.send(Message(.hello, reply))
        let transcript = HandshakeCrypto.transcriptHash(label: "flickit/v1/session", messages: [m1, m2])
        let keys = try HandshakeCrypto.responderKeys(
            staticKey: identity, ephemeralKey: ephemeral, initiatorStatic: sI, initiatorEphemeral: eI, transcript: transcript
        )
        channel.enableEncryption(sendKey: keys.responderToInitiator, receiveKey: keys.initiatorToResponder)
        await host.sessionOpened(peer: peer, connection: connectionID)

        // One connection may carry several items, one after another.
        while true {
            let message: Message
            do {
                message = try await channel.receive(timeout: Self.idleTimeout).message
            } catch FlickError.connectionClosed, FlickError.timedOut {
                return
            }
            guard message.type == .offer else {
                if message.type == .cancel { continue }
                throw FlickError.protocolViolation("expected offer")
            }
            try await receiveItem(message, from: peer)
        }
    }

    // MARK: Transfer

    private func receiveItem(_ message: Message, from peer: TrustedPeer) async throws {
        let settings = await host.currentSettings()
        let offer = try ValidatedOffer.validate(try message.decodeHeader(OfferHeader.self), maxBytes: settings.maxItemBytes)
        var timing = TransferTiming(kind: offer.kind, size: offer.size)
        // Written as a subtraction: `offer.size + margin` overflows (and traps) for a hostile
        // size near Int64.max when the receiver's cap allows it.
        if offer.kind != .link, let capacity = storage.availableCapacity(), capacity - offer.size < 64 * 1024 * 1024 {
            await channel.sendErrorAndClose(.noSpace)
            return
        }
        timing.capacityChecked()

        let incoming = IncomingOffer(
            id: offer.id, peerName: peer.name, kind: offer.kind, name: offer.name, size: offer.size,
            landing: offer.landing, velocity: offer.velocity, link: offer.link
        )
        await host.emit(.offerReceived(incoming))
        let accepted = settings.autoAccept ? true : await host.decideOffer(incoming)
        guard accepted else {
            await host.emit(.transferFailed(offer.id, .declined))
            await channel.sendErrorAndClose(.declined)
            return
        }

        if let link = offer.link {
            try await channel.send(Message(.accept, AcceptHeader(id: offer.id, resumeOffset: 0)))
            let (complete, _) = try await channel.expect(.complete, timeout: Self.idleTimeout)
            guard try complete.decodeHeader(IDHeader.self).id == offer.id else { throw FlickError.protocolViolation("wrong id") }
            try await channel.send(Message(.ack, AckHeader(id: offer.id, offset: 0, complete: true)))
            await host.emit(.itemReceived(received(offer, peer: peer, fileURL: nil, link: link)))
            return
        }

        let key = "\(offer.sha256)-\(offer.size)"
        guard await host.reservePartial(key) else {
            await host.emit(.transferFailed(offer.id, .remote(code: "busy", message: "Already receiving this item.")))
            await channel.sendErrorAndClose(.busy)
            return
        }
        do {
            try await receiveFile(offer, from: peer, timing: &timing)
            await host.releasePartial(key)
            timing.logFinished()
        } catch {
            await host.releasePartial(key)
            let flick = (error as? FlickError) ?? .fileError("receive failed")
            timing.logStopped(flick)
            await host.emit(.transferFailed(offer.id, flick))
            throw error
        }
    }

    private func receiveFile(_ offer: ValidatedOffer, from peer: TrustedPeer, timing: inout TransferTiming) async throws {
        let file: IncomingFile
        do {
            file = try IncomingFile(
                url: storage.partialURL(sha256: offer.sha256, size: offer.size),
                expectedSize: offer.size, expectedDigest: offer.sha256
            )
        } catch let error as FlickError {
            throw error
        } catch {
            throw FlickError.fileError("couldn't prepare the file")
        }

        try await channel.send(Message(.accept, AcceptHeader(id: offer.id, resumeOffset: file.written)))
        timing.accepted(resumingAt: file.written)
        var lastAck = file.written
        var lastProgress = file.written
        await host.emit(.progress(offer.id, received: file.written, total: offer.size))

        while true {
            let message: Message
            do {
                message = try await channel.receive(timeout: Self.idleTimeout).message
            } catch {
                // Keep the partial so the next attempt resumes.
                throw error
            }
            switch message.type {
            case .chunk:
                let header = try message.decodeHeader(ChunkHeader.self)
                guard header.id == offer.id else { throw FlickError.protocolViolation("wrong id") }
                try file.append(message.payload, at: header.offset)
                timing.received(upTo: file.written)
                if file.written - lastProgress >= Self.progressInterval || file.written == offer.size {
                    await host.emit(.progress(offer.id, received: file.written, total: offer.size))
                    lastProgress = file.written
                }
                if file.written - lastAck >= ProtocolLimits.ackInterval {
                    try await channel.send(Message(.ack, AckHeader(id: offer.id, offset: file.written, complete: false)))
                    lastAck = file.written
                }
            case .complete:
                guard try message.decodeHeader(IDHeader.self).id == offer.id else { throw FlickError.protocolViolation("wrong id") }
                guard file.written == offer.size else { throw FlickError.protocolViolation("complete before all data") }
                timing.dataComplete()
                guard try file.verify() else {
                    file.discard()
                    throw FlickError.hashMismatch
                }
                let saved = try storage.finalize(partial: file.url, name: offer.name)
                try await channel.send(Message(.ack, AckHeader(id: offer.id, offset: offer.size, complete: true)))
                await host.emit(.itemReceived(received(offer, peer: peer, fileURL: saved, link: nil)))
                return
            case .cancel:
                throw FlickError.cancelled
            case .error:
                throw message.remoteError ?? .cancelled
            default:
                throw FlickError.protocolViolation("unexpected \(message.type)")
            }
        }
    }

    private func received(_ offer: ValidatedOffer, peer: TrustedPeer, fileURL: URL?, link: URL?) -> ReceivedItem {
        ReceivedItem(
            id: offer.id, kind: offer.kind, fileURL: fileURL, link: link,
            name: fileURL?.lastPathComponent ?? offer.name, size: offer.size,
            landing: offer.landing, velocity: offer.velocity, peerName: peer.name, receivedAt: Date()
        )
    }

    // MARK: Error mapping

    static func wireCode(for error: FlickError) -> WireErrorCode {
        switch error {
        case .notPaired: .notPaired
        case .pairingClosed: .pairingClosed
        case .pairingRejected, .verificationFailed: .pairingRejected
        case .declined: .declined
        case .tooLarge: .tooLarge
        case .badOffer, .unsupportedLink: .badOffer
        case .hashMismatch: .hashMismatch
        case .cancelled: .cancelled
        case .protocolViolation, .peerMismatch: .protocolError
        default: .internalError
        }
    }

    static func limit(for error: FlickError) -> Int64? {
        if case .tooLarge(let limit) = error { return limit }
        return nil
    }
}
