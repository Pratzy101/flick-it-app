using System.Runtime.InteropServices;
using Flickit.Core;
using Flickit.Windows;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Input;
using Windows.Graphics;
using WinRT.Interop;

namespace Flickit.App;

public sealed partial class CardWindow : Window
{
    const int CardWidth = 220;
    const int CardHeight = 140;

    readonly ReceivedItem item;
    readonly Action<CardWindow> onRemove;
    bool dragging;
    PointInt32 dragStartCursor;
    PointInt32 dragStartWindow;

    public CardWindow(ReceivedItem item, NormalizedPoint landing, Action<CardWindow> onRemove)
    {
        this.item = item;
        this.onRemove = onRemove;
        InitializeComponent();

        ConfigureBorderlessTopMost();
        PositionAt(landing);

        KindLabel.Text = item.Kind.ToString().ToUpperInvariant();
        TitleText.Text = item.Link is not null ? item.Link.AbsoluteUri : item.Name; // escaped form: no hidden or bidi characters
        PeerText.Text = $"from {item.PeerName}";
    }

    void ConfigureBorderlessTopMost()
    {
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.SetBorderAndTitleBar(false, false);
            presenter.IsResizable = false;
            presenter.IsMaximizable = false;
            presenter.IsMinimizable = false;
            presenter.IsAlwaysOnTop = true;
        }
        AppWindow.IsShownInSwitchers = false;
        AppWindow.Resize(new SizeInt32(CardWidth, CardHeight));
    }

    void PositionAt(NormalizedPoint landing)
    {
        var work = DisplayArea.Primary.WorkArea;
        var maxX = Math.Max(0, work.Width - CardWidth);
        var maxY = Math.Max(0, work.Height - CardHeight);
        var x = work.X + (int)Math.Round(Math.Clamp(landing.X, 0, 1) * maxX);
        var y = work.Y + (int)Math.Round(Math.Clamp(landing.Y, 0, 1) * maxY);
        AppWindow.Move(new PointInt32(x, y));
    }

    void OnPointerPressed(object sender, PointerRoutedEventArgs e)
    {
        if (!e.GetCurrentPoint(CardRoot).Properties.IsLeftButtonPressed) return;
        if (!GetCursorPos(out var pt)) return;
        dragging = true;
        dragStartCursor = pt;
        dragStartWindow = AppWindow.Position;
        CardRoot.CapturePointer(e.Pointer);
    }

    void OnPointerMoved(object sender, PointerRoutedEventArgs e)
    {
        if (!dragging || !GetCursorPos(out var pt)) return;
        AppWindow.Move(new PointInt32(
            dragStartWindow.X + (pt.X - dragStartCursor.X),
            dragStartWindow.Y + (pt.Y - dragStartCursor.Y)));
    }

    void OnPointerReleased(object sender, PointerRoutedEventArgs e)
    {
        if (!dragging) return;
        dragging = false;
        CardRoot.ReleasePointerCapture(e.Pointer);
    }

    void OnDoubleTapped(object sender, DoubleTappedRoutedEventArgs e) => OpenItem();
    void OnOpenClick(object sender, RoutedEventArgs e) => OpenItem();
    void OnRevealClick(object sender, RoutedEventArgs e)
    {
        if (item.FilePath is not null) WindowsShell.RevealInExplorer(item.FilePath);
    }
    void OnRemoveClick(object sender, RoutedEventArgs e) => onRemove(this);

    void OpenItem()
    {
        if (item.Link is not null) WindowsShell.OpenLink(item.Link);
        else if (item.FilePath is not null) WindowsShell.OpenOrRevealFile(item.FilePath);
    }

    [DllImport("user32.dll")]
    static extern bool GetCursorPos(out PointInt32 point);
}
