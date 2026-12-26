using System.Net;
using System.Text.Json;
using Flickit.Core;
using Flickit.Windows;

namespace Flickit.App;

public sealed record AppSettings(bool AutoAccept = true, int MaxItemGB = 4, string? DeviceName = null)
{
    public const int MinItemGB = 1;
    public const int MaxItemGBLimit = 64;

    public string EffectiveDeviceName => string.IsNullOrWhiteSpace(DeviceName) ? Environment.MachineName : DeviceName.Trim();

    /// <summary>The size limit is clamped here too, since settings.json can hold anything.</summary>
    public ReceiverSettings ToReceiverSettings()
        => new(AutoAccept, (long)Math.Clamp(MaxItemGB, MinItemGB, MaxItemGBLimit) << 30, EffectiveDeviceName);
}

/// <summary>
/// Where the receiver listens and advertises. D46: the shared local network (every adapter, as on
/// the Mac) is the only scope. The type stays so a narrower scope could be added later without
/// changing <c>ReceiverHost</c>.
/// </summary>
public sealed record ListenScope(IPAddress Address, uint InterfaceIndex, string Description)
{
    /// <summary>Every adapter (D45, permanent under D46), for the local network.</summary>
    public static ListenScope LocalNetwork { get; } = new(IPAddress.Any, 0, "the local network");
}

/// <summary>
/// Owns the <see cref="FlickReceiver"/>, Windows DNS-SD advertisement, the key and trust stores, and
/// settings persistence for the WinUI desktop app. On Windows the identity key and trust list are
/// encrypted for the current user with DPAPI.
/// </summary>
public sealed class ReceiverHost : IAsyncDisposable
{
    readonly string appDataFolder = WindowsShell.DefaultAppDataFolder;
    readonly string settingsPath;
    readonly FileTrustStore trustStore;
    readonly FileIdentityStore identityStore;
    readonly ReceivedStorage storage;
    readonly FlickReceiver receiver;
    WindowsDnsSdAdvertiser? advertiser;

    TaskCompletionSource<bool>? pendingPairing;
    // The waiting offer and its local token, swapped as one unit. The token is ours, not the phone's
    // offer id, which two connections could repeat.
    sealed record PendingOffer(Guid Token, TaskCompletionSource<bool> Answer);
    PendingOffer? pendingOffer;

    /// <summary>How long an offer prompt waits for an answer: the Mac's 60 s; the phone waits 90 s.</summary>
    public static readonly TimeSpan OfferDecisionTimeout = TimeSpan.FromSeconds(60);

    public ReceiverHost()
    {
        Directory.CreateDirectory(appDataFolder);
        settingsPath = Path.Combine(appDataFolder, "settings.json");
        Settings = LoadSettings();

        trustStore = new FileTrustStore(Path.Combine(appDataFolder, "trusted-peers.json"));
        identityStore = new FileIdentityStore(Path.Combine(appDataFolder, "identity.key"));
        storage = new ReceivedStorage(WindowsShell.DefaultReceivedFolder, Path.Combine(appDataFolder, "Partials"));

        receiver = new FlickReceiver(identityStore, trustStore, Settings.ToReceiverSettings(), storage);
        receiver.Events += e => Events?.Invoke(e);
        receiver.PairingDecider = DecidePairingAsync;
        receiver.OfferDecider = DecideOfferAsync;
    }

    public AppSettings Settings { get; private set; }
    public string ReceivedFolder => storage.Folder;
    public string Fingerprint => receiver.Fingerprint;
    public IPEndPoint? ListeningEndpoint { get; private set; }
    public ListenScope? Scope { get; private set; }

    public event Action<ReceiverEvent>? Events;
    public event Action<PairingRequest>? PairingDecisionRequested;
    /// <summary>Raised on a receiver thread. Answer with <see cref="ResolveOffer"/> and the token.</summary>
    public event Action<Guid, IncomingOffer>? OfferDecisionRequested;

    /// <summary>Listens and advertises on <paramref name="scope"/> only (D46). There is no default.</summary>
    public void Start(ListenScope scope)
    {
        ArgumentNullException.ThrowIfNull(scope);
        var endpoint = receiver.Start(scope.Address, FlickService.PreferredPort);
        ListeningEndpoint = endpoint;
        Scope = scope;
        advertiser = new WindowsDnsSdAdvertiser(scope.InterfaceIndex);
        AppLog.Write($"listening on {endpoint}, fingerprint {receiver.Fingerprint}");
        try
        {
            advertiser.Start(Settings.EffectiveDeviceName, endpoint.Port, receiver.Fingerprint);
            AppLog.Write($"advertising as {advertiser.ServiceInstanceName}");
        }
        catch (Exception error)
        {
            // Keep receiving: the phone can't find this PC until the next start, but nothing else breaks.
            AppLog.Error("DNS-SD advertisement", error);
        }
    }

    public void ArmPairing(TimeSpan duration) => receiver.ArmPairing(duration);
    public void DisarmPairing()
    {
        receiver.DisarmPairing();
        pendingPairing?.TrySetResult(false);
    }

    public void ResolvePairing(bool accept) => pendingPairing?.TrySetResult(accept);
    /// <summary>
    /// Answers the offer with this token. Returns false if that offer was already answered, replaced by a
    /// newer one or timed out, so the caller can log what really happened.
    /// </summary>
    public bool ResolveOffer(Guid token, bool accept)
    {
        var pending = Volatile.Read(ref pendingOffer);
        return pending is not null && pending.Token == token && pending.Answer.TrySetResult(accept);
    }

    public IReadOnlyList<TrustedPeer> Peers() => trustStore.Peers();
    public bool ForgetPeer(byte[] publicKey) => trustStore.Remove(publicKey);

    public void UpdateSettings(AppSettings updated)
    {
        Settings = updated;
        receiver.Update(updated.ToReceiverSettings());
        SaveSettings(updated);
    }

    // The receiver's own deadline cancels the token; WaitAsync makes the pending answer honour it.
    // (Gemini's version disposed the cancellation registration as soon as the method returned.)
    Task<bool> DecidePairingAsync(PairingRequest request, CancellationToken cancellationToken)
    {
        var tcs = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        pendingPairing?.TrySetResult(false);
        pendingPairing = tcs;
        PairingDecisionRequested?.Invoke(request);
        return tcs.Task.WaitAsync(cancellationToken);
    }

    async Task<bool> DecideOfferAsync(IncomingOffer offer, CancellationToken cancellationToken)
    {
        // Without a listener there is nobody to ask: say no rather than wait.
        if (OfferDecisionRequested is null) return false;
        var pending = new PendingOffer(Guid.NewGuid(), new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously));
        Interlocked.Exchange(ref pendingOffer, pending)?.Answer.TrySetResult(false);
        OfferDecisionRequested.Invoke(pending.Token, offer);
        try
        {
            return await pending.Answer.Task.WaitAsync(OfferDecisionTimeout, cancellationToken).ConfigureAwait(false);
        }
        catch (TimeoutException)
        {
            // An answer that landed between the timeout and here wins, so the log and the phone agree.
            if (!pending.Answer.TrySetResult(false)) return pending.Answer.Task.Result;
            AppLog.Write($"offer {offer.Kind} {offer.Size} bytes declined: no answer within {OfferDecisionTimeout.TotalSeconds:0} s");
            return false;
        }
        finally
        {
            Interlocked.CompareExchange(ref pendingOffer, null, pending);
        }
    }

    AppSettings LoadSettings()
    {
        if (!File.Exists(settingsPath)) return new AppSettings();
        try
        {
            return JsonSerializer.Deserialize<AppSettings>(File.ReadAllText(settingsPath)) ?? new AppSettings();
        }
        catch (Exception error) when (error is JsonException or IOException or UnauthorizedAccessException or NotSupportedException)
        {
            return new AppSettings();
        }
    }

    void SaveSettings(AppSettings settings)
    {
        try
        {
            File.WriteAllText(settingsPath, JsonSerializer.Serialize(settings));
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            // Non-fatal if settings cannot be persisted.
        }
    }

    public async ValueTask DisposeAsync()
    {
        advertiser?.Dispose();
        await receiver.DisposeAsync().ConfigureAwait(false);
    }
}
