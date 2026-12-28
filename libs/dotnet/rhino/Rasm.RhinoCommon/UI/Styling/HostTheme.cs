using Eto.Drawing;
using Eto.Forms;
using Rasm.Editing.Quantities;
using Rasm.Eto.Styling;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Skia.Hosting;
using Rasm.Skia.Styling;
using Rasm.Typography;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Runtime;
using Rhino.UI;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Styling;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record HostFont(Rhino.UI.Fonts.Style Style, Rhino.UI.Fonts.Size Size) {
    public IO<System.Drawing.Font> Read => IO.lift(() => Rhino.UI.Fonts.GetUiFont(Style, Size)).OnMainThread;

    public IO<Font> UiFont
        => IO.lift(() => Optional(Application.Instance)
            .ToFin(Fault.Of(RhinoReason.Unavailable, this))
            .Map(_ => EtoFonts.GetUiFont(Style, Size))).OnMainThread;

    public IO<TextFace> Face => Metrics.Map(static metrics => metrics.Face);

    internal IO<(TextFace Face, float Size)> Metrics
        => IO.lift(() => !OperatingSystem.IsMacOS() && Application.Instance is not null)
            .Bind(eto => eto
                ? UiFont.Map(static font => (EtoAppearance.Face(font), font.Size))
                : Read.Map(static font => (new TextFace {
                    Family = font.Name,
                    Weight = font.Bold ? SKFontStyleWeight.Bold : SKFontStyleWeight.Normal,
                    Italic = font.Italic,
                }, font.SizeInPoints))).OnMainThread;
}

public sealed record AppearanceInputs(
    Skia.Styling.ColorScheme ColorScheme,
    TextFace Face,
    float TextSize,
    float Scale,
    bool DarkMode,
    Option<Skin> Skin,
    QuantityFormat Format) {
    public HostAppearance ToHostAppearance(FontCollection fonts, Option<HostAppearance> platform = default)
        => platform.Match(
            Some: host => host with {
                ColorScheme = host.ColorScheme with {
                    Ground = ColorScheme.Ground,
                    Ink = ColorScheme.Ink,
                },
                Face = OperatingSystem.IsMacOS() ? host.Face : host.Face.Combine(Face),
                TextSize = OperatingSystem.IsMacOS() ? host.TextSize : TextSize,
                Format = Format,
            },
            None: () => new HostAppearance(
                ColorScheme,
                Face,
                TextSize,
                float.Max(20f, MathF.Ceiling(TextSize * 1.9f)),
                Rounding.Standard.Share,
                NodaTime.Duration.FromSeconds(1d / 30d),
                Format,
                fonts));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HostTheme {
    private static readonly HostFont s_normalFont = new(Rhino.UI.Fonts.Style.Regular, Rhino.UI.Fonts.Size.Normal);

    // --- [READS]

    public static IO<AppearanceInputs> Inputs(Option<Control> owner = default, Option<RhinoDoc> doc = default)
        => (from scale in RhinoAppearance.Scale(owner, doc)
            from metrics in s_normalFont.Metrics
            from snapshot in IO.lift(() => new AppearanceInputs(
                new(RhinoTheme.ToUnicolour(AppearanceSettings.GetPaintColor(PaintColor.PanelBackground)),
                    RhinoTheme.ToUnicolour(AppearanceSettings.GetPaintColor(PaintColor.TextEnabled)),
                    RhinoTheme.ToUnicolour(AppearanceSettings.GetPaintColor(PaintColor.ActiveCaption))),
                metrics.Face, metrics.Size, scale, HostUtils.RunningInDarkMode, Optional(Skin.ActiveSkin),
                doc.Map(static held => RhinoQuantities.Of(held)).IfNone(static () => new QuantityFormat(LocalText.Culture))))
            select snapshot).OnMainThread;

    public static IO<HostAppearance> Read(FontCollection fonts, Option<RhinoDoc> doc = default) => Inputs(None, doc).Map(inputs => inputs.ToHostAppearance(fonts));

    public static IO<HostAppearance> Over(HostAppearance platform, Option<RhinoDoc> doc = default)
        => Inputs(None, doc).Map(inputs => inputs.ToHostAppearance(platform.Fonts, Some(platform)));

    public static IO<SolvedTheme> Solved(FontCollection fonts, Option<RhinoDoc> doc = default)
        => Read(fonts, doc).Bind(static host => IO.lift(Skia.Styling.Theme.Of(host).Solved(host)));

    public static IO<Option<SolvedTheme>> Solved(RhinoDoc doc, FontCollection fonts)
        => IO.lift(() => Application.Instance is null ? None : Optional(RhinoEtoApp.MainWindowForDocument(doc)))
            .Bind(window => window.Traverse(main =>
                from platform in EtoAppearance.Read(main, fonts)
                from inputs in Inputs(Some<Control>(main), Some(doc))
                let host = inputs.ToHostAppearance(fonts, Some(platform))
                from solved in IO.lift(Skia.Styling.Theme.Of(host).Solved(host))
                select solved).As())
            .OnMainThread;

    // --- [CHANGES]

    public static IO<Unit> Applied(Option<Control> owner, IO<Unit> apply)
        => RhinoAppearance.Applied(owner, apply, RhinoAppearance.Changed + owner.Map(Preferred).IfNone(static () => HostEvent.Empty<Unit>()));

    private static HostEvent<Unit> Preferred(Control control)
        => new(nameof(EtoAppearance), deliver => Scopes.Acquired(EtoAppearance.Watch(control, IO.lift(() => deliver(unit)))).Map(static _ => unit));
}
