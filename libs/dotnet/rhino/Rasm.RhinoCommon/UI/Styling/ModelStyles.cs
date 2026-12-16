using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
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
            .Tinted(new ColorBinding.Set(tag.Accent))
            .Combine(new WidgetStyleSheet(toHashMap(Seq(WidgetRole.Readout, WidgetRole.Tooltip, WidgetRole.TickLabel).Map(role => ((role, Option<uint>.None), lettered)))));
    }

    public static IO<Primitive> Picture(SolvedTheme theme, Shaping shaping, View view, SKSize size, Option<float> scale = default, Option<ScalarPoint> at = default)
        => (from density in scale.Match(Some: IO.pure, None: static () => IO.lift(static () => Eto.Forms.Screen.PrimaryScreen.LogicalPixelSize).OnMainThread)
            from valid in IO.lift(Fault.Unless(density > 0f && float.IsFinite(density) && size.Width > 0f && size.Height > 0f
                && float.IsFinite(size.Width) && float.IsFinite(size.Height), RhinoReason.OutOfRange, (size, density)))
            let stage = new Stage(SKRect.Create(size), density)
            let content = new PaneContent(s_picture, new Place.Floating(UnitPoint.Center), Tier.Tag, view)
            from shown in IO.lift(() => Mount.Over(stage, theme, shaping).Show([content], NodaTime.Duration.Zero))
            from pane in IO.lift(shown.Next.Panes.Head.ToFin(Fault.Of(UIReason.Unfit, size)))
            from image in use(Capture.Image(new SKImageInfo(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul))
                .Run(new Composition(size, (pane.Painting, pane.Frame, pane.Opacity)), density))
            from pixels in IO.lift(() => Pixels(image))
            select (Primitive)new Primitive.Image(pixels, at.IfNone(ScalarPoint.Origin), size.Width, size.Height)).Bracket();

    private static unsafe Fin<DisplayImage.Pixels> Pixels(SKImage image) {
        DisplayPixelFormat format = image.ColorType == SKColorType.RgbaF16 ? DisplayPixelFormat.Rgba16f : DisplayPixelFormat.Rgba8;
        SKImageInfo info = image.Info.WithColorType(format.Layout).WithAlphaType(SKAlphaType.Unpremul);
        byte[] pixels = GC.AllocateUninitializedArray<byte>(checked((int)info.BytesSize64));
        fixed (byte* start = pixels)
            return Fault.Unless(image.ReadPixels(info, (nint)start, info.RowBytes), RhinoReason.Declined, info)
                .Map(_ => new DisplayImage.Pixels(pixels, new System.Drawing.Size(info.Width, info.Height)) { Format = format });
    }
}
