using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.Skia;
using Rasm.Skia.Styling;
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
            .Tinted(tag.Accent)
            .Combine(new WidgetStyleSheet(toHashMap(Seq(WidgetRole.Readout, WidgetRole.Tooltip, WidgetRole.TickLabel).Map(role => ((role, Option<uint>.None), lettered)))));
    }

    public static IO<DisplayImage.Pixels> Picture(SolvedTheme theme, View view, SKSize size, Option<float> scale = default, Option<SKPath> clip = default)
        => (from density in scale.Match(Some: IO.pure, None: static () => RhinoAppearance.Scale())
            from still in IO.lift(view.Renderer(theme, size, Tier.Tag))
            from image in use(still.Image(scale: density, clip: clip))
            from pixels in IO.lift(() => DisplayImage.Pixels.Of(image))
            select pixels).Bracket();
}
