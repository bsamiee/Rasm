using System.Runtime.Versioning;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rasm.UI.Hosting;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rhino;
using Rhino.Display;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Panes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CapturedPanes {
    internal static IO<Unit> Drawn(RhinoDoc doc, Func<RhinoView, bool> viewports, IO<Mount> mounted, ViewportArea area)
        => new Display.Conduits.Conduit(new ConduitChannel.Drawn(FrameStage.Foreground, args => ignore(Session.Run(Painted(doc, viewports, mounted, area, args))))) {
            Binding = new ConduitBinding.Bound(doc, [new ViewportSet.Every(ViewTypeFilter.All, Details: false)]),
        }.Enable(new Redraw.Silent());

    private static IO<Unit> Painted(RhinoDoc doc, Func<RhinoView, bool> viewports, IO<Mount> mounted, ViewportArea area, DrawEventArgs args)
        => (args.Display.IsInViewCapture || args.Display.IsPrinting, Optional(args.Viewport.ParentView).Filter(viewports).Bind(view => area.Of(view).Bind(area.Region))) switch {
            (true, { IsSome: true } seat) =>
                from mount in mounted
                from printed in Printed(doc, args.Display)
                from drawn in seat.ToSeq()
                    .Bind(held => mount.Panes
                        .Filter(pane => pane.Captured
                            && ((pane.Plane == PanePlane.Above && mount.Stage.Detached(pane.Region) == held.Region.Window) || (pane.Plane == PanePlane.Framed && printed)))
                        .Map(pane => (held.Region, Pane: pane)))
                    .MapM(placed => Placed(args.Display, placed.Region, placed.Pane))
                select unit,
            _ => unitIO,
        };

    private static IO<bool> Printed(RhinoDoc doc, DisplayPipeline display)
        => OperatingSystem.IsMacOS() switch {
            true => Framed(doc, display),
            false => IO.pure(display.IsPrinting),
        };

    [SupportedOSPlatform("macos")]
    private static IO<bool> Framed(RhinoDoc doc, DisplayPipeline display) => MetalFrame.Read(display, doc.ModelAbsoluteTolerance).Map(static frame => frame.Print.IsSome);

    private static IO<Unit> Placed(DisplayPipeline display, StageRegion region, MountedPane pane) {
        (float span, SKPoint corner) = display.IsInTiledDraw(out System.Drawing.Size full, out System.Drawing.Rectangle tile) switch {
            true => (full.Width, new SKPoint(tile.X, tile.Y)),
            false => (display.FrameSize.Width, SKPoint.Empty),
        };
        float scale = region.Frame.Width switch {
            > 0f and var width => span / width,
            _ => 0f,
        };
        SKRect placed = SKRect.Create(
            (pane.Frame.Left - region.Frame.Left) * scale - corner.X,
            (pane.Frame.Top - region.Frame.Top) * scale - corner.Y,
            pane.Frame.Width * scale,
            pane.Frame.Height * scale);
        return use(IO.lift(() => FramedPanes.Rastered(pane.Painting, SKRectI.Ceiling(placed).Size, scale)), static bitmap => bitmap.Dispose())
            .Bind(bitmap => IO.lift(() => display.DrawBitmap(bitmap, (int)placed.Left, (int)placed.Top, (int)placed.Width, (int)placed.Height)))
            .Bracket();
    }
}
