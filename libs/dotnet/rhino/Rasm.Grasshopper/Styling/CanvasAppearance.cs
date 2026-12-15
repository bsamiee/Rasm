using Eto.Drawing;
using Grasshopper2;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Skinning;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.UI.Hosting;
using Rasm.UI.Typography;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Grasshopper.Styling;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CanvasAppearance {

    // --- [APPEARANCE]

    public static HostAppearance Of(HostAppearance platform, Skin skin)
        => platform with {
            Palette = platform.Palette with {
                Ground = Tone(skin.Shades[ShadeKind.Normal].Slab),
                Ink = Tone(skin.Shades[ShadeKind.Normal].Text),
                Accent = Tone(skin.Shades[ShadeKind.NormalSelected].Apex),
            },
            Face = Faced(skin.Shape.FontWord),
            TextSize = skin.Shape.FontWord.Size,
            CodeFace = Faced(skin.Shape.FontCode),
            ControlHeight = StandardLayout.ParameterMinHeight,
            CornerShare = skin.Shape.Corners.Largest / StandardLayout.ParameterMinHeight,
            Choices = Settings.Animations.Value switch {
                true => platform.Choices,
                false => platform.Choices.TryAdd(DisplayChoice.LessMotion),
            },
        };

    public static IO<HostAppearance> Over(HostAppearance platform, Canvas canvas) => IO.lift(() => Of(platform, canvas.Skin));

    public static HostEvent<Unit> Changed { get; } = GrasshopperTheme.Changed.Signal;

    // --- [GROUND]

    public static Option<(Unicolour Darkest, Unicolour Lightest)> Beneath(Skin skin)
        => toSeq(Seq(skin.Canvas.Background, skin.Canvas.Foreground).Map(Tone).OrderBy(static shade => shade.RelativeLuminance)) switch {
            [var darkest, .., var lightest] => Some((darkest, lightest)),
            _ => None,
        };

    // --- [CONVERSIONS]

    internal static Unicolour Tone(Color color) => new(ColourSpace.Rgb, color.R, color.G, color.B, color.A);

    private static TextFace Faced(Font font)
        => new() {
            Family = font.FamilyName,
            Weight = font.Bold switch {
                true => SKFontStyleWeight.Bold,
                false => SKFontStyleWeight.Normal,
            },
            Italic = font.Italic,
        };
}
