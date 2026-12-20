using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Rasm.Presentation;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Mounting;
using Rasm.Presentation.Rendering;
using Rasm.Presentation.Styling;
using Rasm.Presentation.Typography;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Styling;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ModelStyles {
    public static WidgetStyleSheet Of(SolvedTheme theme) {
        PaneColors tag = theme.Over(Tier.Tag, None);
        SolvedType label = theme.Typed(TypeRole.Label);
        WidgetStyle lettered = new() {
            Ink = Some<WidgetPaint>(tag.Inked(Ink.Strong)),
            Fill = Some<WidgetPaint>(tag.Ground),
            Halo = Some<WidgetPaint>(tag.Ground),
            HaloWidth = Some((double)theme.Stem),
            Face = label.Face.Family,
            FontSize = Some<Scalar>(label.Size),
        };
        return WidgetStyleSheet.Empty
            .Tinted(new ColorBinding.Set(tag.Accent))
            .Combine(new WidgetStyleSheet(toHashMap(Seq(WidgetRole.Readout, WidgetRole.Tooltip, WidgetRole.TickLabel).Map(role => ((role, Option<uint>.None), lettered)))));
    }

    public static IO<DisplayImage.Pixels> Picture(SolvedTheme theme, Shaping shaping, View view, SKSize size, Option<float> scale = default, Option<SKPath> clip = default)
        => (from density in scale.Match(Some: IO.pure, None: static () => IO.lift(static () => Eto.Forms.Screen.PrimaryScreen.LogicalPixelSize).OnMainThread)
            from valid in IO.lift(Fault.Unless(density is > 0f and < float.PositiveInfinity
                && size is { Width: > 0f and < float.PositiveInfinity, Height: > 0f and < float.PositiveInfinity }, RhinoReason.OutOfRange, (size, density)))
            let painting = Mount.Over(new Stage(SKRect.Create(size), density), theme, shaping).Painted(new Key.Named(nameof(Picture)), view, NodaTime.Duration.Zero)
            from image in use(new Composition(size, (painting, SKRect.Create(size), 1f)).Image(new SKImageInfo(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul), density, clip))
            from pixels in IO.lift(() => DisplayImage.Pixels.Of(image))
            select pixels).Bracket();
}
