using System.Runtime.InteropServices;
using Flickit.Core;

namespace Flickit.App;

/// <summary>
/// Win32 notification-area icon (<c>Shell_NotifyIconW</c>) with a context menu.
/// WinUI 3 has no built-in tray API.
/// </summary>
public sealed class TrayIcon : IDisposable
{
    const int WmApp = 0x8000;
    const int WmTrayCallback = WmApp + 1;
    const int WmCommand = 0x0111;
    const int WmLButtonUp = 0x0202;
    const int WmRButtonUp = 0x0205;
    const int WmContextMenu = 0x007B;
    const int WmQueryEndSession = 0x0011;
    const int WmEndSession = 0x0016;
    const int WmPowerBroadcast = 0x0218;
    const int PbtApmSuspend = 0x0004;
    const int PbtApmResumeAutomatic = 0x0012;
    const int NinBalloonUserClick = 0x0400 + 5;

    const uint NimAdd = 0x00000000;
    const uint NimModify = 0x00000001;
    const uint NimDelete = 0x00000002;
    const uint NifMessage = 0x00000001;
    const uint NifIcon = 0x00000002;
    const uint NifTip = 0x00000004;
    const uint NifInfo = 0x00000010;
    const uint NiifInfo = 0x00000001;
    const uint NiifRespectQuietTime = 0x00000080;

    const uint MfString = 0x00000000;
    const uint MfSeparator = 0x00000800;
    const uint MfGrayed = 0x00000001;
    const uint TpmRightButton = 0x0002;
    const uint TpmReturnCmd = 0x0100;

    const int CmdPair = 1001;
    const int CmdToggleDesk = 1002;
    const int CmdClearDesk = 1003;
    const int CmdOpenFolder = 1004;
    const int CmdSettings = 1005;
    const int CmdQuit = 1006;
    const int CmdFixFirewall = 1007;

    // The SDK embeds <ApplicationIcon> (Assets/Flickit.ico) in the exe under this ID too.
    static readonly nint IdiApplication = new(32512);
    const uint ImageIcon = 1;
    const int SmCxSmIcon = 49;
    const int SmCySmIcon = 50;

    readonly WndProcDelegate wndProc;
    readonly string className = "FlickitTrayMessageWindow_" + Guid.NewGuid().ToString("N");
    readonly nint hwnd;
    NotifyIconData iconData;
    readonly nint ownIcon;
    // Explorer broadcasts this when it restarts; every tray icon must be added again or it's gone.
    readonly uint wmTaskbarCreated = RegisterWindowMessageW("TaskbarCreated");
    bool disposed;

    public TrayIcon(string tooltip)
    {
        wndProc = WindowProc;
        var wc = new WndClassEx
        {
            Size = (uint)Marshal.SizeOf<WndClassEx>(),
            WndProc = Marshal.GetFunctionPointerForDelegate(wndProc),
            Instance = GetModuleHandleW(null),
            ClassName = className,
        };
        RegisterClassExW(ref wc);

        // The app's own icon at the small-icon size; the stock application icon if it's missing.
        ownIcon = LoadImageW(wc.Instance, IdiApplication, ImageIcon, GetSystemMetrics(SmCxSmIcon), GetSystemMetrics(SmCySmIcon), 0);
        hwnd = CreateWindowExW(0, className, "FlickitTray", 0, 0, 0, 0, 0, nint.Zero, nint.Zero, wc.Instance, nint.Zero);
        iconData = new NotifyIconData
        {
            Size = (uint)Marshal.SizeOf<NotifyIconData>(),
            Hwnd = hwnd,
            Id = 1,
            Flags = NifMessage | NifIcon | NifTip,
            CallbackMessage = WmTrayCallback,
            Icon = ownIcon != nint.Zero ? ownIcon : LoadIconW(nint.Zero, IdiApplication),
            Tip = tooltip,
            Info = string.Empty,
            InfoTitle = string.Empty,
        };
        if (!Shell_NotifyIconW(NimAdd, ref iconData))
        {
            AppLog.Write($"tray icon not added (error {Marshal.GetLastPInvokeError()}); it is added again when Explorer starts");
        }
    }

    /// <summary>
    /// Shows a Windows notification from the tray icon. Windows truncates the title to 63 characters
    /// and the text to 255, and holds it back during Focus Assist / Do Not Disturb.
    /// </summary>
    public void ShowNotification(string title, string text)
    {
        if (disposed) return;
        var data = iconData;
        data.Flags = NifInfo;
        data.InfoTitle = title;
        data.Info = text;
        data.InfoFlags = NiifInfo | NiifRespectQuietTime;
        Shell_NotifyIconW(NimModify, ref data);
    }

    public event Action? PairRequested;
    public event Action? ToggleDeskRequested;
    public event Action? ClearDeskRequested;
    public event Action? OpenFolderRequested;
    public event Action? SettingsRequested;
    public event Action? QuitRequested;
    public event Action? FixFirewallRequested;
    /// <summary>Read each time the menu opens (A3); its lines show greyed at the top.</summary>
    public Func<ReceiverHealth?>? HealthProvider { get; set; }
    /// <summary>The user clicked a notification this icon showed.</summary>
    public event Action? NotificationClicked;
    /// <summary>Windows is ending the session (sign-out, restart, shut down): the process ends soon.</summary>
    public event Action? SessionEnding;

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        Shell_NotifyIconW(NimDelete, ref iconData);
        if (hwnd != nint.Zero) DestroyWindow(hwnd);
        if (ownIcon != nint.Zero) DestroyIcon(ownIcon);
        UnregisterClassW(className, GetModuleHandleW(null));
    }

    nint WindowProc(nint window, uint msg, nint wParam, nint lParam)
    {
        if (msg == WmTrayCallback)
        {
            var mouseMsg = (int)(lParam.ToInt64() & 0xFFFF);
            if (mouseMsg is WmRButtonUp or WmContextMenu)
            {
                ShowContextMenu();
            }
            else if (mouseMsg == WmLButtonUp)
            {
                ToggleDeskRequested?.Invoke();
            }
            else if (mouseMsg == NinBalloonUserClick)
            {
                NotificationClicked?.Invoke();
            }
            return nint.Zero;
        }
        if (msg == wmTaskbarCreated && wmTaskbarCreated != 0)
        {
            var added = !disposed && Shell_NotifyIconW(NimAdd, ref iconData);
            AppLog.Write(added ? "Explorer restarted: tray icon added again" : "Explorer restarted: tray icon not added");
            return nint.Zero;
        }
        switch (msg)
        {
            case WmQueryEndSession:
                AppLog.Write($"Windows asks to end the session (flags 0x{(uint)lParam:x})");
                return 1;
            case WmEndSession:
                if (wParam != nint.Zero) SessionEnding?.Invoke();
                else AppLog.Write("Windows cancelled ending the session");
                return nint.Zero;
            case WmPowerBroadcast when wParam == PbtApmSuspend:
                AppLog.Write("system going to sleep");
                return 1;
            case WmPowerBroadcast when wParam == PbtApmResumeAutomatic:
                AppLog.Write("system woke from sleep");
                return 1;
        }
        return DefWindowProcW(window, msg, wParam, lParam);
    }

    void ShowContextMenu()
    {
        var menu = CreatePopupMenu();
        if (menu == nint.Zero) return;
        try
        {
            if (ReadHealth() is { } health)
            {
                foreach (var line in health.Lines) AppendMenuW(menu, MfString | MfGrayed, 0, line);
                if (health.Warning is { } warning) AppendMenuW(menu, MfString | MfGrayed, 0, warning);
                if (health.CanFixFirewall) AppendMenuW(menu, MfString, CmdFixFirewall, "Fix Firewall…");
                AppendMenuW(menu, MfSeparator, 0, null);
            }
            AppendMenuW(menu, MfString, CmdPair, "Pair New Device…");
            AppendMenuW(menu, MfSeparator, 0, null);
            AppendMenuW(menu, MfString, CmdToggleDesk, "Show / Hide Desk");
            AppendMenuW(menu, MfString, CmdClearDesk, "Clear Desk");
            AppendMenuW(menu, MfString, CmdOpenFolder, "Open Received Folder");
            AppendMenuW(menu, MfSeparator, 0, null);
            AppendMenuW(menu, MfString, CmdSettings, "Settings…");
            AppendMenuW(menu, MfSeparator, 0, null);
            AppendMenuW(menu, MfString, CmdQuit, "Quit Flick-it");

            GetCursorPos(out var pt);
            SetForegroundWindow(hwnd);
            var cmd = TrackPopupMenu(menu, TpmReturnCmd | TpmRightButton, pt.X, pt.Y, 0, hwnd, nint.Zero);
            switch (cmd)
            {
                case CmdPair: PairRequested?.Invoke(); break;
                case CmdToggleDesk: ToggleDeskRequested?.Invoke(); break;
                case CmdClearDesk: ClearDeskRequested?.Invoke(); break;
                case CmdOpenFolder: OpenFolderRequested?.Invoke(); break;
                case CmdSettings: SettingsRequested?.Invoke(); break;
                case CmdQuit: QuitRequested?.Invoke(); break;
                case CmdFixFirewall: FixFirewallRequested?.Invoke(); break;
            }
        }
        finally
        {
            DestroyMenu(menu);
        }
    }

    ReceiverHealth? ReadHealth()
    {
        try
        {
            return HealthProvider?.Invoke();
        }
        catch (Exception error)
        {
            // The menu must open even if Windows can't report the network or the firewall.
            AppLog.Error("reading receiver health", error);
            return null;
        }
    }

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    delegate nint WndProcDelegate(nint hwnd, uint msg, nint wParam, nint lParam);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct WndClassEx
    {
        public uint Size;
        public uint Style;
        public nint WndProc;
        public int ClsExtra;
        public int WndExtra;
        public nint Instance;
        public nint Icon;
        public nint Cursor;
        public nint Background;
        public string? MenuName;
        public string ClassName;
        public nint IconSm;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct NotifyIconData
    {
        public uint Size;
        public nint Hwnd;
        public uint Id;
        public uint Flags;
        public uint CallbackMessage;
        public nint Icon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string Tip;
        public uint State;
        public uint StateMask;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]
        public string Info;
        public uint TimeoutOrVersion;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)]
        public string InfoTitle;
        public uint InfoFlags;
        public Guid GuidItem;
        public nint BalloonIcon;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct Point { public int X; public int Y; }

    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern ushort RegisterClassExW(ref WndClassEx wc);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool UnregisterClassW(string className, nint instance);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern nint CreateWindowExW(uint exStyle, string className, string windowName, uint style, int x, int y, int w, int h, nint parent, nint menu, nint instance, nint param);
    [DllImport("user32.dll")] static extern bool DestroyWindow(nint hwnd);
    [DllImport("user32.dll")] static extern nint DefWindowProcW(nint hwnd, uint msg, nint wParam, nint lParam);
    [DllImport("user32.dll")] static extern nint LoadIconW(nint instance, nint iconName);
    [DllImport("user32.dll")] static extern nint LoadImageW(nint instance, nint name, uint type, int cx, int cy, uint flags);
    [DllImport("user32.dll")] static extern bool DestroyIcon(nint icon);
    [DllImport("user32.dll")] static extern int GetSystemMetrics(int index);
    [DllImport("user32.dll")] static extern nint CreatePopupMenu();
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool AppendMenuW(nint menu, uint flags, nuint id, string? item);
    [DllImport("user32.dll")] static extern bool DestroyMenu(nint menu);
    [DllImport("user32.dll")] static extern uint TrackPopupMenu(nint menu, uint flags, int x, int y, int reserved, nint hwnd, nint rect);
    [DllImport("user32.dll")] static extern bool GetCursorPos(out Point pt);
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(nint hwnd);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern nint GetModuleHandleW(string? moduleName);
    [DllImport("shell32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool Shell_NotifyIconW(uint message, ref NotifyIconData data);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern uint RegisterWindowMessageW(string message);
}
