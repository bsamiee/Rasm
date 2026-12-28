using System.Drawing.Imaging;
using Rasm.Editing;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Widgets;
using Rasm.Skia.Hosting;
using Rasm.Skia.Rendering;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.UI;
using SkiaSharp;

namespace Rasm.RhinoCommon.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record PaneRaster(DisplayBitmap Image, ResourceLease Lease) : IDisposable {
    private static readonly SKImageInfo s_format = new(0, 0, SKColorType.Bgra8888, SKAlphaType.Premul);
    private static readonly SKSurfaceProperties s_properties = new(SKPixelGeometry.Unknown);

    internal static PaneRenderer OpenRenderer() => new(new PaintDevice.Raster(), s_format, s_properties);

    internal static IO<PaneRaster> Of(PaneRenderer renderer, PresentedPane pane, float scale, Option<(SKImage Image, SKRect Frame)> behind = default)
        => SKRectI.Ceiling(SKRect.Create(pane.Frame.Width * scale, pane.Frame.Height * scale), outwards: true).Size switch {
            { Width: > 0, Height: > 0 } pixels =>
                (from bitmap in use(() => new System.Drawing.Bitmap(pixels.Width, pixels.Height, PixelFormat.Format32bppPArgb))
                 from raster in Painted(bitmap, renderer, pane, scale, behind).Transferring(
                     lease => IO.lift(() => new PaneRaster(new DisplayBitmap(bitmap), lease)), static lease => IO.lift(lease.Dispose))
                 select raster).Bracket(),
            var pixels => IO.fail<PaneRaster>(Fault.Of(RhinoReason.OutOfRange, pixels)),
        };

    private static IO<ResourceLease> Painted(System.Drawing.Bitmap bitmap, PaneRenderer renderer, PresentedPane pane, float scale, Option<(SKImage Image, SKRect Frame)> behind)
        => (from rows in use(IO.lift(() => bitmap.LockBits(new System.Drawing.Rectangle(System.Drawing.Point.Empty, bitmap.Size), ImageLockMode.WriteOnly, bitmap.PixelFormat)),
                rows => IO.lift(() => bitmap.UnlockBits(rows)))
            let info = s_format.WithSize(bitmap.Width, bitmap.Height)
            from surface in use(IO.lift(() => Optional(SKSurface.Create(info, rows.Scan0, rows.Stride, s_properties)).ToFin(Fault.Of(RhinoReason.Missing, info))))
            let frame = behind.Map(static row => row.Frame).IfNone(pane.Frame)
            from scaled in IO.lift(() => {
                surface.Canvas.Clear(SKColors.Transparent);
                surface.Canvas.Scale(scale);
                surface.Canvas.Translate(frame.Location - pane.Frame.Location);
            })
            from lease in renderer.Render(surface.Canvas, Seq(pane), frame, behind.Map(static row => row.Image))
            select lease).Bracket();

    public void Dispose() {
        Image.Dispose();
        Lease.Dispose();
    }
}

internal sealed class FramedPanes(RhinoDoc doc, Func<RhinoView, bool> viewports, Func<HostSignal, IO<bool>> sent,
    Func<Key, Option<(Point3d World, SKPoint Screen)>> target) : IDisposable {
    private sealed record Placement(PresentedPane Pane, Point3d World, SKPoint Screen, bool Raised) {
        internal SKPoint Offset => Pane.Frame.Location - Screen;

        internal bool SamePicture(Placement next)
            => ReferenceEquals(Pane.Painting, next.Pane.Painting) && Pane.Frame.Size == next.Pane.Frame.Size && Pane.Opacity.Equals(next.Pane.Opacity)
                && Pane.Clip.Size == next.Pane.Clip.Size && Pane.Local(Pane.Clip.Location) == next.Pane.Local(next.Pane.Clip.Location);
    }

    private sealed class Tag(Key key, Func<RhinoView, bool> viewports, Func<HostSignal, IO<bool>> sent)
        : UserInterfaceControl(System.Drawing.Point.Empty, System.Drawing.Size.Empty), IDisposable {
        private readonly PaneRenderer _renderer = PaneRaster.OpenRenderer();
        private Option<Placement> _placed;
        private HashMap<float, PaneRaster> _rasters;

        internal bool Placed(Option<Placement> next) {
            Option<Placement> prior = _placed;
            _placed = next;
            bool pictured = prior.Exists(held => next.Exists(held.SamePicture));
            if (!pictured) Cleared();
            return !pictured || prior.Exists(held => next.Exists(after => (held.World, held.Offset, held.Raised) != (after.World, after.Offset, after.Raised)));
        }

        // --- [DRAWING]

        protected override void OnDraw(DrawEventArgs args)
            => ignore(Session.Run((
                from placed in _placed
                from viewport in Optional(args.Viewport)
                where !placed.Raised && placed.Pane.Visible && Optional(viewport.ParentView).Exists(viewports)
                select Drawn(placed, viewport.WorldToClient(placed.World), args.Display)).IfNone(unitIO)));

        private IO<Unit> Drawn(Placement placed, Point2d origin, DisplayPipeline display) {
            float scale = display.DpiScale;
            float per = Client(scale);
            return _rasters.Find(scale).Match(
                    Some: IO.pure,
                    None: () => PaneRaster.Of(_renderer, placed.Pane, scale).Bind(raster => IO.lift(() => {
                        _rasters = _rasters.AddOrUpdate(scale, raster);
                        return raster;
                    })))
                .Bind(raster => IO.lift(() => display.DrawBitmap(raster.Image,
                    (int)double.Round(origin.X + placed.Offset.X * per, MidpointRounding.ToEven),
                    (int)double.Round(origin.Y + placed.Offset.Y * per, MidpointRounding.ToEven),
                    (int)MathF.Ceiling(placed.Pane.Frame.Width * per),
                    (int)MathF.Ceiling(placed.Pane.Frame.Height * per))));
        }

        private static float Client(float scale) => OperatingSystem.IsWindows() ? scale : 1f;

        // --- [POINTER]

        private Option<(PresentedPane Pane, SKPoint At)> Aimed(MouseState mouse)
            => from placed in _placed
               from view in Optional(mouse.View)
               where placed.Pane.Visible && viewports(view)
               let origin = view.ActiveViewport.WorldToClient(placed.World)
               let per = Client(mouse.DpiScale)
               select (placed.Pane, placed.Screen + new SKPoint((float)(mouse.Location.X - origin.X) / per, (float)(mouse.Location.Y - origin.Y) / per));

        protected override bool IsMouseOver(MouseState mouse) => Aimed(mouse).Exists(static aim => aim.Pane.Accepts(aim.At, Touches.None));

        private void Pointed(MouseState mouse, EditPhase phase, int clicks)
            => Aimed(mouse).Map<InputEvent>(aim => mouse.Button switch {
                MouseButton.None => new InputEvent.Hover(Some(aim.At)),
                var button => new InputEvent.Pointer(phase, aim.At, button switch {
                    MouseButton.Right => PointerButton.Secondary,
                    MouseButton.Middle => PointerButton.Auxiliary,
                    _ => PointerButton.Primary,
                }, clicks),
            }).Iter(Received);

        private void Received(InputEvent input)
            => ignore(Session.Run(HeldKeys.Read.Bind(keys => sent(input with { Modifiers = keys.Modifiers, Pane = key }))));

        protected override void OnMouseEnter(MouseState mouse) => Pointed(mouse, EditPhase.Step, 0);

        protected override void OnMouseMove(MouseState mouse) => Pointed(mouse, EditPhase.Step, 0);

        protected override void OnMouseDown(MouseState mouse) => Pointed(mouse, EditPhase.Begin, 1);

        protected override void OnMouseUp(MouseState mouse) => Pointed(mouse, EditPhase.Commit, 1);

        protected override void OnMouseDoubleClick(MouseState mouse) => Pointed(mouse, EditPhase.Begin, 2);

        protected override void OnMouseLeave(MouseState mouse) => Received(new InputEvent.Hover(None));

        // --- [CLEANUP]

        private void Cleared() {
            HashMap<float, PaneRaster> held = _rasters;
            _rasters = [];
            held.Iter(static (_, raster) => raster.Dispose());
        }

        public void Dispose() {
            _placed = None;
            Cleared();
            _renderer.Dispose();
        }
    }

    private readonly Guid _group = Guid.NewGuid();
    private HashMap<Key, Tag> _tags;

    // --- [PRESENTING]

    internal IO<Unit> Present(Seq<PresentedPane> panes, Option<Key> raised)
        => IO.lift(() => {
            bool closed = Closed(_tags.Filter((key, _) => !panes.Exists(pane => pane.Key == key)));
            return panes.Traverse(pane => Placed(pane, raised == Some(pane.Key))).As().Map(changed => closed || changed.Exists(identity));
        }).Bind(changed => when(changed, IO.lift(() => toSeq(doc.Views.GetViewList(ViewTypeFilter.All)).Filter(viewports).Iter(static view => view.RedrawOverlays()))).As()).OnMainThread;

    private Fin<bool> Placed(PresentedPane pane, bool raised)
        => _tags.Find(pane.Key).Match(Some: Fin.Succ, None: () => Opened(pane.Key))
            .Map(tag => tag.Placed(pane.Region.Bind(target).Map(point => new Placement(pane, point.World, point.Screen, raised))));

    private Fin<Tag> Opened(Key key) {
        Tag tag = new(key, viewports, sent);
        return Fault.Unless(doc.ViewUserInterface.Add(tag, _group), RhinoReason.Declined, key).Map(_ => {
            _tags = _tags.Add(key, tag);
            return tag;
        }).MapFail(error => fun(tag.Dispose)().Return(error));
    }

    private bool Closed(HashMap<Key, Tag> gone) {
        _tags = _tags.RemoveRange(gone.Keys);
        gone.Iter((_, tag) => {
            ignore(doc.ViewUserInterface.Remove(tag));
            tag.Dispose();
        });
        return !gone.IsEmpty;
    }

    public void Dispose() => ignore(Closed(_tags));
}
