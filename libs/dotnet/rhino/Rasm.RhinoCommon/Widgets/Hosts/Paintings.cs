using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.Traversals;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Paintings {
    private static readonly Key s_pane = new Key.Named(nameof(Primitive.Painting));
    private sealed record Raster(SolvedTheme Theme, float Width, float Scale, SKSize Size, DisplayImage.Pixels Image, Mount Mount) {
        internal PartInput Input { get; } = new PartInput.Press(new StateEdit((_, at) => Pressed(Mount, new SKPoint((float)at.X * Size.Width, (float)at.Y * Size.Height))));
    }

    private static readonly ConditionalWeakTable<Rasm.Skia.View, Atom<Option<Raster>>> s_painted = [];

    internal static IO<Widget> Mounted(Widget widget, Option<SolvedTheme> theme, Option<SessionView> session)
        => widget.Parts.Exists(static part => part.Primitives.Exists(static primitive => primitive is Primitive.Painting))
            ? widget.Parts.MapM(part => Placed(part, theme, session.Map(static view => view.Stage.Scale).IfNone(1f)))
                .Map(parts => widget with { Parts = parts.Bind(static row => row).Strict() })
            : IO.pure(widget);

    private static IO<Seq<WidgetPart>> Placed(WidgetPart part, Option<SolvedTheme> theme, float scale) {
        (Seq<Primitive> views, Seq<Primitive> kept) = part.Primitives.Partition(static primitive => primitive is Primitive.Painting);
        return views.IsEmpty ? IO.pure(Seq(part))
            : from painted in theme.Traverse(solved => toSeq(views.OfType<Primitive.Painting>()).MapM(image => Painted(image, solved, scale).Map(raster => part with {
                Primitives = [new Primitive.Image(raster.Image, image.At, image.Width, image.Width * (raster.Size.Height / raster.Size.Width))],
                Input = raster.Input,
            }))).As()
              select (kept.IsEmpty ? [] : Seq(part with { Primitives = kept })) + painted.IfNone([])
                  .Map((painting, index) => painting with { Identity = kept.IsEmpty && index is 0 ? part.Identity : new object() });
    }

    private static IO<Raster> Painted(Primitive.Painting painting, SolvedTheme theme, float scale) {
        float width = (float)painting.Width.Value(ScalarScope.Still);
        Atom<Option<Raster>> cached = s_painted.GetValue(painting.View, static _ => Atom(Option<Raster>.None));
        return cached.Value.Filter(row => ReferenceEquals(row.Theme, theme) && row.Width == width && row.Scale == scale)
            .Match(Some: IO.pure, None: () => Drawn().Bracket());

        Stage StageAt(float height) {
            SKRect area = SKRect.Create(width, height);
            return new Stage(area, scale) { Panel = Some((UnitPoint.Start, area)) };
        }

        IO<Raster> Drawn()
            => from valid in IO.lift(Fault.Unless(width > 0f && float.IsFinite(width), RhinoReason.OutOfRange, width))
               from opened in IO.lift(Mount.Over(StageAt(width), theme, theme.Host.Shaping)
                   .Show([new PaneContent(s_pane, new Place.Panel(), Tier.Body, painting.View) { Width = Sizing.Fill }], NodaTime.Duration.Zero))
               let height = opened.Next.Preferred(s_pane, new SKSize(width, 0f)).Map(static size => size.Height).Filter(static high => high > 0f).IfNone(width)
               let mounted = opened.Next.Measured(StageAt(height), theme, NodaTime.Duration.Zero)
               from pane in IO.lift(mounted.Next.Panes.Head.ToFin(Fault.Of(RhinoReason.Missing, painting.View)))
               let size = pane.Frame.Size
               from texture in use(new Composition(size, (pane.Painting, SKRect.Create(size), pane.Opacity))
                   .Image(new SKImageInfo(0, 0, SKColorType.Bgra8888, SKAlphaType.Premul), scale))
               from image in IO.lift(() => DisplayImage.Pixels.Of(texture))
               let raster = new Raster(theme, width, scale, size, image, mounted.Next)
               from saved in cached.SwapIO(_ => Some(raster))
               select raster;
    }

    private static IO<Unit> Pressed(Mount mount, SKPoint point) {
        InputEvent.Pointer At(EditPhase phase) => new(phase, point, PointerButton.Primary, 1);
        (Mount pressed, Dispatch begun) = mount.Receive(s_pane, At(EditPhase.Begin), NodaTime.Duration.Zero);
        (_, Dispatch ended) = pressed.Receive(s_pane, At(EditPhase.Commit), NodaTime.Duration.Zero);
        return begun.Combine(ended).Effects.Fold(unitIO, static (prior, next) => prior >> next);
    }
}
