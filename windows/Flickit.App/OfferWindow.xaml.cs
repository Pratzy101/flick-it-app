using System.Globalization;
using Flickit.Core;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;

namespace Flickit.App;

/// <summary>
/// Asks whether to accept one offer when auto-accept is off. Closing the window declines. The host
/// declines on its own after <see cref="ReceiverHost.OfferDecisionTimeout"/>, and the window then
/// closes itself.
/// </summary>
public sealed partial class OfferWindow : Window
{
    readonly ReceiverHost host;
    readonly Guid token;
    readonly IncomingOffer offer;
    readonly DispatcherTimer expiry = new();
    bool answered;
    bool closed;

    public OfferWindow(ReceiverHost host, Guid token, IncomingOffer offer)
    {
        this.host = host;
        this.token = token;
        this.offer = offer;
        InitializeComponent();
        WindowSizing.ResizeForDpi(this, 440, 300);
        // Stays above other windows, in case Windows refuses to bring it to the front.
        if (AppWindow.Presenter is OverlappedPresenter presenter) presenter.IsAlwaysOnTop = true;

        HeadingText.Text = $"{offer.PeerName} wants to send {Article(offer.Kind)}";
        // A link in its escaped form and a file name as sanitized by the receiver: no hidden or bidi characters.
        NameText.Text = offer.Link?.AbsoluteUri ?? offer.Name;
        DetailText.Text = offer.Link is null
            ? $"{FormatSize(offer.Size)}. Declines on its own in {ReceiverHost.OfferDecisionTimeout.TotalSeconds:0} s."
            : $"Declines on its own in {ReceiverHost.OfferDecisionTimeout.TotalSeconds:0} s.";

        expiry.Interval = ReceiverHost.OfferDecisionTimeout;
        expiry.Tick += (_, _) => CloseOnce();
        expiry.Start();
        Closed += (_, _) =>
        {
            closed = true;
            expiry.Stop();
            Answer(false);
        };
    }

    void OnAcceptClick(object sender, RoutedEventArgs e)
    {
        Answer(true);
        CloseOnce();
    }

    void OnDeclineClick(object sender, RoutedEventArgs e) => CloseOnce();

    void CloseOnce()
    {
        if (!closed) Close();
    }

    /// <summary>Answers once. Logs what reached the phone: an expired or replaced offer was already declined.</summary>
    void Answer(bool accept)
    {
        if (answered) return;
        answered = true;
        var applied = host.ResolveOffer(token, accept);
        var outcome = applied ? (accept ? "accepted by the user" : "declined by the user") : "already declined (expired or replaced)";
        AppLog.Write($"offer {offer.Kind} {offer.Size} bytes: {outcome}");
    }

    static string Article(ItemKind kind) => kind switch
    {
        ItemKind.Photo => "a photo",
        ItemKind.Video => "a video",
        ItemKind.Link => "a link",
        ItemKind.Text => "some text",
        _ => "a file",
    };

    static string FormatSize(long bytes) => bytes switch
    {
        < 1024 * 1024 => string.Create(CultureInfo.CurrentCulture, $"{bytes / 1024.0:0.#} KB"),
        < 1024L * 1024 * 1024 => string.Create(CultureInfo.CurrentCulture, $"{bytes / (1024.0 * 1024):0.#} MB"),
        _ => string.Create(CultureInfo.CurrentCulture, $"{bytes / (1024.0 * 1024 * 1024):0.##} GB"),
    };
}
