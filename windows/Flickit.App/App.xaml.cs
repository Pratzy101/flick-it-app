using Flickit.Core;
using Flickit.Windows;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;

namespace Flickit.App;

public partial class App : Application
{
    readonly DeskOverlayManager desk = new();
    DispatcherQueue? uiQueue;
    ReceiverHost? host;
    TrayIcon? tray;
    PairingWindow? pairingWindow;
    SettingsWindow? settingsWindow;
    OfferWindow? offerWindow;
    DispatcherQueueTimer? heartbeat;
    DateTimeOffset lastLinkOpened = DateTimeOffset.MinValue;
    // Held for the life of the process: a second copy would fight over port 8765 and the log marker.
    static Mutex? singleInstance;
    // Setup sets this before an update or uninstall (D48), so the app ends as Quit does, not killed.
    static EventWaitHandle? quitSignal;
    RegisteredWaitHandle? quitWait;
    bool quitting;

    public App()
    {
        AppLog.Write($"---- start, pid {Environment.ProcessId}, {Environment.ProcessPath}");
        AppDomain.CurrentDomain.ProcessExit += (_, _) => AppLog.Write($"process exiting (exit code {Environment.ExitCode})");
        AppDomain.CurrentDomain.UnhandledException += (_, e) => AppLog.Write($"FATAL unhandled: {e.ExceptionObject}");
        TaskScheduler.UnobservedTaskException += (_, e) => AppLog.Error("unobserved task", e.Exception);
        UnhandledException += (_, e) => AppLog.Error("UI thread (unhandled)", e.Exception);
        InitializeComponent();
        // This app has no main window: only cards and short-lived windows. WinUI's default
        // (OnLastWindowClose, since Windows App SDK 1.5) ended the process when the last of them
        // closed, e.g. Settings or the last card, with nothing logged. Only Quit ends it now.
        DispatcherShutdownMode = DispatcherShutdownMode.OnExplicitShutdown;
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        uiQueue = DispatcherQueue.GetForCurrentThread();

        singleInstance = new Mutex(initiallyOwned: true, AppSignals.SingleInstanceMutex, out var firstInstance);
        if (!firstInstance)
        {
            AppLog.Write("another copy of Flick-it is already running; this one exits");
            Exit();
            return;
        }
        AppLog.BeginSession();
        if (StartupCommand.IsStartupLaunch(Environment.GetCommandLineArgs())) AppLog.Write("started at sign-in");
        ListenForQuitSignal();

        var status = StartReceiver();
        tray = new TrayIcon($"Flick-it: {status}");
        AppLog.Write($"tray icon added; startup complete ({status})");
        tray.PairRequested += () => uiQueue?.TryEnqueue(OpenPairing);
        tray.ToggleDeskRequested += () => uiQueue?.TryEnqueue(desk.ToggleDesk);
        tray.ClearDeskRequested += () => uiQueue?.TryEnqueue(desk.ClearDesk);
        tray.OpenFolderRequested += () => WindowsShell.OpenFolder(host?.ReceivedFolder ?? WindowsShell.DefaultReceivedFolder);
        tray.SettingsRequested += () => uiQueue?.TryEnqueue(OpenSettings);
        tray.QuitRequested += () => uiQueue?.TryEnqueue(QuitApp);
        tray.NotificationClicked += () => uiQueue?.TryEnqueue(desk.ShowDesk);
        // Sent on the UI thread, which owns the tray window; the process may end right after it.
        tray.SessionEnding += () => AppLog.EndSession("Windows is ending the session");
        // The menu shows the last result and refreshes in the background: reading every firewall rule
        // over COM is too slow for the UI thread.
        tray.HealthProvider = () =>
        {
            _ = Task.Run(() => CheckHealth("menu"));
            return lastHealth;
        };
        tray.FixFirewallRequested += FixFirewall;
        StartHeartbeat();
        WatchHealth();
    }

    string? lastHealthLog;
    bool lastHealthy = true;
    volatile ReceiverHealth? lastHealth;
    CancellationTokenSource? healthDebounce;
    readonly object healthLock = new();

    /// <summary>
    /// Receiver health (Round 2 A3): network name and profile, firewall rules for this exe, and the
    /// listening port. Logged when it changes; a notification when it turns bad, at start or after a
    /// network change (Windows re-marking the Wi-Fi as Public is the case that cost two days, PROGRESS 37).
    /// </summary>
    ReceiverHealth ReadHealth()
    {
        (string? Name, NetworkCategory Category) network = (null, NetworkCategory.Unknown);
        try { network = WindowsNetwork.Current(); }
        catch (Exception error) { AppLog.Error("reading the network", error); }
        FirewallState? firewall = null;
        try
        {
            if (Environment.ProcessPath is { } exe) firewall = WindowsFirewall.Check(exe);
        }
        catch (Exception error) { AppLog.Error("reading firewall rules", error); }
        return ReceiverHealth.From(new HealthInput(network.Name, network.Category, firewall, host?.ListeningEndpoint?.Port));
    }

    void WatchHealth()
    {
        _ = Task.Run(() => CheckHealth("start"));
        System.Net.NetworkInformation.NetworkChange.NetworkAddressChanged += (_, _) =>
        {
            // Windows sends a burst of these while a network comes up; judge once it settles.
            var next = new CancellationTokenSource();
            Interlocked.Exchange(ref healthDebounce, next)?.Cancel();
            _ = Task.Delay(TimeSpan.FromSeconds(5), next.Token).ContinueWith(
                _ => CheckHealth("network change"), next.Token, TaskContinuationOptions.OnlyOnRanToCompletion, TaskScheduler.Default);
        };
    }

    void CheckHealth(string why)
    {
        try
        {
            var health = ReadHealth();
            lock (healthLock) Report(health, why);
        }
        catch (Exception error)
        {
            AppLog.Error("checking health", error);
        }
    }

    void Report(ReceiverHealth health, string why)
    {
        var line = string.Join("; ", health.Lines) + (health.Warning is { } w ? $"; WARNING {w}" : "");
        if (line != lastHealthLog) AppLog.Write($"health ({why}): {line}");
        lastHealthLog = line;
        if (!health.Healthy && lastHealthy)
        {
            uiQueue?.TryEnqueue(() => tray?.ShowNotification("Flick-it may not be reachable", health.Warning!));
        }
        lastHealthy = health.Healthy;
        lastHealth = health;
    }

    /// <summary>
    /// Runs Setup's elevated firewall step (D50) from the install folder. A copy without Setup next to
    /// it (the portable zip) gets the two PowerShell lines on the clipboard instead.
    /// </summary>
    void FixFirewall()
    {
        var setup = Path.Combine(AppContext.BaseDirectory, FirewallStep.SetupFileName);
        if (!File.Exists(setup) && Environment.ProcessPath is { } exe)
        {
            try
            {
                var package = new global::Windows.ApplicationModel.DataTransfer.DataPackage();
                package.SetText(FirewallPlan.ManualCommands(exe));
                global::Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(package);
                global::Windows.ApplicationModel.DataTransfer.Clipboard.Flush();
            }
            catch (Exception error)
            {
                // Runs inside the tray's window procedure: an exception here would end the app.
                AppLog.Error("copying the firewall commands", error);
                tray?.ShowNotification("Flick-it", "Couldn't copy the firewall commands. Try Fix Firewall again.");
                return;
            }
            AppLog.Write("fix firewall: no Setup here; commands copied");
            tray?.ShowNotification("Firewall commands copied",
                "Open PowerShell as administrator, paste and press Enter. Or install with Flick-it Setup, which adds them for you.");
            return;
        }
        _ = Task.Run(() =>
        {
            FirewallStepResult result;
            try { result = FirewallStep.Run(setup, Flickit.Core.FirewallCommand.Add); }
            catch (Exception error) { AppLog.Error("fix firewall", error); result = FirewallStepResult.Failed; }
            AppLog.Write($"fix firewall: {result}");
            CheckHealth("fix firewall");
            uiQueue?.TryEnqueue(() => tray?.ShowNotification("Flick-it", result switch
            {
                FirewallStepResult.Done => "Windows Firewall now lets devices on your local network reach Flick-it.",
                FirewallStepResult.Declined => "Firewall unchanged: Windows' permission prompt was declined.",
                _ => "Couldn't change the firewall. Details are in flickit.log.",
            }));
        });
    }

    /// <summary>
    /// Setup asks a running copy to quit through a named event (D48) before it replaces or removes
    /// the files. Only processes in this sign-in session can open it; they could end the app anyway.
    /// </summary>
    void ListenForQuitSignal()
    {
        try
        {
            quitSignal = new EventWaitHandle(false, EventResetMode.AutoReset, AppSignals.QuitEvent);
            quitWait = ThreadPool.RegisterWaitForSingleObject(quitSignal, (_, _) =>
            {
                AppLog.Write("quit signal received (Setup is updating or removing Flick-it)");
                uiQueue?.TryEnqueue(QuitApp);
            }, null, Timeout.Infinite, executeOnlyOnce: true);
        }
        catch (Exception error)
        {
            // Without it Setup falls back to asking the owner to quit from the tray.
            AppLog.Error("listening for the quit signal", error);
        }
    }

    /// <summary>
    /// One log line every 10 minutes from the UI thread. If the app stops with nothing logged, the last
    /// heartbeat bounds when; if heartbeats stop while the process lives on, the UI thread hung.
    /// </summary>
    void StartHeartbeat()
    {
        if (uiQueue is null) return;
        heartbeat = uiQueue.CreateTimer();
        heartbeat.Interval = TimeSpan.FromMinutes(10);
        heartbeat.Tick += (_, _) => AppLog.Write(
            $"alive: {desk.CardCount} card(s), desk {(desk.IsDeskVisible ? "shown" : "hidden")}, " +
            $"listening on {host?.ListeningEndpoint?.ToString() ?? "nothing"}, " +
            $"working set {Environment.WorkingSet / (1024 * 1024)} MB");
        heartbeat.Start();
    }

    /// <summary>
    /// Starts the receiver and returns a short status for the tray tooltip. D46: the receiver
    /// listens on the shared local network (D45's scope), as the Mac does. Unknown devices
    /// still can't send anything: pairing needs the 6-digit code, and every key is pinned.
    /// </summary>
    string StartReceiver()
    {
        var scope = ListenScope.LocalNetwork;
        host = new ReceiverHost();
        AppLog.Write($"receiver ready: settings, identity and {host.Peers().Count} trusted peer(s) loaded");
        host.Events += e =>
        {
            if (Describe(e) is { } line) AppLog.Write(line);
            uiQueue?.TryEnqueue(() => HandleReceiverEvent(e));
        };
        host.PairingDecisionRequested += req => uiQueue?.TryEnqueue(() => HandlePairingRequest(req));
        host.OfferDecisionRequested += (token, offer) => uiQueue?.TryEnqueue(() => ShowOffer(token, offer));
        host.Start(scope);
        return $"{host.Settings.EffectiveDeviceName} on {scope.Description}";
    }

    void HandleReceiverEvent(ReceiverEvent receiverEvent)
    {
        switch (receiverEvent)
        {
            case ReceiverEvent.PairingFinished { Peer: { } peer }:
                pairingWindow?.ShowResult($"Paired with {peer.Name}.");
                break;

            case ReceiverEvent.PairingFinished finished:
                pairingWindow?.ShowResult($"Pairing failed: {finished.Failure}");
                break;

            case ReceiverEvent.ItemReceived received:
                var item = received.Item;
                // Links open in a new browser tab each time, at most one every 3 s. The Mac reuses one tab
                // (D42); Windows has no supported way to do that (D47).
                if (item.Link is { } link)
                {
                    var now = DateTimeOffset.UtcNow;
                    if (now - lastLinkOpened >= TimeSpan.FromSeconds(3))
                    {
                        lastLinkOpened = now;
                        var opened = WindowsShell.OpenLink(link, error => AppLog.Error("opening a link", error));
                        AppLog.Write(opened ? "link handed to the default browser" : "link was not opened");
                    }
                    else
                    {
                        AppLog.Write("link not opened: another opened less than 3 s ago");
                    }
                }
                try
                {
                    desk.AddItem(item, item.Landing);
                    tray?.ShowNotification($"Received from {item.PeerName}", item.Link?.AbsoluteUri ?? item.Name);
                }
                catch (Exception error)
                {
                    // The file is already saved; a card that can't be shown must not take the app down.
                    AppLog.Error("showing a received item", error);
                }
                break;
        }
    }

    /// <summary>Auto-accept is off: ask about this offer. The host answers no after 60 s or on cancel.</summary>
    void ShowOffer(Guid token, IncomingOffer offer)
    {
        if (host is null) return;
        try
        {
            offerWindow?.Close();
            var window = new OfferWindow(host, token, offer);
            offerWindow = window;
            window.Closed += (_, _) =>
            {
                if (offerWindow == window) offerWindow = null;
            };
            window.Activate();
        }
        catch (Exception error)
        {
            // A prompt that can't be shown declines the offer instead of taking the app down.
            AppLog.Error("showing an offer prompt", error);
            host.ResolveOffer(token, false);
        }
    }

    void HandlePairingRequest(PairingRequest request)
    {
        OpenPairing();
        pairingWindow?.ShowCode(request);
    }

    void OpenPairing()
    {
        if (host is null) return;
        if (pairingWindow is null)
        {
            pairingWindow = new PairingWindow(host);
            pairingWindow.Closed += (_, _) => pairingWindow = null;
        }
        pairingWindow.Activate();
    }

    void OpenSettings()
    {
        if (host is null) return;
        if (settingsWindow is null)
        {
            settingsWindow = new SettingsWindow(host);
            settingsWindow.Closed += (_, _) => settingsWindow = null;
        }
        settingsWindow.Activate();
    }

    async void QuitApp()
    {
        if (quitting) return;
        quitting = true;
        AppLog.Write("quit requested");
        quitWait?.Unregister(null);
        heartbeat?.Stop();
        tray?.Dispose();
        if (host is not null) await host.DisposeAsync();
        AppLog.EndSession("quit: receiver and advertisement stopped");
        desk.ClearDesk();
        offerWindow?.Close();
        Exit();
    }

    /// <summary>One log line per receiver event; null for progress, which would flood the log.</summary>
    static string? Describe(ReceiverEvent receiverEvent) => receiverEvent switch
    {
        ReceiverEvent.Progress => null,
        ReceiverEvent.Listening e => $"event listening {e.Endpoint}",
        ReceiverEvent.PairingRequested e => $"event pairing requested by \"{e.Request.PeerName}\"",
        ReceiverEvent.PairingFinished { Peer: { } peer } => $"event paired with \"{peer.Name}\"",
        ReceiverEvent.PairingFinished e => $"event pairing failed: {e.Failure}",
        ReceiverEvent.OfferReceived e => $"event offer {e.Offer.Kind} \"{e.Offer.Name}\" {e.Offer.Size} bytes from \"{e.Offer.PeerName}\"",
        ReceiverEvent.ItemReceived e => $"event received {e.Item.Kind} \"{e.Item.Name}\" {e.Item.Size} bytes from \"{e.Item.PeerName}\"",
        ReceiverEvent.TransferFailed e => $"event transfer failed: {e.Reason}",
        ReceiverEvent.ConnectionEnded e => $"event connection ended (sent {e.SentCode ?? "-"}, reason {e.Reason ?? "-"})",
        _ => $"event {receiverEvent.GetType().Name}",
    };
}
