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

internal sealed class FramedPanes(RhinoDoc doc, Func<RhinoView, bool> viewports, Func<HostSignal, IO<bool>> sent) : IDisposable {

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

    internal IO<Unit> Apply(Seq<PaneChange> changes, ViewportArea area)
        => changes.IsEmpty ? unitIO :
            from applied in changes.MapM(change => Apply(change, area))
            from redrawn in when(changes.Exists(static change => change is PaneChange.Moved or PaneChange.Painted or PaneChange.Closed),
                IO.lift(() => toSeq(doc.Views.GetViewList(ViewTypeFilter.All)).Filter(viewports).Iter(static view => view.RedrawOverlays()))).As()
            select unit;

    private IO<Unit> Apply(PaneChange change, ViewportArea area)
        => change switch {
            PaneChange.Opened { Pane: var pane } =>
                from item in IO.lift(() => new Tag(this, pane))
                from added in IO.lift(() => Fault.Unless(doc.ViewUserInterface.Add(item, _group), RhinoReason.Declined, pane))
                from kept in _held.SwapIO(held => held.AddOrUpdate(pane, new Held(item)))
                select unit,
            PaneChange.Moved moved => Kept(moved.Pane, held => {
                Option<(Point3d World, SKPoint Screen)> target = moved.Region.Bind(area.Target);
                SKRect local = SKRect.Create(moved.Clip.Location - moved.Frame.Location, moved.Clip.Size);
                return held with {
                    Frame = SKRect.Create(moved.Frame.Location - target.Map(static point => point.Screen).IfNone(SKPoint.Empty), moved.Frame.Size),
                    Target = target.Map(static point => point.World),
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
                   from made in IO.lift(() => Rastered(painting, held.Frame.Size, held.Clip, held.Opacity, scale, held.Bitmap))
                   from kept in Kept(pane, prior => prior with { Bitmap = made, Scale = scale })
                   select made)
               from drawn in IO.lift(() => args.Display.DrawBitmap(
                   bitmap,
                   (int)double.Round(origin.X + held.Frame.Left * per, MidpointRounding.ToEven),
                   (int)double.Round(origin.Y + held.Frame.Top * per, MidpointRounding.ToEven),
                   (int)MathF.Ceiling(held.Frame.Width * per),
                   (int)MathF.Ceiling(held.Frame.Height * per)))
               select unit;
    }

    internal static Fin<DisplayBitmap> Rastered(Painting painting, SKSize size, SKRect clip, float opacity, float scale, Option<DisplayBitmap> prior = default) {
        SKSizeI pixels = SKRectI.Ceiling(SKRect.Create(size.Width * scale, size.Height * scale), outwards: true).Size;
        return pixels is { Width: > 0, Height: > 0 }
            ? Try.lift<DisplayBitmap>(Fin<DisplayBitmap> () => {
                using System.Drawing.Bitmap bitmap = new(pixels.Width, pixels.Height, PixelFormat.Format32bppPArgb);
                Fin<Unit> drawn;
                BitmapData rows = bitmap.LockBits(new System.Drawing.Rectangle(System.Drawing.Point.Empty, bitmap.Size), ImageLockMode.WriteOnly, bitmap.PixelFormat);
                try {
                    SKImageInfo info = new(pixels.Width, pixels.Height, SKColorType.Bgra8888, SKAlphaType.Premul);
                    using SKSurfaceProperties properties = new(SKPixelGeometry.Unknown);
                    using SKSurface? surface = SKSurface.Create(info, rows.Scan0, rows.Stride, properties);
                    using Painter painter = new(new PaintDevice.Raster(), info, properties);
                    drawn = Optional(surface).ToFin(Fault.Of(RhinoReason.Missing, info)).Bind(owned => {
                        SKCanvas canvas = owned.Canvas;
                        canvas.Clear(SKColors.Transparent);
                        canvas.Scale(scale);
                        canvas.ClipRect(clip);
                        using SKAutoCanvasRestore restore = new(canvas);
                        using SKPaint? fade = opacity < 1f ? new SKPaint { ColorF = new SKColorF(1f, 1f, 1f, opacity) } : null;
                        Optional(fade).Iter(paint => canvas.SaveLayer(clip, paint));
                        return painter.Draw(canvas, painting, []).RunSafe();
                    });
                } finally {
                    bitmap.UnlockBits(rows);
                }
                return drawn.Map(_ => prior.Match(Some: held => {
                    held.Update(bitmap);
                    return held;
                }, None: () => new DisplayBitmap(bitmap)));
            }).Run()
            : Fault.Of(RhinoReason.OutOfRange, pixels);
    }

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
