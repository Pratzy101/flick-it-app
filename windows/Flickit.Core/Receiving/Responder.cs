using System.Diagnostics;
using System.Security.Cryptography;

namespace Flickit.Core;

public sealed record ReceiverSettings(bool AutoAccept, long MaxItemBytes, string DeviceName);

/// <summary>A pairing waiting for the user: both screens show <see cref="Code"/>.</summary>
public sealed record PairingRequest(Guid Id, string PeerName, string Code);

public sealed record IncomingOffer(
    Guid Id, string PeerName, ItemKind Kind, string Name, long Size, NormalizedPoint Landing, Vector2 Velocity, Uri? Link);

/// <summary>Per-item timing, like the Mac's log line (D32). Times in seconds.</summary>
public sealed record TransferTiming(long Size, long ResumeOffset, double FirstData, double Data, double MegabytesPerSecond, double VerifyAndSave, double Total);

public sealed record ReceivedItem(
    Guid Id, ItemKind Kind, string? FilePath, Uri? Link, string Name, long Size, string Sha256,
    NormalizedPoint Landing, Vector2 Velocity, string PeerName, DateTimeOffset ReceivedAt, TransferTiming? Timing);

public abstract record ReceiverEvent
{
    public sealed record Listening(System.Net.IPEndPoint Endpoint, string Fingerprint) : ReceiverEvent;
    public sealed record PairingRequested(PairingRequest Request) : ReceiverEvent;
    public sealed record PairingFinished(Guid Id, TrustedPeer? Peer, string? Failure) : ReceiverEvent;
    public sealed record OfferReceived(IncomingOffer Offer) : ReceiverEvent;
    public sealed record Progress(Guid Id, long Received, long Total) : ReceiverEvent;
    public sealed record ItemReceived(ReceivedItem Item) : ReceiverEvent;
    public sealed record TransferFailed(Guid Id, string Reason) : ReceiverEvent;
    public sealed record ConnectionEnded(Guid Connection, string? SentCode, string? Reason) : ReceiverEvent;
}

/// <summary>What the responder needs from its owner (<see cref="FlickReceiver"/>, or a test double).</summary>
public interface IResponderHost
{
    ReceiverSettings CurrentSettings { get; }
    /// <summary>Takes the single pairing slot if pairing is armed and free.</summary>
    bool ReservePairingSlot();
    void ReleasePairingSlot(bool succeeded);
    /// <summary>Shows the code and waits for the user's answer. Must return false if cancelled.</summary>
    Task<bool> DecidePairingAsync(PairingRequest request, CancellationToken cancellationToken);
    /// <summary>Asks the user about an offer (only when auto-accept is off). False if cancelled.</summary>
    Task<bool> DecideOfferAsync(IncomingOffer offer, CancellationToken cancellationToken);
    void Emit(ReceiverEvent receiverEvent);
    /// <summary>Prevents two connections from writing the same partial file.</summary>
    bool ReservePartial(string key);
    void ReleasePartial(string key);
    /// <summary>
    /// A paired phone opened a session. A phone sends one flick at a time, so its older connections
    /// are stale: the host closes them and returns once they have let go of their partials (D30).
    /// </summary>
    Task SessionOpenedAsync(TrustedPeer peer, Guid connection);
}

/// <summary>
/// The receiving side of protocol v1 for one connection: a port of the Swift <c>Responder</c>.
/// The initiator is always the phone; this is the computer.
/// </summary>
public sealed class Responder(
    MessageChannel channel, X25519DiffieHellman identity, ITrustStore trust, ReceivedStorage storage, IResponderHost host)
{
    public static readonly TimeSpan HelloTimeout = TimeSpan.FromSeconds(15);
    public static readonly TimeSpan IdleTimeout = TimeSpan.FromSeconds(30);
    public static readonly TimeSpan PairingTimeout = TimeSpan.FromSeconds(180);
    const long ProgressInterval = 1024 * 1024;

    readonly byte[] identityPublic = identity.ExportPublicKey();

    /// <summary>Identifies this connection to the host.</summary>
    public Guid ConnectionId { get; } = Guid.NewGuid();

    /// <summary>The paired peer once a session is open.</summary>
    public TrustedPeer? Peer { get; private set; }

    /// <summary>Handles the connection until it closes. Never throws; failures become events and an error message.</summary>
    public async Task RunAsync(CancellationToken cancellationToken = default)
    {
        string? sentCode = null;
        string? reason = null;
        try
        {
            var (first, raw) = await channel.ReceiveAsync(HelloTimeout, cancellationToken).ConfigureAwait(false);
            if (first.Type != MessageType.Hello) throw new ProtocolViolationException("expected hello");
            var hello = first.DecodeHeader<HelloHeader>();
            var m1 = raw.ToArray();
            if (hello.V != ProtocolLimits.ProtocolVersion) throw new ProtocolViolationException("unsupported version");
            if (hello.S.Length != HandshakeCrypto.KeyLength || hello.E.Length != HandshakeCrypto.KeyLength || hello.Commit is not null)
            {
                throw new ProtocolViolationException("bad hello");
            }
            if (hello.Mode == HandshakeMode.Pair) await RunPairingAsync(hello, m1, cancellationToken).ConfigureAwait(false);
            else await RunSessionAsync(hello, m1, cancellationToken).ConfigureAwait(false);
        }
        catch (ConnectionClosedException)
        {
            // The peer went away; nothing to report.
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            reason = "receiver stopping";
        }
        catch (RemoteErrorException error)
        {
            reason = "peer reported " + error.Code;
        }
        catch (FlickProtocolException error)
        {
            sentCode = WireCode(error);
            reason = error.Message;
            await channel.SendErrorAndCloseAsync(sentCode, (error as TransferException)?.Limit).ConfigureAwait(false);
        }
        catch (Exception error) when (error is not OutOfMemoryException)
        {
            // A bug, not a refusal: keep the whole trace in the local log (never sent to the peer).
            sentCode = WireErrorCodes.InternalError;
            reason = error.ToString();
            await channel.SendErrorAndCloseAsync(sentCode).ConfigureAwait(false);
        }
        finally
        {
            channel.Close();
            host.Emit(new ReceiverEvent.ConnectionEnded(ConnectionId, sentCode, reason));
        }
    }

    // MARK: Pairing

    async Task RunPairingAsync(HelloHeader hello, byte[] m1, CancellationToken cancellationToken)
    {
        if (!host.ReservePairingSlot())
        {
            throw new TransferException(WireErrorCodes.PairingClosed, "pairing is not open");
        }
        var succeeded = false;
        PairingRequest? request = null;
        try
        {
            var peer = await PairAsync(hello, m1, pending => request = pending, cancellationToken).ConfigureAwait(false);
            succeeded = true;
            host.ReleasePairingSlot(succeeded: true);
            host.Emit(new ReceiverEvent.PairingFinished(request!.Id, peer, null));
        }
        catch (Exception error)
        {
            if (!succeeded) host.ReleasePairingSlot(succeeded: false);
            if (request is not null)
            {
                var failure = error switch
                {
                    ConnectionClosedException or RemoteErrorException => WireErrorCodes.PairingRejected,
                    FlickProtocolException => error.Message,
                    _ => error.ToString(),
                };
                host.Emit(new ReceiverEvent.PairingFinished(request.Id, null, failure));
            }
            throw;
        }
    }

    async Task<TrustedPeer> PairAsync(HelloHeader hello, byte[] m1, Action<PairingRequest> onRequest, CancellationToken cancellationToken)
    {
        if (hello.S.AsSpan().SequenceEqual(identityPublic)) throw new VerificationFailedException();
        using var sI = HandshakeCrypto.ImportPeerKey(hello.S);
        using var eI = HandshakeCrypto.ImportPeerKey(hello.E);
        using var ephemeral = X25519DiffieHellman.GenerateKey();
        var ephemeralPublic = ephemeral.ExportPublicKey();
        var nR = RandomNumberGenerator.GetBytes(HandshakeCrypto.NonceLength);
        var commit = HandshakeCrypto.Commitment(identityPublic, ephemeralPublic, hello.S, hello.E, nR);
        var reply = new HelloHeader
        {
            V = ProtocolLimits.ProtocolVersion, Mode = HandshakeMode.Pair, Name = host.CurrentSettings.DeviceName,
            S = identityPublic, E = ephemeralPublic, Commit = commit,
        };
        var m2 = await channel.SendAsync(Message.Create(MessageType.Hello, reply), keepPlaintext: true, cancellationToken).ConfigureAwait(false);
        var (nonceMessage, raw3) = await channel.ExpectAsync(MessageType.PairRequest, HelloTimeout, cancellationToken).ConfigureAwait(false);
        var nI = nonceMessage.DecodeHeader<NonceHeader>().N;
        var m3 = raw3.ToArray();
        if (nI.Length != HandshakeCrypto.NonceLength) throw new ProtocolViolationException("bad nonce");
        var m4 = await channel.SendAsync(Message.Create(MessageType.PairRequest, new NonceHeader { N = nR }), keepPlaintext: true, cancellationToken)
            .ConfigureAwait(false);

        var transcript = HandshakeCrypto.TranscriptHash(HandshakeCrypto.PairLabel, m1, m2!, m3, m4!);
        using (var keys = HandshakeCrypto.ResponderKeys(identity, ephemeral, sI, eI, transcript))
        {
            channel.EnableEncryption(keys.ResponderToInitiator, keys.InitiatorToResponder);
        }
        var pending = new PairingRequest(Guid.NewGuid(), DeviceName.Clean(hello.Name), HandshakeCrypto.VerificationCode(transcript));
        onRequest(pending);
        host.Emit(new ReceiverEvent.PairingRequested(pending));

        // Both answers are needed and either "no" ends it at once. This side says "yes" on the wire
        // only after both users agreed and it has pinned the phone, so the phone always pins last.
        // The deadline keeps an unanswered code from holding the only pairing slot forever.
        using var decision = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        decision.CancelAfter(PairingTimeout);
        // Each answer is tracked by its own variable, never by comparing task objects: .NET hands out
        // one cached task for every async method that finishes at once with true, so an instant local
        // yes and an already-buffered remote yes can be the same object.
        var local = host.DecidePairingAsync(pending, decision.Token);
        var remote = RemoteConfirmAsync(decision.Token);
        bool localAnswered = false, remoteAnswered = false;
        while (!(localAnswered && remoteAnswered))
        {
            try
            {
                Task[] waiting = localAnswered ? [remote] : remoteAnswered ? [local] : [local, remote];
                await Task.WhenAny(waiting).WaitAsync(decision.Token).ConfigureAwait(false);
                if (!localAnswered && local.IsCompleted)
                {
                    localAnswered = true;
                    if (!await local.ConfigureAwait(false))
                    {
                        try
                        {
                            await channel.SendAsync(Message.Create(MessageType.PairConfirm, new ConfirmHeader { Ok = false }), cancellationToken: cancellationToken)
                                .ConfigureAwait(false);
                        }
                        catch (ConnectionClosedException)
                        {
                        }
                        await decision.CancelAsync().ConfigureAwait(false);
                        throw new TransferException(WireErrorCodes.PairingRejected, "pairing rejected here");
                    }
                }
                if (!remoteAnswered && remote.IsCompleted)
                {
                    remoteAnswered = true;
                    if (!await remote.ConfigureAwait(false))
                    {
                        await decision.CancelAsync().ConfigureAwait(false);
                        throw new TransferException(WireErrorCodes.PairingRejected, "pairing rejected by the phone");
                    }
                }
            }
            catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
            {
                throw new PeerTimeoutException();
            }
        }

        var peer = new TrustedPeer(pending.PeerName, hello.S, DateTimeOffset.UtcNow);
        trust.Add(peer);
        await channel.SendAsync(Message.Create(MessageType.PairConfirm, new ConfirmHeader { Ok = true }), cancellationToken: cancellationToken)
            .ConfigureAwait(false);
        return peer;
    }

    async Task<bool> RemoteConfirmAsync(CancellationToken cancellationToken)
    {
        var (message, _) = await channel.ExpectAsync(MessageType.PairConfirm, PairingTimeout, cancellationToken).ConfigureAwait(false);
        return message.DecodeHeader<ConfirmHeader>().Ok;
    }

    // MARK: Session

    async Task RunSessionAsync(HelloHeader hello, byte[] m1, CancellationToken cancellationToken)
    {
        if (trust.Find(hello.S) is not { } peer)
        {
            throw new TransferException(WireErrorCodes.NotPaired, "not paired");
        }
        using var sI = HandshakeCrypto.ImportPeerKey(hello.S);
        using var eI = HandshakeCrypto.ImportPeerKey(hello.E);
        using var ephemeral = X25519DiffieHellman.GenerateKey();
        var reply = new HelloHeader
        {
            V = ProtocolLimits.ProtocolVersion, Mode = HandshakeMode.Session, Name = host.CurrentSettings.DeviceName,
            S = identityPublic, E = ephemeral.ExportPublicKey(),
        };
        var m2 = await channel.SendAsync(Message.Create(MessageType.Hello, reply), keepPlaintext: true, cancellationToken).ConfigureAwait(false);
        var transcript = HandshakeCrypto.TranscriptHash(HandshakeCrypto.SessionLabel, m1, m2!);
        using (var keys = HandshakeCrypto.ResponderKeys(identity, ephemeral, sI, eI, transcript))
        {
            channel.EnableEncryption(keys.ResponderToInitiator, keys.InitiatorToResponder);
        }
        Peer = peer;
        await host.SessionOpenedAsync(peer, ConnectionId).ConfigureAwait(false);

        // One connection may carry several items, one after another.
        while (true)
        {
            Message message;
            try
            {
                message = (await channel.ReceiveAsync(IdleTimeout, cancellationToken).ConfigureAwait(false)).Message;
            }
            catch (Exception error) when (error is ConnectionClosedException or PeerTimeoutException)
            {
                return;
            }
            if (message.Type == MessageType.Cancel) continue;
            if (message.Type != MessageType.Offer) throw new ProtocolViolationException("expected offer");
            await ReceiveItemAsync(message, peer, cancellationToken).ConfigureAwait(false);
        }
    }

    // MARK: Transfer

    async Task ReceiveItemAsync(Message message, TrustedPeer peer, CancellationToken cancellationToken)
    {
        var settings = host.CurrentSettings;
        var offer = OfferValidator.Validate(message.DecodeHeader<OfferHeader>(), settings.MaxItemBytes);
        // Written as a subtraction so a hostile size near long.MaxValue can't overflow.
        if (offer.Kind != ItemKind.Link && storage.AvailableCapacity() is { } capacity && capacity - offer.Size < ReceivedStorage.FreeSpaceMargin)
        {
            throw new TransferException(WireErrorCodes.NoSpace, "out of disk space");
        }

        var incoming = new IncomingOffer(offer.Id, peer.Name, offer.Kind, offer.Name, offer.Size, offer.Landing, offer.Velocity, offer.Link);
        host.Emit(new ReceiverEvent.OfferReceived(incoming));
        var accepted = settings.AutoAccept || await host.DecideOfferAsync(incoming, cancellationToken).ConfigureAwait(false);
        if (!accepted)
        {
            host.Emit(new ReceiverEvent.TransferFailed(offer.Id, WireErrorCodes.Declined));
            throw new TransferException(WireErrorCodes.Declined, "declined");
        }

        if (offer.Link is { } link)
        {
            await channel.SendAsync(Message.Create(MessageType.Accept, new AcceptHeader { Id = offer.Id, ResumeOffset = 0 }), cancellationToken: cancellationToken)
                .ConfigureAwait(false);
            var (complete, _) = await channel.ExpectAsync(MessageType.Complete, IdleTimeout, cancellationToken).ConfigureAwait(false);
            if (complete.DecodeHeader<IdHeader>().Id != offer.Id) throw new ProtocolViolationException("wrong id");
            await channel.SendAsync(Message.Create(MessageType.Ack, new AckHeader { Id = offer.Id, Offset = 0, Complete = true }), cancellationToken: cancellationToken)
                .ConfigureAwait(false);
            host.Emit(new ReceiverEvent.ItemReceived(Received(offer, peer, null, link, null)));
            return;
        }

        var key = $"{offer.Sha256}-{offer.Size}";
        if (!host.ReservePartial(key))
        {
            host.Emit(new ReceiverEvent.TransferFailed(offer.Id, WireErrorCodes.Busy));
            throw new TransferException(WireErrorCodes.Busy, "already receiving this item");
        }
        try
        {
            await ReceiveFileAsync(offer, peer, cancellationToken).ConfigureAwait(false);
        }
        catch (Exception error)
        {
            host.Emit(new ReceiverEvent.TransferFailed(offer.Id, error is TransferException transfer ? transfer.Code : error.Message));
            throw;
        }
        finally
        {
            host.ReleasePartial(key);
        }
    }

    async Task ReceiveFileAsync(ValidatedOffer offer, TrustedPeer peer, CancellationToken cancellationToken)
    {
        var clock = Stopwatch.StartNew();
        using var file = new IncomingFile(storage.PartialPath(offer.Sha256, offer.Size), offer.Size, offer.Sha256);
        var resumeOffset = file.Written;
        await channel.SendAsync(Message.Create(MessageType.Accept, new AcceptHeader { Id = offer.Id, ResumeOffset = resumeOffset }), cancellationToken: cancellationToken)
            .ConfigureAwait(false);
        var lastAck = file.Written;
        var lastProgress = file.Written;
        double? firstData = null;
        host.Emit(new ReceiverEvent.Progress(offer.Id, file.Written, offer.Size));

        while (true)
        {
            // A dropped connection keeps the partial, so the next attempt resumes.
            var message = (await channel.ReceiveAsync(IdleTimeout, cancellationToken).ConfigureAwait(false)).Message;
            switch (message.Type)
            {
                case MessageType.Chunk:
                    var header = message.DecodeHeader<ChunkHeader>();
                    if (header.Id != offer.Id) throw new ProtocolViolationException("wrong id");
                    file.Append(header.Offset, message.Payload.Span);
                    firstData ??= clock.Elapsed.TotalSeconds;
                    if (file.Written - lastProgress >= ProgressInterval || file.Written == offer.Size)
                    {
                        host.Emit(new ReceiverEvent.Progress(offer.Id, file.Written, offer.Size));
                        lastProgress = file.Written;
                    }
                    if (file.Written - lastAck >= ProtocolLimits.AckInterval)
                    {
                        await channel.SendAsync(Message.Create(MessageType.Ack, new AckHeader { Id = offer.Id, Offset = file.Written, Complete = false }),
                            cancellationToken: cancellationToken).ConfigureAwait(false);
                        lastAck = file.Written;
                    }
                    break;

                case MessageType.Complete:
                    if (message.DecodeHeader<IdHeader>().Id != offer.Id) throw new ProtocolViolationException("wrong id");
                    if (file.Written != offer.Size) throw new ProtocolViolationException("complete before all data");
                    var dataDone = clock.Elapsed.TotalSeconds;
                    if (!file.Verify())
                    {
                        file.Discard();
                        throw new TransferException(WireErrorCodes.HashMismatch, "digest mismatch");
                    }
                    var saved = storage.Finalize(file.Path, offer.Name);
                    await channel.SendAsync(Message.Create(MessageType.Ack, new AckHeader { Id = offer.Id, Offset = offer.Size, Complete = true }),
                        cancellationToken: cancellationToken).ConfigureAwait(false);
                    var total = clock.Elapsed.TotalSeconds;
                    var dataSeconds = dataDone - (firstData ?? dataDone);
                    var dataBytes = offer.Size - resumeOffset;
                    var timing = new TransferTiming(offer.Size, resumeOffset, firstData ?? 0, dataSeconds,
                        dataSeconds > 0 ? dataBytes / dataSeconds / 1_000_000 : 0, total - dataDone, total);
                    host.Emit(new ReceiverEvent.ItemReceived(Received(offer, peer, saved, null, timing)));
                    return;

                case MessageType.Cancel:
                    throw new TransferException(WireErrorCodes.Cancelled, "cancelled by the phone");

                case MessageType.Error:
                    throw new RemoteErrorException(message.DecodeHeader<ErrorHeader>().Code);

                default:
                    throw new ProtocolViolationException($"unexpected {message.Type}");
            }
        }
    }

    static ReceivedItem Received(ValidatedOffer offer, TrustedPeer peer, string? path, Uri? link, TransferTiming? timing)
        => new(offer.Id, offer.Kind, path, link, path is null ? offer.Name : Path.GetFileName(path), offer.Size, offer.Sha256,
            offer.Landing, offer.Velocity, peer.Name, DateTimeOffset.UtcNow, timing);

    /// <summary>The wire code for a failure, as the Swift receiver maps it.</summary>
    public static string WireCode(FlickProtocolException error) => error switch
    {
        TransferException transfer => transfer.Code,
        VerificationFailedException => WireErrorCodes.PairingRejected,
        ProtocolViolationException => WireErrorCodes.ProtocolError,
        _ => WireErrorCodes.InternalError,
    };
}
