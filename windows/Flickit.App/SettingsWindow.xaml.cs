using Flickit.Windows;
using Microsoft.UI.Xaml;

namespace Flickit.App;

public sealed partial class SettingsWindow : Window
{
    readonly ReceiverHost host;
    readonly string? executablePath = Environment.ProcessPath;
    readonly bool startsAtSignIn;

    public SettingsWindow(ReceiverHost host)
    {
        this.host = host;
        InitializeComponent();
        WindowSizing.ResizeForDpi(this, 420, 480);

        DeviceNameBox.Text = host.Settings.EffectiveDeviceName;
        AutoAcceptToggle.IsOn = host.Settings.AutoAccept;
        MaxSizeBox.Value = host.Settings.MaxItemGB;
        FolderPathText.Text = host.ReceivedFolder;
        startsAtSignIn = executablePath is not null && ReadStartAtSignIn(executablePath);
        StartAtSignInToggle.IsOn = startsAtSignIn;
        StartAtSignInToggle.IsEnabled = executablePath is not null;
    }

    static bool ReadStartAtSignIn(string path)
    {
        try { return StartupRegistration.IsEnabled(path); }
        catch (Exception error) { AppLog.Error("reading start at sign-in", error); return false; }
    }

    /// <summary>D48: the Run value is the only record; the switch writes it only when it changed.</summary>
    void ApplyStartAtSignIn()
    {
        if (executablePath is null || StartAtSignInToggle.IsOn == startsAtSignIn) return;
        try
        {
            if (StartAtSignInToggle.IsOn) StartupRegistration.Enable(executablePath);
            else StartupRegistration.Disable();
            AppLog.Write($"start at sign-in turned {(StartAtSignInToggle.IsOn ? "on" : "off")}");
        }
        catch (Exception error)
        {
            AppLog.Error("changing start at sign-in", error);
        }
    }

    void OnSaveClick(object sender, RoutedEventArgs e)
    {
        var maxGb = Math.Clamp((int)Math.Round(MaxSizeBox.Value), 1, 64);
        host.UpdateSettings(new AppSettings(AutoAcceptToggle.IsOn, maxGb, DeviceNameBox.Text));
        ApplyStartAtSignIn();
        Close();
    }

    void OnCloseClick(object sender, RoutedEventArgs e) => Close();
}
