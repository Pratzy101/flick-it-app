using System.Runtime.InteropServices;

namespace Flickit.Setup;

/// <summary>Setup's only UI: standard Windows message boxes (no UI framework, D49).</summary>
static class Dialog
{
    const string Title = "Flick-it Setup";
    const uint OkCancel = 0x1, YesNoButtons = 0x4, RetryCancelButtons = 0x5;
    const uint IconError = 0x10, IconQuestion = 0x20, IconInformation = 0x40;
    const uint DefaultSecond = 0x100, SetForeground = 0x10000;
    const int IdOk = 1, IdRetry = 4, IdYes = 6;

    public static bool Confirm(string text) => Show(text, OkCancel | IconQuestion) == IdOk;
    /// <summary>No is the default, so Enter keeps the safer choice.</summary>
    public static bool YesNo(string text) => Show(text, YesNoButtons | IconQuestion | DefaultSecond) == IdYes;
    public static bool RetryCancel(string text) => Show(text, RetryCancelButtons | IconInformation) == IdRetry;
    public static void Info(string text) => Show(text, IconInformation);
    public static void Error(string text) => Show(text, IconError);

    static int Show(string text, uint flags) => MessageBoxW(IntPtr.Zero, text, Title, flags | SetForeground);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern int MessageBoxW(IntPtr owner, string text, string caption, uint type);
}
