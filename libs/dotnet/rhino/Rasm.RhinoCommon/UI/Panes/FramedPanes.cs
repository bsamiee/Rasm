using System.Drawing.Imaging;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Rendering;
using Rhino;
using Rhino.Display;
using Rhino.UI;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Panes;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class FramedPanes(RhinoDoc doc, Func<RhinoView, bool> viewports, Func<HostSignal, IO<bool>> sent,
    Func<Key, Option<(Point3d World, SKPoint Screen)>> target) : IDisposable {

    // --- [STATE]

    private sealed record Held(Tag Item) {
        internal Option<Point3d> Target { get; init; }
        internal SKRect Frame { get; init; }
        internal SKRect Clip { get; init; }
        internal float Opacity { get; init; }
        internal Seq<TouchShape> Touches { get; init; }
        internal Option<Painting> Painting { get; init; }
        internal Option<DisplayBitmap> Bitmap { get; init; }
        internal float Scale { get; init; }
    }

    private readonly Guid _group = Guid.NewGuid();
    private readonly Atom<HashMap<Key, Held>> _held = Atom(HashMap<Key, Held>());

    // --- [CHANGES]

    internal IO<Unit> Apply(Seq<PaneChange> changes)
        => changes.IsEmpty ? unitIO :
            from applied in changes.MapM(Apply)
            from redrawn in when(changes.Exists(static change => change is PaneChange.Moved or PaneChange.Painted or PaneChange.Closed),
                IO.lift(() => toSeq(doc.Views.GetViewList(ViewTypeFilter.All)).Filter(viewports).Iter(static view => view.RedrawOverlays()))).As()
            select unit;

    private IO<Unit> Apply(PaneChange change)
        => change switch {
            PaneChange.Opened { Pane: var pane } =>
                from item in IO.lift(() => new Tag(this, pane))
                from added in IO.lift(() => Fault.Unless(doc.ViewUserInterface.Add(item, _group), RhinoReason.Declined, pane))
                from kept in _held.SwapIO(held => held.AddOrUpdate(pane, new Held(item)))
                select unit,
            PaneChange.Moved moved => Kept(moved.Pane, held => {
                Option<(Point3d World, SKPoint Screen)> placed = moved.Region.Bind(target);
                SKRect local = SKRect.Create(moved.Clip.Location - moved.Frame.Location, moved.Clip.Size);
                return held with {
                    Frame = SKRect.Create(moved.Frame.Location - placed.Map(static point => point.Screen).IfNone(SKPoint.Empty), moved.Frame.Size),
                    Target = placed.Map(static point => point.World),
                    Clip = local,
                    Opacity = moved.Opacity,
                    Scale = held.Frame.Size == moved.Frame.Size && held.Clip == local && held.Opacity.Equals(moved.Opacity) ? held.Scale : 0f,
                };
            }),
            PaneChange.Painted { Pane: var pane, Painting: var painting } => Kept(pane, held => held with { Painting = painting, Scale = 0f }),
            PaneChange.Touchable { Pane: var pane, Shapes: var shapes } => Kept(pane, held => held with { Touches = shapes }),
            PaneChange.Closed { Pane: var pane } =>
                from held in _held.ValueIO
                from gone in _held.SwapIO(map => map.Remove(pane))
                from removed in held.Find(pane).Traverse(item => IO.lift(() => doc.ViewUserInterface.Remove(item.Item))
                    .Ensuring(IO.lift(() => item.Bitmap.Iter(static bitmap => bitmap.Dispose())))).As()
                select unit,
            PaneChange.Backed or PaneChange.Placed or PaneChange.Spoken or PaneChange.Pointing or PaneChange.Entering or PaneChange.Focused or PaneChange.Lifted
                or PaneChange.Copied or PaneChange.Pasting or PaneChange.Browsing => unitIO,
        };

    private IO<Unit> Kept(Key pane, Func<Held, Held> change) => _held.SwapIO(held => held.TrySetItem(pane, change)).Map(static _ => unit);

    // --- [DRAWING]

    private Unit Drawn(Key pane, DrawEventArgs args)
        => ignore(Session.Run((
            from held in _held.Value.Find(pane)
            from target in held.Target
            from painting in held.Painting
            where held.Opacity > 0f && !held.Frame.IsEmpty && Optional(args.Viewport.ParentView).Exists(viewports)
            select Shown(pane, held, target, painting, args)).IfNone(unitIO)));

    private IO<Unit> Shown(Key pane, Held held, Point3d target, Painting painting, DrawEventArgs args) {
        float scale = args.Display.DpiScale;
        float per = Client(scale);
        Point2d origin = args.Viewport.WorldToClient(target);
        return from bitmap in held.Bitmap.Filter(_ => held.Scale.Equals(scale)).Map(static kept => IO.pure(kept)).IfNone(() =>
                   from made in Rastered(painting, held.Frame.Size, held.Clip, held.Opacity, scale)
                   from kept in Kept(pane, prior => prior with { Bitmap = made, Scale = scale })
                   from released in IO.lift(() => held.Bitmap.Iter(static image => image.Dispose()))
                   select made)
               from drawn in IO.lift(() => args.Display.DrawBitmap(
                   bitmap,
                   (int)double.Round(origin.X + held.Frame.Left * per, MidpointRounding.ToEven),
                   (int)double.Round(origin.Y + held.Frame.Top * per, MidpointRounding.ToEven),
                   (int)MathF.Ceiling(held.Frame.Width * per),
                   (int)MathF.Ceiling(held.Frame.Height * per)))
               select unit;
    }

    internal static IO<DisplayBitmap> Rastered(Painting painting, SKSize size, SKRect clip, float opacity, float scale)
        => SKRectI.Ceiling(SKRect.Create(size.Width * scale, size.Height * scale), outwards: true).Size switch {
            { Width: > 0, Height: > 0 } pixels =>
                (from bitmap in use(() => new System.Drawing.Bitmap(pixels.Width, pixels.Height, PixelFormat.Format32bppPArgb))
                 from drawn in Painted(bitmap, painting, clip, opacity, scale)
                 select new DisplayBitmap(bitmap)).Bracket(),
            var pixels => IO.fail<DisplayBitmap>(Fault.Of(RhinoReason.OutOfRange, pixels)),
        };

    private static IO<Unit> Painted(System.Drawing.Bitmap bitmap, Painting painting, SKRect clip, float opacity, float scale)
        => (from rows in use(IO.lift(() => bitmap.LockBits(new System.Drawing.Rectangle(System.Drawing.Point.Empty, bitmap.Size), ImageLockMode.WriteOnly, bitmap.PixelFormat)),
                rows => IO.lift(() => bitmap.UnlockBits(rows)))
            let info = new SKImageInfo(bitmap.Width, bitmap.Height, SKColorType.Bgra8888, SKAlphaType.Premul)
            from properties in use(() => new SKSurfaceProperties(SKPixelGeometry.Unknown))
            from surface in use(IO.lift(() => Optional(SKSurface.Create(info, rows.Scan0, rows.Stride, properties)).ToFin(Fault.Of(RhinoReason.Missing, info))))
            from painter in use(() => new Painter(new PaintDevice.Raster(), info, properties))
            from cleared in IO.lift(() => surface.Canvas.Clear(SKColors.Transparent))
            from scaled in IO.lift(() => surface.Canvas.Scale(scale))
            from clipped in IO.lift(() => surface.Canvas.ClipRect(clip))
            from restore in use(() => new SKAutoCanvasRestore(surface.Canvas))
            from faded in opacity switch {
                < 1f => use(() => new SKPaint { ColorF = new SKColorF(1f, 1f, 1f, opacity) }).Bind(fade => IO.lift(() => surface.Canvas.SaveLayer(clip, fade))).Map(unit),
                _ => unitIO,
            }
            from drawn in painter.Draw(surface.Canvas, painting, [])
            select drawn).Bracket();

    private static float Client(float scale)
        => OperatingSystem.IsWindows() switch {
            true => scale,
            false => 1f,
        };

    // --- [POINTER]

    private Option<(Held Item, SKPoint At)> Placed(Key pane, MouseState mouse)
        => from held in _held.Value.Find(pane)
           where held.Opacity > 0f && viewports(mouse.View)
           from target in held.Target
           let per = Client(mouse.DpiScale)
           let origin = mouse.View.ActiveViewport.WorldToClient(target)
           select (held, new SKPoint((float)((mouse.Location.X - origin.X) / per) - held.Frame.Left, (float)((mouse.Location.Y - origin.Y) / per) - held.Frame.Top));

    private bool Over(Key pane, MouseState mouse)
        => Placed(pane, mouse).Exists(hit => hit.Item.Clip.Contains(hit.At.X, hit.At.Y) && hit.Item.Touches.Exists(shape => shape.Holds(hit.At)));

    private Unit Pointed(Key pane, MouseState mouse, EditPhase phase, int clicks)
        => Received(pane, Placed(pane, mouse).Map(hit => mouse.Button switch {
            MouseButton.None => (InputEvent)new InputEvent.Hover(Some(hit.At)),
            var button => new InputEvent.Pointer(phase, hit.At, button switch {
                MouseButton.Right => PointerButton.Secondary,
                MouseButton.Middle => PointerButton.Auxiliary,
                _ => PointerButton.Primary,
            }, clicks),
        }));

    private Unit Received(Key pane, Option<InputEvent> input) => ignore(Session.Run(input.Traverse(held => sent(new HostSignal.Received(pane, held))).As()));

    // --- [RELEASE]

    public void Dispose()
        => ignore((
            from held in _held.ValueIO
            from cleared in _held.SwapIO(static _ => [])
            from removed in IO.lift(() => doc.ViewUserInterface.RemoveByGroupId(_group))
                .Ensuring(IO.lift(() => toSeq(held.Values).Iter(static item => item.Bitmap.Iter(static bitmap => bitmap.Dispose()))))
            select unit).RunSafe());

    // --- [HOST_OBJECTS]

    private sealed class Tag : UserInterfaceControl {
        private readonly FramedPanes _owner;
        private readonly Key _pane;

        internal Tag(FramedPanes owner, Key pane) : base(System.Drawing.Point.Empty, System.Drawing.Size.Empty) => (_owner, _pane, DisplayOrder) = (owner, pane, 1);

        protected override void OnDraw(DrawEventArgs args) => _owner.Drawn(_pane, args);

        protected override bool IsMouseOver(MouseState mouse) => _owner.Over(_pane, mouse);

        protected override void OnMouseEnter(MouseState mouse) => _owner.Pointed(_pane, mouse, EditPhase.Step, 0);

        protected override void OnMouseMove(MouseState mouse) => _owner.Pointed(_pane, mouse, EditPhase.Step, 0);

        protected override void OnMouseDown(MouseState mouse) => _owner.Pointed(_pane, mouse, EditPhase.Begin, 1);

        protected override void OnMouseUp(MouseState mouse) => _owner.Pointed(_pane, mouse, EditPhase.Commit, 1);

        protected override void OnMouseDoubleClick(MouseState mouse) => _owner.Pointed(_pane, mouse, EditPhase.Begin, 2);

        protected override void OnMouseLeave(MouseState mouse) => _owner.Received(_pane, Some<InputEvent>(new InputEvent.Hover(None)));
    }
}
