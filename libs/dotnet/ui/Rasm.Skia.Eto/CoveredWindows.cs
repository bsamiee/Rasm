using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Skia.Hosting;
using SkiaSharp;

namespace Rasm.Skia.Eto;

// --- [TYPES] ---------------------------------------------------------------------------

[SupportedOSPlatform("windows")]
internal sealed partial class CoveredWindows : IDisposable {
    [StructLayout(LayoutKind.Sequential)]
    private struct Corner {
        internal int X;
        internal int Y;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Edges {
        internal int Left;
        internal int Top;
        internal int Right;
        internal int Bottom;
    }

    private delegate void WindowEvent(nint hook, uint kind, nint window, int part, int child, uint thread, uint time);

    private const uint LocationChanged = 0x800B;
    private const uint Root = 2;
    private const float LogicalDpi = 96f;

    private readonly Seq<CoveredView> _views;
    private readonly HashSet<nint> _followed;
    private readonly WindowEvent _moved;
    private readonly nint _hook;

    internal CoveredWindows(Seq<CoveredView> views, Action moved) {
        (_views, _followed) = (views, toHashSet(views.Bind(static view => Seq(view.View, GetAncestor(view.View, Root))).Distinct()));
        _moved = (_, _, window, part, _, _, _) => {
            if (part is 0 && _followed.Contains(window)) moved();
        };
        _hook = SetWinEventHook(LocationChanged, LocationChanged, 0, _moved, (uint)Environment.ProcessId, 0, 0);
    }

    [LibraryImport("user32")]
    private static partial nint GetAncestor(nint window, uint relation);

    [LibraryImport("user32")]
    private static partial int GetClientRect(nint window, out Edges area);

    [LibraryImport("user32")]
    private static partial int ClientToScreen(nint window, ref Corner at);

    [LibraryImport("user32")]
    private static partial uint GetDpiForWindow(nint window);

    [LibraryImport("user32")]
    private static partial nint GetForegroundWindow();

    [LibraryImport("user32")]
    private static partial nint SetActiveWindow(nint window);

    [LibraryImport("user32")]
    private static partial nint SetWinEventHook(uint first, uint last, nint module, WindowEvent moved, uint process, uint thread, uint flags);

    [LibraryImport("user32")]
    private static partial int UnhookWinEvent(nint hook);

    // --- [PLACEMENT]

    internal Seq<(CoveredView Covered, nint Root, SKRect Frame)> Regions => _views.Choose(static view => Placed(view.View).Map(area => (view, GetAncestor(view.View, Root),
        view.Part.Map(part => SKRect.Create(area.Location + part.Location, part.Size)).IfNone(area)))).Strict();

    private static Option<SKRect> Placed(nint window) {
        Corner origin = default;
        if (GetClientRect(window, out Edges area) is 0 || ClientToScreen(window, ref origin) is 0) return None;
        RectangleF device = new(origin.X, origin.Y, area.Right - area.Left, area.Bottom - area.Top);
        RectangleF logical = device / Screen.FromRectangle(device).LogicalPixelSize;
        return SKRect.Create(logical.X, logical.Y, logical.Width, logical.Height);
    }

    internal static float Scale(nint window) => GetDpiForWindow(window) / LogicalDpi;

    internal static bool Holds(nint root, nint window) => GetAncestor(window, Root) == root;

    internal static bool IsForeground(nint window) => GetForegroundWindow() == window;

    internal static void Activate(nint window) => _ = SetActiveWindow(window);

    internal static void Own(FloatingForm form, nint owner) {
        if (form.ControlObject is not System.Windows.Window window) return;
        System.Windows.Interop.WindowInteropHelper native = new(window);
        if (native.Owner != owner) native.Owner = owner;
    }

    // --- [CLEANUP]

    public void Dispose() {
        _ = UnhookWinEvent(_hook);
        GC.KeepAlive(_moved);
    }
}
