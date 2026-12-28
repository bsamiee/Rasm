using Eto.Forms;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Skia.Hosting;
using Rasm.Skia.Styling;
using Rasm.Typography;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.UI;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Styling;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HostTheme {

    // --- [READS]

    public static IO<(TextFace Face, float Size)> Font(Rhino.UI.Fonts.Style style = Rhino.UI.Fonts.Style.Regular, Rhino.UI.Fonts.Size size = Rhino.UI.Fonts.Size.Normal)
        => IO.lift(() => Rhino.UI.Fonts.GetUiFont(style, size)).OnMainThread.Map(static font => (new TextFace {
            Family = font.Name,
            Weight = (int)(font.Bold ? SKFontStyleWeight.Bold : SKFontStyleWeight.Normal),
            Italic = font.Italic,
        }, font.SizeInPoints));

    public static IO<HostAppearance> Read(FontCollection fonts, Option<RhinoDoc> doc = default)
        => (from font in Font()
            from appearance in IO.lift(() => new HostAppearance(
                new(RhinoTheme.ToUnicolour(AppearanceSettings.GetPaintColor(PaintColor.PanelBackground)),
                    RhinoTheme.ToUnicolour(AppearanceSettings.GetPaintColor(PaintColor.TextEnabled)),
                    RhinoTheme.ToUnicolour(AppearanceSettings.GetPaintColor(PaintColor.ActiveCaption))),
                font.Face, font.Size, float.Max(20f, MathF.Ceiling(font.Size * 1.9f)), Rounding.Standard.Share, NodaTime.Duration.FromSeconds(1d / 30d),
                doc.Map(static held => RhinoQuantities.Of(held)).IfNone(static () => new QuantityFormat(LocalText.Culture)), fonts) { Choices = DisplayChoice.Current })
            select appearance).OnMainThread;

    public static IO<HostAppearance> Over(HostAppearance platform, Option<RhinoDoc> doc = default)
        => Read(platform.Fonts, doc).Map(rhino => platform with {
            ColorScheme = platform.ColorScheme with { Ground = rhino.ColorScheme.Ground, Ink = rhino.ColorScheme.Ink },
            Face = OperatingSystem.IsMacOS() ? platform.Face : platform.Face.Combine(rhino.Face),
            TextSize = OperatingSystem.IsMacOS() ? platform.TextSize : rhino.TextSize,
            Format = rhino.Format,
        });

    public static IO<SolvedTheme> Solved(FontCollection fonts, Option<RhinoDoc> doc = default)
        => Read(fonts, doc).Bind(static host => IO.lift(Skia.Styling.Theme.Of(host).Solved(host)));

    public static IO<Option<SolvedTheme>> SolvedInWindow(FontCollection fonts, RhinoDoc doc)
        => IO.lift(() => Application.Instance is null ? None : Optional(RhinoEtoApp.MainWindowForDocument(doc)))
            .Bind(window => window.Traverse(_ => Solved(fonts, Some(doc))).As())
            .OnMainThread;

    // --- [CHANGES]

    public static IO<Unit> Applied(Option<Control> owner, IO<Unit> apply)
        => RhinoAppearance.Applied(owner, apply, RhinoAppearance.Changed + HostEvent.Of(
            static handler => DisplayChoice.Changed += handler, static handler => DisplayChoice.Changed -= handler));
}
