using Eto.Forms;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Settings;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Hosting;
using Rasm.UI.Typography;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.UI;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.UI.Styling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record HostFont(Fonts.Style Style, Fonts.Size Size) {
    public IO<System.Drawing.Font> Read => IO.lift(() => Fonts.GetUiFont(Style, Size));

    public IO<TextFace> Face
        => Read.Map(static font => new TextFace {
            Family = font.FontFamily.Name,
            Weight = font.Bold switch {
                true => SKFontStyleWeight.Bold,
                false => SKFontStyleWeight.Normal,
            },
            Italic = font.Italic,
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RhinoAppearance {
    private static readonly HostFont s_text = new(Fonts.Style.Regular, Fonts.Size.Normal);

    public static HostEvent<Unit> Changed { get; } = RhinoTheme.Changed.PerTurn.Signal;

    public static IO<HostAppearance> Over(HostAppearance platform, Option<RhinoDoc> doc = default)
        => from font in s_text.Read
           from face in s_text.Face
           from palette in IO.lift(() => AppearanceSettings.UsePaintColors switch {
               true => platform.Palette with {
                   Ground = Tone(AppearanceSettings.GetPaintColor(PaintColor.PanelBackground)),
                   Ink = Tone(AppearanceSettings.GetPaintColor(PaintColor.TextEnabled)),
               },
               false => platform.Palette,
           })
           select platform with {
               Palette = palette,
               Face = face,
               TextSize = font.SizeInPoints,
               Format = doc.Map(static held => RhinoQuantities.Of(held)).IfNone(static () => new QuantityFormat(LocalText.Culture)),
           };

    public static IO<Unit> Applied(Option<Control> owner, IO<Unit> apply)
        => from applied in apply
           from changed in Changed.Within(_ => apply)
           from owned in owner.Traverse(control =>
               from themed in HostEvent.Of<EventArgs>(handler => control.ThemeChanged += handler, handler => control.ThemeChanged -= handler).Within(_ => apply)
               from window in IO.lift(() => Optional(control.ParentWindow))
               from scaled in window.Traverse(parent => HostEvent.Of<EventArgs>(handler => parent.LogicalPixelSizeChanged += handler, handler => parent.LogicalPixelSizeChanged -= handler)
                   .Within(_ => apply)).As()
               select unit).As()
           select unit;

    internal static Unicolour Tone(System.Drawing.Color color) => new(ColourSpace.Rgb255, color.R, color.G, color.B, color.A / (double)byte.MaxValue);
}
