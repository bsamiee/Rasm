using System.ComponentModel;
using System.Runtime.Versioning;
using AppKit;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Input;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Where a pressed pen touches a view, in its pixels, how firmly from 0 to 1, how far it leans to the right and up, and whether its other end touches. A mouse presses fully")]
public readonly record struct PenSample(uint View, Point2d Client, double Pressure, Vector2d Tilt, bool Eraser);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Pen {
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
