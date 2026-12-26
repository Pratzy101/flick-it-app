using System.Runtime.InteropServices;
using Microsoft.UI.Xaml;
using Windows.Graphics;
using WinRT.Interop;

namespace Flickit.App;

/// <summary>
/// <c>AppWindow.Resize</c> takes physical pixels while XAML lays out in effective pixels, so a fixed
/// size cut content off at 125% scaling and above. This scales the size by the window's DPI.
/// </summary>
static class WindowSizing
{
    public static void ResizeForDpi(Window window, int width, int height)
    {
        var dpi = GetDpiForWindow(WindowNative.GetWindowHandle(window));
        var scale = dpi == 0 ? 1.0 : dpi / 96.0;
        window.AppWindow.Resize(new SizeInt32((int)Math.Ceiling(width * scale), (int)Math.Ceiling(height * scale)));
    }

    [DllImport("user32.dll")] static extern uint GetDpiForWindow(nint hwnd);
}
