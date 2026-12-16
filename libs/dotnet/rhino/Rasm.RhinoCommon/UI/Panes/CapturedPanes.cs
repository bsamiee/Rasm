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
        => (args.Display.IsInViewCapture || args.Display.IsPrinting)
            ? Optional(args.Viewport.ParentView).Filter(viewports).Bind(area.Region)
                .Filter(static region => region.Frame.Width > 0f)
                .Traverse(region => Draw(doc, args.Display, region, mounted)).As().Map(unit)
            : unitIO;

    private static IO<Unit> Draw(RhinoDoc doc, DisplayPipeline display, StageRegion region, IO<Mount> mounted) {
        (float span, SKPoint corner) = display.IsInTiledDraw(out System.Drawing.Size full, out System.Drawing.Rectangle tile)
            ? (full.Width, new SKPoint(tile.X, tile.Y))
            : (display.FrameSize.Width, SKPoint.Empty);
        float scale = span / region.Frame.Width;
        SKRect window = SKRect.Create(display.FrameSize.Width, display.FrameSize.Height);
        return from mount in mounted
               let panes = mount.Panes.Filter(static pane => pane.Captured && pane.Opacity > 0f && !pane.Frame.IsEmpty).Strict()
               from printed in panes.Exists(static pane => pane.Plane == PanePlane.Framed) ? Printed(doc, display) : IO.pure(false)
               from drawn in panes.Filter(pane => (pane.Plane == PanePlane.Above && mount.Stage.Detached(pane.Region) == region.Window)
                       || (pane.Plane == PanePlane.Framed && printed))
                   .Map(pane => (Pane: pane, Frame: SKRect.Create(
                       (pane.Frame.Left - region.Frame.Left) * scale - corner.X,
                       (pane.Frame.Top - region.Frame.Top) * scale - corner.Y,
                       pane.Frame.Width * scale, pane.Frame.Height * scale)))
                   .Filter(placed => placed.Frame.IntersectsWith(window))
                   .MapM(placed => Placed(display, placed.Pane, placed.Frame, scale))
               select unit;
    }

    private static IO<bool> Printed(RhinoDoc doc, DisplayPipeline display)
        => OperatingSystem.IsMacOS() switch {
            true => Framed(doc, display),
            false => IO.pure(display.IsPrinting),
        };

    [SupportedOSPlatform("macos")]
    private static IO<bool> Framed(RhinoDoc doc, DisplayPipeline display) => MetalFrame.Read(display, doc.ModelAbsoluteTolerance).Map(static frame => frame.Print.IsSome);

    private static IO<Unit> Placed(DisplayPipeline display, MountedPane pane, SKRect frame, float scale) {
        SKRect clip = SKRect.Create(pane.Clip.Location - pane.Frame.Location, pane.Clip.Size);
        SKRectI pixels = SKRectI.Ceiling(frame, outwards: true);
        return use(IO.lift(() => FramedPanes.Rastered(pane.Painting, pane.Frame.Size, clip, pane.Opacity, scale)))
            .Bind(bitmap => IO.lift(() => display.DrawBitmap(bitmap, pixels.Left, pixels.Top, pixels.Width, pixels.Height)))
            .Bracket();
    }
}
