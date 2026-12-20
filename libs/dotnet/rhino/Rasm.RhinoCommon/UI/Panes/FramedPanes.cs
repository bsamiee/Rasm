using System.Drawing.Imaging;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia.Editing;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Rendering;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.UI;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Panes;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class FramedPanes(RhinoDoc doc, Func<RhinoView, bool> viewports, Func<HostSignal, IO<bool>> sent,
    Func<Key, Option<(Point3d World, SKPoint Screen)>> target, EnvIO scope) {

    // --- [STATE]

    private readonly Guid _group = Guid.NewGuid();
    private readonly Ref<HashMap<Key, Owned<Tag>>> _tags = Ref(HashMap<Key, Owned<Tag>>());

    // --- [CHANGES]

    internal IO<Unit> Apply(Seq<PaneChange> changes)
        => changes.IsEmpty ? unitIO : (changes.IterM(Apply)
            >> when(changes.Exists(static change => change is PaneChange.Moved or PaneChange.Painted or PaneChange.Closed),
                IO.lift(() => toSeq(doc.Views.GetViewList(ViewTypeFilter.All)).Filter(viewports).Iter(static view => view.RedrawOverlays()))).As()).OnMainThread.Scoped(scope);

    private IO<Unit> Apply(PaneChange change)
        => change switch {
            PaneChange.Opened { Pane: var pane } => Scopes.Replace(_tags, pane,
                IO.env.Bind(owner => Scopes.Acquired(IO.lift(() => {
                    Tag tag = new(pane, viewports, sent, owner);
                    return Fault.Unless(doc.ViewUserInterface.Add(tag, _group), RhinoReason.Declined, pane).Map(_ => tag);
                }), tag => IO.lift(() => doc.ViewUserInterface.Remove(tag)).Map(unit).OnMainThread))).Map(unit),
            PaneChange.Moved moved => Kept(moved.Pane, held => {
                Option<(Point3d World, SKPoint Screen)> placed = moved.Region.Bind(target);
                return held with {
                    Frame = SKRect.Create(moved.Frame.Location - placed.Map(static point => point.Screen).IfNone(SKPoint.Empty), moved.Frame.Size),
                    Target = placed.Map(static point => point.World),
                    Clip = SKRect.Create(moved.Clip.Location - moved.Frame.Location, moved.Clip.Size),
                    Opacity = moved.Opacity,
                };
            }),
            PaneChange.Painted paint => Kept(paint.Pane, held => held with { Painting = paint.Painting }),
            PaneChange.Touchable hit => Kept(hit.Pane, held => held with { Touches = hit.Shapes }),
            PaneChange.Closed closed => Scopes.Clear(_tags, closed.Pane),
            PaneChange.Backed or PaneChange.Placed or PaneChange.Spoken or PaneChange.Pointing or PaneChange.Entering or PaneChange.Focused or PaneChange.Lifted
                or PaneChange.Copied or PaneChange.Pasting or PaneChange.Browsing => unitIO,
        };

    private IO<Unit> Kept(Key key, Func<Held, Held> update)
        => IO.lift(() => _tags.Value.Find(key)).Bind(tag => tag.Traverse(held => held.Value.Change(update)).As()).Map(unit);

    // --- [DRAWING]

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

    private static float Client(float scale) => OperatingSystem.IsWindows() ? scale : 1f;

    // --- [HOST_OBJECTS]

    private sealed record Held {
        internal Option<Point3d> Target { get; init; }
        internal SKRect Frame { get; init; }
        internal SKRect Clip { get; init; }
        internal float Opacity { get; init; }
        internal Seq<TouchShape> Touches { get; init; }
        internal Option<Painting> Painting { get; init; }
    }

    private sealed class Tag(Key key, Func<RhinoView, bool> viewports, Func<HostSignal, IO<bool>> sent, EnvIO scope)
        : UserInterfaceControl(System.Drawing.Point.Empty, System.Drawing.Size.Empty) {
        private readonly Ref<Option<Owned<(float Scale, DisplayBitmap Image)>>> _bitmap = Ref(Option<Owned<(float, DisplayBitmap)>>.None);
        private Held _current = new();

        internal IO<Unit> Change(Func<Held, Held> update) {
            Held prior = _current;
            Held next = update(prior);
            _current = next;
            return prior.Frame.Size == next.Frame.Size && prior.Clip == next.Clip && prior.Opacity.Equals(next.Opacity) && ReferenceEquals(prior.Painting.ValueUnsafe(), next.Painting.ValueUnsafe())
                ? unitIO : Scopes.Clear(_bitmap);
        }

        protected override void OnDraw(DrawEventArgs args)
            => ignore(Session.Run((
                from target in _current.Target
                from painting in _current.Painting
                from viewport in Optional(args.Viewport)
                where _current.Opacity > 0f && !_current.Frame.IsEmpty && Optional(viewport.ParentView).Exists(viewports)
                select Shown(_current, target, painting, viewport, args.Display)).IfNone(unitIO).Scoped(scope)));

        private IO<Unit> Shown(Held held, Point3d target, Painting painting, RhinoViewport viewport, DisplayPipeline display) {
            float scale = display.DpiScale;
            float per = Client(scale);
            Point2d origin = viewport.WorldToClient(target);
            return _bitmap.Value.Map(static cached => cached.Value).Filter(cached => cached.Scale.Equals(scale)).Match(
                Some: IO.pure,
                None: () => Scopes.Replace(_bitmap, use(Rastered(painting, held.Frame.Size, held.Clip, held.Opacity, scale)).Map(bitmap => (Scale: scale, Image: bitmap))))
                .Bind(cached => IO.lift(() => display.DrawBitmap(cached.Image,
                    (int)double.Round(origin.X + held.Frame.Left * per, MidpointRounding.ToEven),
                    (int)double.Round(origin.Y + held.Frame.Top * per, MidpointRounding.ToEven),
                    (int)MathF.Ceiling(held.Frame.Width * per),
                    (int)MathF.Ceiling(held.Frame.Height * per))));
        }

        private Option<(Held Item, SKPoint At)> Placed(MouseState mouse)
            => from view in Optional(mouse.View)
               let held = _current
               where held.Opacity > 0f && viewports(view)
               from target in held.Target
               let per = Client(mouse.DpiScale)
               let origin = view.ActiveViewport.WorldToClient(target)
               select (held, new SKPoint((float)((mouse.Location.X - origin.X) / per) - held.Frame.Left, (float)((mouse.Location.Y - origin.Y) / per) - held.Frame.Top));

        protected override bool IsMouseOver(MouseState mouse) => Placed(mouse).Exists(hit => hit.Item.Clip.Contains(hit.At.X, hit.At.Y) && hit.Item.Touches.Exists(shape => shape.Holds(hit.At)));

        private Unit Pointed(MouseState mouse, EditPhase phase, int clicks)
            => Received(Placed(mouse).Map<InputEvent>(hit => mouse.Button switch {
                MouseButton.None => new InputEvent.Hover(Some(hit.At)),
                var button => new InputEvent.Pointer(phase, hit.At, button switch {
                    MouseButton.Right => PointerButton.Secondary,
                    MouseButton.Middle => PointerButton.Auxiliary,
                    _ => PointerButton.Primary,
                }, clicks),
            }));

        private Unit Received(Option<InputEvent> input) => ignore(Session.Run(input.Traverse(held => sent(new HostSignal.Received(key, held))).As().Scoped(scope)));

        protected override void OnMouseEnter(MouseState mouse) => Pointed(mouse, EditPhase.Step, 0);

        protected override void OnMouseMove(MouseState mouse) => Pointed(mouse, EditPhase.Step, 0);

        protected override void OnMouseDown(MouseState mouse) => Pointed(mouse, EditPhase.Begin, 1);

        protected override void OnMouseUp(MouseState mouse) => Pointed(mouse, EditPhase.Commit, 1);

        protected override void OnMouseDoubleClick(MouseState mouse) => Pointed(mouse, EditPhase.Begin, 2);

        protected override void OnMouseLeave(MouseState mouse) => Received(Some<InputEvent>(new InputEvent.Hover(None)));
    }
}
