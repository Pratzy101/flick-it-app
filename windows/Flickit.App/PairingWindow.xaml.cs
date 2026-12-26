using Flickit.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Flickit.App;

public sealed partial class PairingWindow : Window
{
    readonly ReceiverHost host;

    public PairingWindow(ReceiverHost host)
    {
        this.host = host;
        InitializeComponent();
        WindowSizing.ResizeForDpi(this, 460, 480);

        IdentityLabel.Text = $"This PC appears as \"{host.Settings.EffectiveDeviceName}\" ({host.Fingerprint}).";
        StatusText.Text = "Open Flick-it on your iPhone and tap Pair next to this PC.";

        host.ArmPairing(TimeSpan.FromMinutes(2));
        RefreshPeers();

        Closed += (_, _) => host.DisarmPairing();
    }

    public void ShowCode(PairingRequest request)
    {
        PeerPrompt.Text = $"Does {request.PeerName} show the same 6-digit code?";
        CodeText.Text = $"{request.Code[..3]} {request.Code[3..]}";
        CodePanel.Visibility = Visibility.Visible;
        StatusText.Text = string.Empty;
        Activate();
    }

    public void ShowResult(string message)
    {
        CodePanel.Visibility = Visibility.Collapsed;
        StatusText.Text = message;
        RefreshPeers();
    }

    void RefreshPeers() => PeersList.ItemsSource = host.Peers();

    void OnAcceptClick(object sender, RoutedEventArgs e)
    {
        CodePanel.Visibility = Visibility.Collapsed;
        StatusText.Text = "Finishing pairing…";
        host.ResolvePairing(true);
    }

    void OnRejectClick(object sender, RoutedEventArgs e)
    {
        CodePanel.Visibility = Visibility.Collapsed;
        StatusText.Text = "Pairing cancelled.";
        host.ResolvePairing(false);
    }

    void OnForgetClick(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: TrustedPeer peer })
        {
            host.ForgetPeer(peer.PublicKey);
            RefreshPeers();
        }
    }
}
