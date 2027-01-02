using Eto.Forms;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Panels;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.Skia;
using Rasm.Skia.Styling;
using Rasm.Typography;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.UI;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Styling;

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
            Face = label.TextStyle.Family,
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

public static class HostTheme {

    // --- [READS]

    public static IO<(TextStyle Style, float Size)> Font(Fonts.Style style = Fonts.Style.Regular, Fonts.Size size = Fonts.Size.Normal)
        => IO.lift(() => Fonts.GetUiFont(style, size)).OnMainThread.Map(static font => (new TextStyle {
            Family = font.Name,
            Weight = (int)(font.Bold ? SKFontStyleWeight.Bold : SKFontStyleWeight.Normal),
            Slant = font.Italic ? SKFontStyleSlant.Italic : SKFontStyleSlant.Upright,
        }, font.SizeInPoints));

    public static IO<HostAppearance> Read(FontCatalog fonts, Option<RhinoDoc> doc = default)
        => Font()
            .Map(font => new HostAppearance(
                new(RhinoTheme.ToUnicolour(AppearanceSettings.GetPaintColor(PaintColor.PanelBackground)),
                    RhinoTheme.ToUnicolour(AppearanceSettings.GetPaintColor(PaintColor.TextEnabled)),
                    RhinoTheme.ToUnicolour(AppearanceSettings.GetPaintColor(PaintColor.ActiveCaption))),
                font.Style, fonts) {
                TextSize = font.Size,
                Format = doc.Map(static held => RhinoQuantities.Of(held)).IfNone(static () => new QuantityFormat(LocalText.Culture)),
                Choices = DisplayChoice.Current,
            }).Map(static host => Application.Instance is null ? host : host with { ControlHeight = EtoAppearance.ControlHeight }).OnMainThread;

    public static IO<HostAppearance> Over(HostAppearance platform, Option<RhinoDoc> doc = default)
        => Read(platform.Fonts, doc).Map(rhino => platform with {
            ColorScheme = platform.ColorScheme with { Ground = rhino.ColorScheme.Ground, Ink = rhino.ColorScheme.Ink },
            TextStyle = OperatingSystem.IsMacOS() ? platform.TextStyle : platform.TextStyle.Combine(rhino.TextStyle),
            TextSize = OperatingSystem.IsMacOS() ? platform.TextSize : rhino.TextSize,
            Format = rhino.Format,
        });

    public static IO<SolvedTheme> Solved(FontCatalog fonts, Option<RhinoDoc> doc = default)
        => Read(fonts, doc).Bind(static host => IO.lift(host.Solved()));

    public static IO<Option<SolvedTheme>> SolvedInWindow(FontCatalog fonts, RhinoDoc doc)
        => IO.lift(() => Application.Instance is null ? None : Optional(RhinoEtoApp.MainWindowForDocument(doc)))
            .Bind(window => window.Traverse(_ => Solved(fonts, Some(doc))).As())
            .OnMainThread;

    // --- [CHANGES]

    public static IO<Unit> Applied(Option<Control> owner, IO<Unit> apply)
        => RhinoAppearance.Applied(owner, apply, RhinoAppearance.Changed + HostEvent.Of(
            static handler => DisplayChoice.Changed += handler, static handler => DisplayChoice.Changed -= handler));
}
