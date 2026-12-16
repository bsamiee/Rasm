using System.Numerics;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Depth;
using Rasm.UI.Hosting;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rhino;
using Rhino.Display;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.Panes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ViewportPointer {
    internal static IO<Unit> Follow(RhinoDoc doc, ViewportPaneHost host, ViewportArea area, bool depth)
        => Pointer.Events.In(doc).Within(mouse => mouse.Kind switch {
            MouseEventKind.Move or MouseEventKind.Enter or MouseEventKind.Hover => Moved(doc, host, area, depth, mouse.Args),
            MouseEventKind.Leave => host.Sent(new HostSignal.Pointed(None)).Map(static _ => unit),
            MouseEventKind.EndMove or MouseEventKind.Down or MouseEventKind.EndDown or MouseEventKind.Up or MouseEventKind.EndUp or MouseEventKind.DoubleClick => unitIO,
        });

    private static IO<Unit> Moved(RhinoDoc doc, ViewportPaneHost host, ViewportArea area, bool depth, MouseCallbackEventArgs args)
        => from canceled in when(host.Holds(args.View, args.ViewportPoint), IO.lift(() => ignore(args.Cancel = true))).As()
           from pointed in area.Of(args.View).Bind(area.Region).Traverse(seat => Spotted(doc, seat.View, seat.Region, depth, args.ViewportPoint)
               .Bind(spot => host.Sent(new HostSignal.Pointed(Some(spot))))).As()
           select unit;

    private static IO<Spot> Spotted(RhinoDoc doc, RhinoView view, StageRegion region, bool depth, System.Drawing.Point client)
        => from read in depth switch {
            true => DepthReading.Read(
                doc,
                new DepthSource.Drawn(new ViewportTarget.Serial(view.RuntimeSerialNumber), Region: Some(new System.Drawing.Rectangle(client, new System.Drawing.Size(1, 1)))),
                static reading => reading.Samples([System.Drawing.Point.Empty]).Map(static samples => samples.Head.Map(static sample => sample.Depth))),
            false => IO.pure(Option<double>.None),
        }
           let at = ViewportArea.At(view, region, new Point2d(client.X, client.Y))
           select new Spot(
               new Vector2(at.X, at.Y),
               (region.Frame.Width, region.Frame.Height) switch {
                   ( > 0f, > 0f) => new Vector2((at.X - region.Frame.Left) / region.Frame.Width, (at.Y - region.Frame.Top) / region.Frame.Height),
                   _ => Vector2.Zero,
               },
               region.Key,
               read);
}
