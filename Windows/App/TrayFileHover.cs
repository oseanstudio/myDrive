using System.Runtime.InteropServices;
using System.Text;
using Microsoft.UI.Xaml;
using Windows.Graphics;

namespace MyDrive;

internal sealed class TrayFileHover : IDisposable
{
    private readonly DispatcherTimer timer = new() { Interval = TimeSpan.FromMilliseconds(75) };
    private readonly TrayIcon icon;
    private readonly Func<bool> available;
    private readonly Action reveal;
    private readonly TrayDropTarget target;
    private IntPtr window;
    private bool registered, initialized, heldOutside, visible;

    public TrayFileHover(TrayIcon icon, Func<bool> available, Action reveal)
    {
        this.icon = icon;
        this.available = available;
        this.reveal = reveal;
        target = new TrayDropTarget(OnFiles);
        timer.Tick += Tick;
        timer.Start();
    }

    private void Tick(object? sender, object args)
    {
        // A held button can only position the probe. It cannot open myDrive.
        if ((GetAsyncKeyState(1) & 0x8000) == 0 || !available() || !GetCursorPos(out var p))
        {
            heldOutside = false;
            Hide();
            return;
        }
        if (icon.IconBounds() is not { } r || !Inside(r, p))
        {
            heldOutside = true;
            Hide();
            return;
        }
        if (!heldOutside || visible || !OverTaskbar(p)) return;
        if (window == IntPtr.Zero && !CreateProbe()) { Dispose(); return; }
        visible = SetWindowPos(window, new IntPtr(-1), r.X, r.Y, r.Width, r.Height, 0x50); // show without activation
    }

    private static bool Inside(RectInt32 r, PointInt32 p) =>
        p.X >= r.X && p.X < r.X + r.Width && p.Y >= r.Y && p.Y < r.Y + r.Height;

    private static bool OverTaskbar(PointInt32 p)
    {
        // The shell can report a cached rectangle for a hidden overflow icon.
        var name = new StringBuilder(128);
        GetClassName(GetAncestor(WindowFromPoint(p), 2), name, name.Capacity);
        return name.ToString() is "Shell_TrayWnd" or "Shell_SecondaryTrayWnd"
            or "NotifyIconOverflowWindow" or "TopLevelWindowForOverflowXamlIsland";
    }

    private void OnFiles(int x, int y)
    {
        if (!visible || !available() || icon.IconBounds() is not { } r || !Inside(r, new(x, y))) return;
        // Leave the OLE callback before changing the window under the pointer.
        Microsoft.UI.Dispatching.DispatcherQueue.GetForCurrentThread().TryEnqueue(() =>
        {
            if (!visible || !available() || !GetCursorPos(out var p) || !icon.Contains(p) ||
                (GetAsyncKeyState(1) & 0x8000) == 0) return;
            Hide();
            heldOutside = false;
            reveal();
        });
    }

    private bool CreateProbe()
    {
        initialized = OleInitialize(IntPtr.Zero) >= 0;
        if (!initialized) return false;
        // WS_EX_LAYERED | NOACTIVATE | TOOLWINDOW. Alpha zero would skip hit testing.
        // SS_NOTIFY keeps the STATIC control hit-testable during OLE drags.
        window = CreateWindowEx(0x08080080, "STATIC", "", 0x80000100, 0, 0, 1, 1,
            IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
        if (window == IntPtr.Zero || !SetLayeredWindowAttributes(window, 0, 1, 2)) return false;
        registered = RegisterDragDrop(window, target) == 0;
        return registered;
    }

    private void Hide()
    {
        if (visible) ShowWindow(window, 0);
        visible = false;
    }

    public void Dispose()
    {
        timer.Stop();
        timer.Tick -= Tick;
        Hide();
        if (registered) RevokeDragDrop(window);
        if (window != IntPtr.Zero) DestroyWindow(window);
        if (initialized) OleUninitialize();
        window = IntPtr.Zero;
        registered = initialized = false;
    }

    [DllImport("ole32")] private static extern int OleInitialize(IntPtr reserved);
    [DllImport("ole32")] private static extern void OleUninitialize();
    [DllImport("ole32")] private static extern int RegisterDragDrop(IntPtr hwnd, [MarshalAs(UnmanagedType.Interface)] ITrayDropTarget target);
    [DllImport("ole32")] private static extern int RevokeDragDrop(IntPtr hwnd);
    [DllImport("user32")] private static extern short GetAsyncKeyState(int key);
    [DllImport("user32")] private static extern bool GetCursorPos(out PointInt32 point);
    [DllImport("user32")] private static extern IntPtr WindowFromPoint(PointInt32 point);
    [DllImport("user32")] private static extern IntPtr GetAncestor(IntPtr hwnd, uint flags);
    [DllImport("user32", CharSet = CharSet.Unicode)] private static extern int GetClassName(IntPtr hwnd, StringBuilder value, int length);
    [DllImport("user32", CharSet = CharSet.Unicode)] private static extern IntPtr CreateWindowEx(uint ex, string cls, string text, uint style, int x, int y, int w, int h, IntPtr parent, IntPtr menu, IntPtr instance, IntPtr param);
    [DllImport("user32")] private static extern bool SetLayeredWindowAttributes(IntPtr hwnd, uint key, byte alpha, uint flags);
    [DllImport("user32")] private static extern bool SetWindowPos(IntPtr hwnd, IntPtr after, int x, int y, int w, int h, uint flags);
    [DllImport("user32")] private static extern bool ShowWindow(IntPtr hwnd, int command);
    [DllImport("user32")] private static extern bool DestroyWindow(IntPtr hwnd);
}
