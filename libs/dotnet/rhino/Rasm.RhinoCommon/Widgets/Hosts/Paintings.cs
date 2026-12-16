using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Paintings {
    private static readonly Key s_pane = new Key.Named(nameof(Primitive.Painting));
    private static readonly ConditionalWeakTable<Rasm.UI.View, Atom<Option<(SolvedTheme Theme, SKSize Size, DisplayImage Image, Mount Mount)>>> s_painted = [];

    internal static IO<Widget> Mounted(Widget widget, Option<SolvedTheme> theme, Option<SessionView> session)
        => widget.Parts.Exists(static part => part.Primitives.Exists(static primitive => primitive is Primitive.Painting))
            ? widget.Parts.Traverse(part => Placed(part, theme, session.Map(static view => view.Stage.Scale).IfNone(1f))).As()
                .Map(parts => widget with { Parts = parts.Bind(static row => row).Strict() })
            : IO.pure(widget);

    private static IO<Seq<WidgetPart>> Placed(WidgetPart part, Option<SolvedTheme> theme, float scale) {
        Seq<Primitive.Painting> views = part.Primitives.Choose(static primitive => Optional(primitive as Primitive.Painting));
        Seq<Primitive> kept = part.Primitives.Filter(static primitive => primitive is not Primitive.Painting);
        return views.IsEmpty ? IO.pure(Seq(part))
            : views.Traverse(view => theme.Traverse(solved => Painted(part, view, solved, scale)).As()).As()
                .Map(parts => (kept.IsEmpty ? Seq<WidgetPart>() : Seq(part with { Primitives = kept })) + parts.Somes()
                    .Map((painting, index) => painting with { Identity = kept.IsEmpty && index == 0 ? part.Identity : new object() }));
    }

    private static IO<WidgetPart> Painted(WidgetPart part, Primitive.Painting painting, SolvedTheme theme, float scale) {
        float width = (float)painting.Width.Value(ScalarScope.Still);
        var cached = s_painted.GetValue(painting.View, static _ => Atom(Option<(SolvedTheme Theme, SKSize Size, DisplayImage Image, Mount Mount)>.None));
        return cached.Value.Filter(row => ReferenceEquals(row.Theme, theme) && row.Size.Width == width && row.Mount.Stage.Scale == scale)
            .Match(Some: row => IO.pure(Shown(row.Size, row.Image, row.Mount)), None: () => Drawn().Bracket());

        WidgetPart Shown(SKSize size, DisplayImage image, Mount mount) => part with {
            Primitives = [new Primitive.Image(image, painting.At, painting.Width, painting.Width * (size.Height / size.Width))],
            Input = new PartInput.Press(new StateEdit((_, point) => Pressed(mount, new SKPoint((float)point.X * size.Width, (float)point.Y * size.Height)))),
        };

        Stage StageAt(float height) {
            SKRect area = SKRect.Create(width, height);
            return new Stage(area, scale) { Panel = Some((UnitPoint.Start, area)) };
        }

        IO<WidgetPart> Drawn()
            => from valid in IO.lift(Fault.Unless(width > 0f && float.IsFinite(width), RhinoReason.OutOfRange, width))
               from opened in IO.lift(Mount.Over(StageAt(width), theme, theme.Host.Shaping)
                   .Show([new PaneContent(s_pane, new Place.Panel(), Tier.Body, painting.View) { Width = Sizing.Fill }], NodaTime.Duration.Zero))
               let height = opened.Next.Preferred(s_pane, new SKSize(width, 0f)).Map(static size => size.Height).Filter(static high => high > 0f).IfNone(width)
               let mounted = opened.Next.Measured(StageAt(height), theme, NodaTime.Duration.Zero)
               from pane in IO.lift(mounted.Next.Panes.Head.ToFin(Fault.Of(RhinoReason.Missing, painting.View)))
               let size = pane.Frame.Size
               from texture in use(Capture.Image(new SKImageInfo(0, 0, SKColorType.Bgra8888, SKAlphaType.Premul))
                   .Run(new Composition(size, (pane.Painting, SKRect.Create(size), pane.Opacity)), scale))
               from bitmap in use(() => new SKBitmap(new SKImageInfo(texture.Width, texture.Height, SKColorType.Bgra8888, SKAlphaType.Unpremul)))
               from read in IO.lift(Fault.Unless(texture.ReadPixels(bitmap.Info, bitmap.GetPixels(), bitmap.RowBytes, 0, 0), RhinoReason.Declined, painting.View))
               let image = new DisplayImage.Pixels(bitmap.Bytes, new System.Drawing.Size(bitmap.Width, bitmap.Height)) { RowBytes = bitmap.RowBytes }
               from saved in cached.SwapIO(_ => Some((theme, size, (DisplayImage)image, mounted.Next)))
               select Shown(size, image, mounted.Next);
    }

    private static IO<Unit> Pressed(Mount mount, SKPoint point) {
        InputEvent.Pointer At(EditPhase phase) => new(phase, point, PointerButton.Primary, 1);
        var begun = mount.Receive(s_pane, At(EditPhase.Begin), NodaTime.Duration.Zero);
        var ended = begun.Next.Receive(s_pane, At(EditPhase.Commit), NodaTime.Duration.Zero);
        return begun.Output.Combine(ended.Output).Effects.Fold(unitIO, static (prior, next) => prior >> next);
    }
}
