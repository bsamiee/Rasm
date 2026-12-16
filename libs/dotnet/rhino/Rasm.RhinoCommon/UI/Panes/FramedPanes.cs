using System.Drawing.Imaging;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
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

internal sealed class FramedPanes(RhinoDoc doc, Func<RhinoView, bool> viewports, IO<HashMap<Key, Point3d>> targets, Func<HostSignal, IO<bool>> sent) : IDisposable {

    // --- [STATE]

    private sealed record Held(Tag Item, Option<Key> Source) {
        internal Option<Point3d> Target { get; init; }
        internal SKRect Frame { get; init; }
        internal Seq<TouchShape> Touches { get; init; }
        internal Option<Painting> Painting { get; init; }
        internal Option<DisplayBitmap> Bitmap { get; init; }
        internal float Scale { get; init; }
    }

    private readonly Guid _group = Guid.NewGuid();
    private readonly Atom<HashMap<Key, Held>> _held = Atom(HashMap<Key, Held>());

    // --- [CHANGES]

    internal IO<Unit> Apply(PaneChange change)
        => change switch {
            PaneChange.Opened { Pane: var pane, Region: var source } =>
                from item in IO.lift(() => new Tag(this, pane))
                from added in IO.lift(() => Fault.Unless(doc.ViewUserInterface.Add(item, _group), RhinoReason.Declined, pane))
                from kept in _held.SwapIO(held => held.AddOrUpdate(pane, new Held(item, source)))
                select unit,
            PaneChange.Moved { Pane: var pane, Frame: var frame } =>
                from projected in targets
                from kept in Kept(pane, held => held with { Frame = frame, Target = held.Source.Bind(projected.Find) })
                from redrawn in Redrawn
                select unit,
            PaneChange.Painted { Pane: var pane, Painting: var painting } => Kept(pane, held => held with { Painting = painting, Scale = 0f }).Bind(_ => Redrawn),
            PaneChange.Touchable { Pane: var pane, Shapes: var shapes } => Kept(pane, held => held with { Touches = shapes }),
            PaneChange.Closed { Pane: var pane } =>
                from held in _held.ValueIO
                from gone in _held.SwapIO(map => map.Remove(pane))
                from removed in held.Find(pane).Traverse(item => IO.lift(() => doc.ViewUserInterface.Remove(item.Item))
                    .Bind(_ => IO.lift(() => item.Bitmap.Iter(static bitmap => bitmap.Dispose())))).As()
                from redrawn in Redrawn
                select unit,
            PaneChange.Backed or PaneChange.Placed or PaneChange.Spoken or PaneChange.Pointing or PaneChange.Entering or PaneChange.Focused or PaneChange.Lifted
                or PaneChange.Copied or PaneChange.Pasting or PaneChange.Browsing => unitIO,
        };

    private IO<Unit> Kept(Key pane, Func<Held, Held> change) => _held.SwapIO(held => held.TrySetItem(pane, change)).Map(static _ => unit);

    private IO<Unit> Redrawn => IO.lift(() => toSeq(doc.Views.GetViewList(ViewTypeFilter.All)).Filter(viewports).Iter(static view => view.RedrawOverlays()));

    // --- [DRAWING]

    private Unit Drawn(Key pane, DrawEventArgs args)
        => ignore(Session.Run((
            from held in _held.Value.Find(pane)
            from target in held.Target
            from painting in held.Painting
            where viewports(args.Viewport.ParentView)
            select Shown(pane, held, target, painting, args)).IfNone(unitIO)));

    private IO<Unit> Shown(Key pane, Held held, Point3d target, Painting painting, DrawEventArgs args) {
        float scale = args.Display.DpiScale;
        float per = Client(scale);
        Point2d origin = args.Viewport.WorldToClient(target);
        return from bitmap in held.Bitmap.Filter(_ => held.Scale.Equals(scale)).Map(static kept => IO.pure(kept)).IfNone(() =>
                   from made in IO.lift(() => Rastered(painting, Pixels(held.Frame.Size, scale), scale))
                   from kept in Kept(pane, prior => prior with { Bitmap = made, Scale = scale })
                   from released in IO.lift(() => held.Bitmap.Iter(static stale => stale.Dispose()))
                   select made)
               from drawn in IO.lift(() => args.Display.DrawBitmap(
                   bitmap,
                   (int)double.Round(origin.X + held.Frame.Left * per, MidpointRounding.ToEven),
                   (int)double.Round(origin.Y + held.Frame.Top * per, MidpointRounding.ToEven),
                   (int)MathF.Ceiling(held.Frame.Width * per),
                   (int)MathF.Ceiling(held.Frame.Height * per)))
               select unit;
    }

    internal static Fin<DisplayBitmap> Rastered(Painting painting, SKSizeI pixels, float scale)
        => pixels switch {
            { Width: > 0, Height: > 0 } => Locked(painting, pixels, scale),
            _ => Fault.Of(RhinoReason.OutOfRange, pixels),
        };

    private static Fin<DisplayBitmap> Locked(Painting painting, SKSizeI pixels, float scale) {
        using System.Drawing.Bitmap bitmap = new(pixels.Width, pixels.Height, PixelFormat.Format32bppPArgb);
        BitmapData rows = bitmap.LockBits(new System.Drawing.Rectangle(System.Drawing.Point.Empty, new System.Drawing.Size(pixels.Width, pixels.Height)), ImageLockMode.WriteOnly, PixelFormat.Format32bppPArgb);
        SKImageInfo info = new(pixels.Width, pixels.Height, SKColorType.Bgra8888, SKAlphaType.Premul);
        using SKSurface? surface = SKSurface.Create(info, rows.Scan0, rows.Stride);
        using Painter painter = new(new PaintDevice.Raster(), info, new SKSurfaceProperties(SKPixelGeometry.Unknown));
        Fin<Unit> drawn = Optional(surface).ToFin(Fault.Of(RhinoReason.Missing, info)).Map(static owned => owned.Canvas)
            .Bind(canvas => IO.lift(() => canvas.Scale(scale)).Bind(_ => painter.Draw(canvas, painting, [])).RunSafe());
        bitmap.UnlockBits(rows);
        return drawn.Map(_ => new DisplayBitmap(bitmap));
    }

    private static SKSizeI Pixels(SKSize size, float scale) => new((int)MathF.Ceiling(size.Width * scale), (int)MathF.Ceiling(size.Height * scale));

    private static float Client(float scale)
        => OperatingSystem.IsWindows() switch {
            true => scale,
            false => 1f,
        };

    // --- [POINTER]

    private Option<SKPoint> Placed(Key pane, MouseState mouse)
        => from held in _held.Value.Find(pane)
           from target in held.Target
           let per = Client(mouse.DpiScale)
           let origin = mouse.View.ActiveViewport.WorldToClient(target)
           select new SKPoint((float)((mouse.Location.X - origin.X) / per) - held.Frame.Left, (float)((mouse.Location.Y - origin.Y) / per) - held.Frame.Top);

    private bool Over(Key pane, MouseState mouse)
        => (from at in Placed(pane, mouse)
            from held in _held.Value.Find(pane)
            select held.Touches.Exists(shape => shape.Holds(at))).IfNone(noneValue: false);

    private Unit Pointed(Key pane, MouseState mouse, EditPhase phase, int clicks)
        => Received(pane, Placed(pane, mouse).Map(at => mouse.Button switch {
            MouseButton.None => (InputEvent)new InputEvent.Hover(Some(at)),
            var button => new InputEvent.Pointer(phase, new PointerSample(at), button switch {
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
            from removed in IO.lift(() => doc.ViewUserInterface.RemoveByGroupId(_group))
            from released in IO.lift(() => toSeq(held.Values).Iter(static item => item.Bitmap.Iter(static bitmap => bitmap.Dispose())))
            from cleared in _held.SwapIO(static _ => [])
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
