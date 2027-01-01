using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Windows.Interop;
using Eto.Drawing;
using Eto.Forms;
using Rasm.RhinoCommon.PlugIns;
using Rasm.Skia.Hosting;
using SkiaSharp;

namespace Rasm.RhinoCommon.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

[SupportedOSPlatform("windows")]
internal sealed partial class CoveredWindows : IDisposable {
    [StructLayout(LayoutKind.Sequential)]
    private readonly record struct Edges(int Left, int Top, int Right, int Bottom);

    private delegate void WindowEvent(nint hook, uint kind, nint window, int part, int child, uint thread, uint time);

    private const uint LocationChanged = 0x800B;
    private const uint Root = 2;
    private const float LogicalDpi = 96f;
    private const int KeyDown = 0x0100;
    private const int KeyUp = 0x0101;
    private const int SystemKeyDown = 0x0104;
    private const int SystemKeyUp = 0x0105;
    private const int PreviouslyDown = 1 << 30;
    private const uint CompositionString = 0x0008;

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

    internal Seq<(CoveredView Covered, nint Root, SKRect Frame)> Regions => _views.Choose(static view => Placed(view.View).Map(area => (view, GetAncestor(view.View, Root),
        view.Part.Map(part => SKRect.Create(area.Location + part.Location, part.Size)).IfNone(area)))).Strict();

    [LibraryImport("user32")]
    private static partial nint GetAncestor(nint window, uint relation);

    [LibraryImport("user32")]
    private static partial int GetClientRect(nint window, out Edges area);

    [LibraryImport("user32")]
    private static partial int MapWindowPoints(nint from, nint to, ref Edges area, uint points);

    [LibraryImport("user32")]
    private static partial uint GetDpiForWindow(nint window);

    [LibraryImport("user32")]
    private static partial nint GetForegroundWindow();

    [LibraryImport("user32")]
    private static partial nint GetFocus();

    [LibraryImport("imm32")]
    private static partial nint ImmGetContext(nint window);

    [LibraryImport("imm32")]
    private static partial int ImmGetCompositionStringW(nint context, uint index, nint buffer, uint bytes);

    [LibraryImport("imm32")]
    private static partial int ImmReleaseContext(nint window, nint context);

    [LibraryImport("user32")]
    private static partial nint SetActiveWindow(nint window);

    [LibraryImport("user32")]
    private static partial nint SetWinEventHook(uint first, uint last, nint module, WindowEvent moved, uint process, uint thread, uint flags);

    [LibraryImport("user32")]
    private static partial int UnhookWinEvent(nint hook);

    internal static IO<Unit> Keys(Func<nint, bool> focused, Func<ConsoleKey, KeyEventType, bool, bool> keyed) {
        return Scopes.Acquired(IO.lift(() => ComponentDispatcher.ThreadFilterMessage += Filter).OnMainThread,
            _ => IO.lift(() => ComponentDispatcher.ThreadFilterMessage -= Filter).OnMainThread);

        void Filter(ref MSG message, ref bool handled) {
            if (message.message is not (KeyDown or SystemKeyDown or KeyUp or SystemKeyUp)) return;
            bool released = message.message is KeyUp or SystemKeyUp;
            if (handled && !released) return;
            ConsoleKey key = (ConsoleKey)(int)message.wParam;
            if (key is ConsoleKey.Process or ConsoleKey.Packet || !Enum.IsDefined(key)) return;
            nint window = message.hwnd;
            bool repeated = (message.lParam & PreviouslyDown) != 0;
            handled |= Try.lift(() => released
                ? keyed(key, KeyEventType.KeyUp, false) && Active()
                : Active() && !Composing(window) && keyed(key, KeyEventType.KeyDown, repeated))
                .Run().IfFail(static error => Session.Failed(error, nameof(Keys)).Return(anything: false));

            bool Active() => !ComponentDispatcher.IsThreadModal && window != 0 && window == GetFocus() && focused(window);
        }
    }

    private static bool Composing(nint window) {
        nint context = ImmGetContext(window);
        if (context is 0) return false;
        try {
            return ImmGetCompositionStringW(context, CompositionString, 0, 0) > 0;
        } finally {
            _ = ImmReleaseContext(window, context);
        }
    }

    // --- [PLACEMENT]

    internal static float Scale(nint window) => GetDpiForWindow(window) / LogicalDpi;
    internal static bool Holds(nint root, nint window) => GetAncestor(window, Root) == root;
    internal static bool IsForeground(nint window) => GetForegroundWindow() == window;
    internal static void Activate(nint window) => _ = SetActiveWindow(window);

    internal static void Own(FloatingForm form, nint owner) {
        if (form.ControlObject is not System.Windows.Window window) return;
        WindowInteropHelper native = new(window);
        if (native.Owner != owner) native.Owner = owner;
    }

    private static Option<SKRect> Placed(nint window) {
        if (GetClientRect(window, out Edges area) is 0) return None;
        _ = MapWindowPoints(window, 0, ref area, 2);
        RectangleF logical = RhinoAppearance.Logical(System.Drawing.Rectangle.FromLTRB(area.Left, area.Top, area.Right, area.Bottom));
        return SKRect.Create(logical.X, logical.Y, logical.Width, logical.Height);
    }

    // --- [CLEANUP]

    public void Dispose() {
        _ = UnhookWinEvent(_hook);
        GC.KeepAlive(_moved);
    }
}
