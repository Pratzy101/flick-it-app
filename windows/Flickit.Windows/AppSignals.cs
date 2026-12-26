namespace Flickit.Windows;

/// <summary>
/// Names shared by the app and its Setup (D48). Both live in the session's <c>Local\</c> namespace,
/// so only processes in the same sign-in session can open them.
/// </summary>
public static class AppSignals
{
    /// <summary>Held by the running app; a second copy exits at start.</summary>
    public const string SingleInstanceMutex = @"Local\Flickit.App.SingleInstance";

    /// <summary>Set by Setup before an update or uninstall; the app quits as from the tray menu.</summary>
    public const string QuitEvent = @"Local\Flickit.App.Quit";
}
