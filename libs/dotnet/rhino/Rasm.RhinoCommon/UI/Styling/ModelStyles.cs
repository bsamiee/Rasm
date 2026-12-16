using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Styling;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ModelStyles {
    private static readonly Key s_picture = new Key.Named(nameof(Picture));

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
            .Tinted(new ColorBinding.Set(tag.Hued(new Hue(theme.Theme.Palette.Accent.Oklch.H))))
            .Combine(new WidgetStyleSheet(toHashMap(Seq(WidgetRole.Readout, WidgetRole.Tooltip, WidgetRole.TickLabel).Map(role => ((role, Option<uint>.None), lettered)))));
    }

    public static IO<Primitive> Picture(SolvedTheme theme, Shaping shaping, View view, SKSize size)
        => (from scale in IO.lift(static () => Eto.Forms.Screen.PrimaryScreen.LogicalPixelSize)
            from shown in IO.lift(() => Mount.Over(new Stage(SKRect.Create(size), scale), theme, shaping).Show([new PaneContent(s_picture, new Place.Floating(UnitPoint.Center), Tier.Tag, view)], NodaTime.Duration.Zero))
            from image in use(Capture.Image(new SKImageInfo(0, 0, SKColorType.Rgba8888, SKAlphaType.Unpremul))
                .Run(new Composition(size, shown.Next.Panes.Map(static pane => (pane.Painting, pane.Frame, pane.Opacity))), scale))
            from pixels in IO.lift(() => Optional(image.PeekPixels()).ToFin(Fault.Of(UIReason.Refused, image.Info)))
            select (Primitive)new Primitive.Image(
                new DisplayImage.Pixels(pixels.GetPixelSpan().ToArray(), new System.Drawing.Size(pixels.Width, pixels.Height)) { Format = DisplayPixelFormat.Rgba8 },
                new ScalarPoint(0d, 0d, 0d),
                size.Width,
                size.Height)).Bracket();
}
