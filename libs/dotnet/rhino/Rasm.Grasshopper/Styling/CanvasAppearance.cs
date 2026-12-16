using Eto.Drawing;
using Grasshopper2;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.UI.Skinning;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.UI.Eto.Styling;
using Rasm.UI.Hosting;
using Rasm.UI.Typography;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Grasshopper.Styling;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CanvasAppearance {

    // --- [APPEARANCE]

    public static HostAppearance Of(HostAppearance platform, Skin skin) {
        var normal = skin.Shades[ShadeKind.Normal];
        Font word = skin.Shape.FontWord;
        var height = StandardLayout.ParameterMinHeight;
        return platform with {
            Palette = platform.Palette with {
                Ground = EtoAppearance.Tone(normal.Slab),
                Ink = EtoAppearance.Tone(normal.Text),
                Accent = EtoAppearance.Tone(skin.Shades[ShadeKind.NormalSelected].Apex),
            },
            Face = Faced(word),
            TextSize = word.Size,
            CodeFace = Faced(skin.Shape.FontCode),
            ControlHeight = height,
            CornerShare = skin.Shape.Corners.Largest / height,
            Choices = Settings.Animations.Value ? platform.Choices : platform.Choices.TryAdd(DisplayChoice.LessMotion),
        };

        static TextFace Faced(Font font)
            => new() {
                Family = font.FamilyName,
                Weight = font.Bold ? SKFontStyleWeight.Bold : SKFontStyleWeight.Normal,
                Italic = font.Italic,
            };
    }

    public static HostEvent<Unit> Changed { get; } = GrasshopperTheme.Changed.Signal;

    public static (Unicolour Darkest, Unicolour Lightest) Beneath(Skin skin) {
        Unicolour background = EtoAppearance.Tone(skin.Canvas.Background);
        Unicolour foreground = EtoAppearance.Tone(skin.Canvas.Foreground);
        return background.RelativeLuminance <= foreground.RelativeLuminance ? (background, foreground) : (foreground, background);
    }
}
