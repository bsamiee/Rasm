using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using Eto.Forms;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Events;
using Rhino;
using Rhino.Display;
using Rhino.UI;

namespace Rasm.RhinoCommon.PlugIns.Input;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum HeldKey {
    None = (int)rhino_key_flags.none,
    Shift = (int)rhino_key_flags.shift,
    Command = (int)rhino_key_flags.command,
    Option = (int)rhino_key_flags.option,
    Control = (int)rhino_key_flags.control,
    Escape = (int)rhino_key_flags.escape,
    LeftButton = (int)rhino_key_flags.left_button,
    RightButton = (int)rhino_key_flags.right_button,
    MiddleButton = (int)rhino_key_flags.middle_button,
}

public enum MouseEventKind { Move, EndMove, Down, EndDown, Up, EndUp, DoubleClick, Enter, Hover, Leave }

public sealed record MouseEvent(MouseEventKind Kind, MouseCallbackEventArgs Args) {
    internal Option<(RhinoView View, Guid Viewport, System.Drawing.Point Client)> Sample
        => Optional(Args.View).Map(view => (view, view.ActiveViewportID, Args.ViewportPoint));
}

[Description("Where a pressed pen touches a view, in its pixels, how firmly from 0 to 1, how far it leans to the right and up, and whether its other end touches. A mouse presses fully")]
public readonly record struct PenSample(uint View, Point2d Client, double Pressure, Vector2d Tilt, bool Eraser);

internal sealed class MouseHook(Action<MouseEvent> deliver) : MouseCallback {
    protected override void OnMouseMove(MouseCallbackEventArgs e) => Raised(MouseEventKind.Move, e);

    protected override void OnEndMouseMove(MouseCallbackEventArgs e) => Raised(MouseEventKind.EndMove, e);

    protected override void OnMouseDown(MouseCallbackEventArgs e) => Raised(MouseEventKind.Down, e);

    protected override void OnEndMouseDown(MouseCallbackEventArgs e) => Raised(MouseEventKind.EndDown, e);

    protected override void OnMouseUp(MouseCallbackEventArgs e) => Raised(MouseEventKind.Up, e);

    protected override void OnEndMouseUp(MouseCallbackEventArgs e) => Raised(MouseEventKind.EndUp, e);

    protected override void OnMouseDoubleClick(MouseCallbackEventArgs e) => Raised(MouseEventKind.DoubleClick, e);

    protected override void OnMouseEnter(MouseCallbackEventArgs e) => Raised(MouseEventKind.Enter, e);

    protected override void OnMouseHover(MouseCallbackEventArgs e) => Raised(MouseEventKind.Hover, e);

    protected override void OnMouseLeave(MouseCallbackEventArgs e) => Raised(MouseEventKind.Leave, e);

    private void Raised(MouseEventKind kind, MouseCallbackEventArgs args)
        => ignore(Try.lift(() => deliver(new MouseEvent(kind, args))).Run().IfFail(static error => Session.Failed(error, nameof(Pointer.Events))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HeldKeys {
    private static readonly Seq<(Keys Key, HeldKey Held)> s_modifiers = [
        (Keys.Shift, HeldKey.Shift), (Keys.Application, HeldKey.Command), (Keys.Alt, HeldKey.Option), (Keys.Control, HeldKey.Control),
    ];

    private static readonly Seq<(MouseButtons Button, HeldKey Held)> s_buttons = [
        (MouseButtons.Primary, HeldKey.LeftButton), (MouseButtons.Alternate, HeldKey.RightButton), (MouseButtons.Middle, HeldKey.MiddleButton),
    ];

    public static unsafe IO<HeldKey> Read
        => IO.lift(static () => Native.Available
            ? Native.Value<rhino_input_state>(nameof(Read), static state => PlugInNative.rhino_input_state_read(document: 0, state)).Map(static state => (HeldKey)state.keys)
            : PressedAt(Keyboard.Modifiers, Mouse.Buttons)).OnMainThread;

    private static HeldKey PressedAt(Keys keys, MouseButtons buttons)
        => s_modifiers.Fold(HeldKey.None, (held, row) => keys.HasFlag(row.Key) ? held | row.Held : held)
            | s_buttons.Fold(HeldKey.None, (held, row) => buttons.HasFlag(row.Button) ? held | row.Held : held);

    public static HostEvent<HeldKey> Changed { get; } = new(
        nameof(Changed),
        static deliver => HostEvent.Of<EventArgs>(static handler => Keyboard.ModifiersChanged += handler, static handler => Keyboard.ModifiersChanged -= handler)
            .Within(_ => Read.Bind(keys => IO.lift(() => deliver(keys)))));

    public static HostEvent<ConsoleKey> Pressed { get; } =
        HostEvent.Of<RhinoApp.KeyboardHookEvent, int>(static handler => RhinoApp.KeyboardEvent += handler, static handler => RhinoApp.KeyboardEvent -= handler,
                static deliver => new RhinoApp.KeyboardHookEvent(deliver))
            .Choose(static key => Conversions.Present(Enum.IsDefined((ConsoleKey)key), (ConsoleKey)key));

    public static HostEvent<Unit> Escaped => ApplicationEvents.EscapeKeyPressed;
}

public static partial class Pointer {
    [StructLayout(LayoutKind.Sequential)]
    private readonly record struct ScreenPixel(int X, int Y);

    public static DocumentEvent<MouseEvent> Events { get; } = new(
        nameof(Events),
        static deliver => Scopes.Acquired(IO.lift(() => new MouseHook(deliver) { Enabled = true }).OnMainThread,
            static hook => IO.lift(() => ignore(hook.Enabled = false)).OnMainThread).Map(unit),
        static raised => raised.Sample.Bind(static point => Conversions.Serial(point.View.Document)));

    public static IO<Point2d> Location => IO.lift(static () => MouseCursor.Location).OnMainThread;

    [Description("The viewport under the pointer, a detail before its page, with the pointer in pixels of its view. None where another window or panel lies over it")]
    public static IO<Option<(ViewportRef Row, System.Drawing.Point At)>> Over(RhinoDoc doc)
        => from rows in Viewports.Resolve(doc, new ViewportSet.Every(ViewTypeFilter.All, Details: true))
           from pointer in Location.Map(static at => new ScreenPixel((int)double.Round(at.X, MidpointRounding.ToEven), (int)double.Round(at.Y, MidpointRounding.ToEven)))
           from found in IO.lift(() =>
               from view in Viewports.Views(rows).Find(view => IsOver(view, pointer))
               let at = view.ScreenToClient(new System.Drawing.Point(pointer.X, pointer.Y))
               from row in rows.Rev().Find(row => row.View.RuntimeSerialNumber == view.RuntimeSerialNumber && row.Viewport.Bounds.Contains(at))
               select (Row: row, At: at))
           select found;

    private static bool IsOver(RhinoView view, ScreenPixel pointer)
        => OperatingSystem.IsMacOS() ? Viewports.Content(view).Bind(Viewports.Viewed).Exists(IsOver)
            : OperatingSystem.IsWindows() && WindowFromPoint(pointer) is var front && (front == view.Handle || IsChild(view.Handle, front) is not 0);

    [SupportedOSPlatform("macos")]
    private static bool IsOver(NSView content)
        => NSEvent.CurrentMouseLocation is var at && content.Window is { } window && NSWindow.WindowNumberAtPoint(at, 0) == window.WindowNumber
            && window.ContentView?.HitTest(window.ConvertPointFromScreen(at))?.IsDescendantOf(content) is true;

    [LibraryImport("user32")]
    [SupportedOSPlatform("windows")]
    private static partial nint WindowFromPoint(ScreenPixel at);

    [LibraryImport("user32")]
    [SupportedOSPlatform("windows")]
    private static partial int IsChild(nint parent, nint window);

    public static IO<Unit> Release => Calls.Accepted(static () => RhinoApp.ReleaseMouseCapture()).OnMainThread;

    public static IO<Unit> Tip(Option<string> text) => IO.lift(() => MouseCursor.SetToolTip(Conversions.Unset(text.Map(static held => LocalText.Of(held).Local)))).OnMainThread;

    public static IO<T> Waiting<T>(IO<T> work)
        => (from cursor in Scopes.Acquired(IO.lift(static () => new WaitCursor()).OnMainThread, static held => IO.lift(held.Dispose).OnMainThread)
            from shown in IO.lift(cursor.Set).OnMainThread
            from result in work
            select result).Bracket();

    // --- [PEN]

    [Description("Every place a pressed pen or mouse reports over the views of a document, where Rhino's own moves leave some out. macOS alone reports any")]
    public static HostEvent<PenSample> Dragged(RhinoDoc doc) => new(nameof(Dragged), deliver => OperatingSystem.IsMacOS() ? Monitored(doc, deliver) : unitIO);

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Monitored(RhinoDoc doc, Action<PenSample> deliver)
        => (from erasing in atomIO(value: false)
            from views in IO.lift(() => toSeq(doc.Views).Choose(static view => Viewports.Content(view).Bind(Viewports.Viewed).Map(content => (View: view, Content: content))).Strict())
            from monitor in Scopes.Acquired(
                IO.lift(() => NSEvent.AddLocalMonitorForEventsMatchingMask(NSEventMask.LeftMouseDown | NSEventMask.LeftMouseDragged | NSEventMask.TabletProximity, raised => {
                    ignore(Try.lift(() => views.Find(row => row.Content.Window is { } window && window.Equals(raised.Window)
                        && row.Content.IsMouseInRect(row.Content.ConvertPointFromView(raised.LocationInWindow, aView: null), row.Content.Bounds))
                        .Bind(row => Sampled(raised, row.View, row.Content, erasing)).Iter(deliver)).Run().IfFail(static error => Session.Failed(error, nameof(Dragged))));
                    return raised;
                })),
                static held => IO.lift(() => NSEvent.RemoveMonitor(held)).OnMainThread)
            select unit).OnMainThread;

    [SupportedOSPlatform("macos")]
    private static Option<PenSample> Sampled(NSEvent raised, RhinoView view, NSView content, Atom<bool> erasing) {
        NSEventSubtype kind = raised.Type is NSEventType.TabletProximity ? NSEventSubtype.TabletProximity : (NSEventSubtype)raised.Subtype;
        bool eraser = erasing.Swap(held => kind is NSEventSubtype.TabletProximity ? raised.PointingDeviceType is NSPointingDeviceType.Eraser : held);
        (double x, double y) = content.ConvertPointFromView(raised.LocationInWindow, aView: null) switch { var at => ((double)at.X, (double)(content.IsFlipped ? at.Y : content.Bounds.Height - at.Y)) };
        double scale = view.DisplayPipeline.DpiScale;
        bool pen = kind is NSEventSubtype.TabletPoint;
        return Conversions.Present(raised.Type is not NSEventType.TabletProximity, new PenSample(
            view.RuntimeSerialNumber, new Point2d(x * scale, y * scale), pen ? raised.Pressure : 1d, pen ? new Vector2d(raised.Tilt.X, raised.Tilt.Y) : Vector2d.Zero, pen && eraser));
    }
}
