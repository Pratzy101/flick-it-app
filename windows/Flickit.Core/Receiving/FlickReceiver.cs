using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;

namespace Flickit.Core;

/// <summary>
/// The receiver: a TCP listener, one <see cref="Responder"/> per connection, the pairing window,
/// partial-file reservations and the per-phone connection handover (D30). No discovery here:
/// DNS-SD is platform-specific and lives with the host (W2b).
/// </summary>
public sealed class FlickReceiver : IResponderHost, IAsyncDisposable
{
    /// <summary>Connections served at once; more are closed on arrival.</summary>
    public const int MaxConnections = 16;

    readonly X25519DiffieHellman identity;
    readonly ITrustStore trust;
    readonly ReceivedStorage storage;
    readonly Lock gate = new();
    readonly Dictionary<Guid, Connection> connections = [];
    readonly HashSet<string> partials = [];
    readonly CancellationTokenSource stopping = new();
    TcpListener? listener;
    Task? acceptLoop;
    ReceiverSettings settings;
    DateTimeOffset pairingDeadline = DateTimeOffset.MinValue;
    bool pairingBusy;

    sealed record Connection(Responder Responder, MessageChannel Channel, Task Task);

    public FlickReceiver(IIdentityStore identityStore, ITrustStore trust, ReceiverSettings settings, ReceivedStorage storage)
    {
        identity = identityStore.LoadOrCreate();
        this.trust = trust;
        this.settings = settings;
        this.storage = storage;
        Fingerprint = Core.Fingerprint.Of(identity.ExportPublicKey());
    }

    /// <summary>The TXT record's <c>fp</c> for this receiver.</summary>
    public string Fingerprint { get; }

    public event Action<ReceiverEvent>? Events;

    /// <summary>Decides a pairing code. Default: no (nothing pairs unless the host says so).</summary>
    public Func<PairingRequest, CancellationToken, Task<bool>> PairingDecider { get; set; } = (_, _) => Task.FromResult(false);

    /// <summary>Decides an offer when auto-accept is off. Default: no.</summary>
    public Func<IncomingOffer, CancellationToken, Task<bool>> OfferDecider { get; set; } = (_, _) => Task.FromResult(false);

    public ReceiverSettings CurrentSettings
    {
        get { lock (gate) return settings; }
    }

    public void Update(ReceiverSettings newSettings)
    {
        lock (gate) settings = newSettings;
    }

    /// <summary>
    /// Starts listening. Port 8765 is tried first when asked for; if it is taken, the system picks one
    /// (DNS-SD always advertises the real port).
    /// </summary>
    public IPEndPoint Start(IPAddress address, int port = FlickService.PreferredPort)
    {
        storage.RemoveStalePartials();
        var socket = new TcpListener(address, port);
        try
        {
            socket.Start();
        }
        catch (SocketException) when (port == FlickService.PreferredPort)
        {
            socket = new TcpListener(address, 0);
            socket.Start();
        }
        listener = socket;
        var endpoint = (IPEndPoint)socket.LocalEndpoint;
        acceptLoop = AcceptLoopAsync(socket, stopping.Token);
        Emit(new ReceiverEvent.Listening(endpoint, Fingerprint));
        return endpoint;
    }

    /// <summary>Opens the pairing window for <paramref name="duration"/>.</summary>
    public void ArmPairing(TimeSpan duration)
    {
        lock (gate) pairingDeadline = DateTimeOffset.UtcNow + duration;
    }

    public void DisarmPairing()
    {
        lock (gate) pairingDeadline = DateTimeOffset.MinValue;
    }

    public async ValueTask DisposeAsync()
    {
        await stopping.CancelAsync().ConfigureAwait(false);
        listener?.Stop();
        Connection[] open;
        lock (gate) open = [.. connections.Values];
        foreach (var connection in open) connection.Channel.Close();
        if (acceptLoop is not null) await acceptLoop.ConfigureAwait(false);
        await Task.WhenAll(open.Select(c => c.Task)).ConfigureAwait(false);
        identity.Dispose();
        stopping.Dispose();
    }

    async Task AcceptLoopAsync(TcpListener socket, CancellationToken cancellationToken)
    {
        while (!cancellationToken.IsCancellationRequested)
        {
            TcpClient client;
            try
            {
                client = await socket.AcceptTcpClientAsync(cancellationToken).ConfigureAwait(false);
            }
            catch (Exception error) when (error is OperationCanceledException or ObjectDisposedException or SocketException)
            {
                if (cancellationToken.IsCancellationRequested) return;
                continue;
            }
            client.NoDelay = true;
            var channel = new MessageChannel(client.GetStream());
            var responder = new Responder(channel, identity, trust, storage, this);
            lock (gate)
            {
                if (connections.Count >= MaxConnections)
                {
                    channel.Dispose();
                    client.Dispose();
                    continue;
                }
                var task = ServeAsync(responder, channel, client, cancellationToken);
                connections[responder.ConnectionId] = new Connection(responder, channel, task);
            }
        }
    }

    async Task ServeAsync(Responder responder, MessageChannel channel, TcpClient client, CancellationToken cancellationToken)
    {
        await Task.Yield();
        try
        {
            await responder.RunAsync(cancellationToken).ConfigureAwait(false);
        }
        finally
        {
            lock (gate) connections.Remove(responder.ConnectionId);
            channel.Dispose();
            client.Dispose();
        }
    }

    void Emit(ReceiverEvent receiverEvent) => Events?.Invoke(receiverEvent);

    // IResponderHost

    void IResponderHost.Emit(ReceiverEvent receiverEvent) => Emit(receiverEvent);

    bool IResponderHost.ReservePairingSlot()
    {
        lock (gate)
        {
            if (pairingBusy || DateTimeOffset.UtcNow > pairingDeadline) return false;
            pairingBusy = true;
            return true;
        }
    }

    void IResponderHost.ReleasePairingSlot(bool succeeded)
    {
        lock (gate)
        {
            pairingBusy = false;
            if (succeeded) pairingDeadline = DateTimeOffset.MinValue;
        }
    }

    Task<bool> IResponderHost.DecidePairingAsync(PairingRequest request, CancellationToken cancellationToken)
        => PairingDecider(request, cancellationToken);

    Task<bool> IResponderHost.DecideOfferAsync(IncomingOffer offer, CancellationToken cancellationToken)
        => OfferDecider(offer, cancellationToken);

    bool IResponderHost.ReservePartial(string key)
    {
        lock (gate) return partials.Add(key);
    }

    void IResponderHost.ReleasePartial(string key)
    {
        lock (gate) partials.Remove(key);
    }

    async Task IResponderHost.SessionOpenedAsync(TrustedPeer peer, Guid connection)
    {
        Connection[] stale;
        lock (gate)
        {
            stale = [.. connections.Values.Where(c => c.Responder.ConnectionId != connection
                && c.Responder.Peer is { } other && other.PublicKey.AsSpan().SequenceEqual(peer.PublicKey))];
        }
        foreach (var old in stale) old.Channel.Close();
        // Wait (up to 2 s) for them to let go of their partial files, so a resume isn't "busy".
        await Task.WhenAny(Task.WhenAll(stale.Select(c => c.Task)), Task.Delay(TimeSpan.FromSeconds(2))).ConfigureAwait(false);
    }
}
