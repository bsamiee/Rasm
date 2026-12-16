using Eto.Drawing;
using Grasshopper2;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.UI.Skinning;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.UI.Eto.Styling;
using Rasm.UI.Hosting;
using Rasm.UI.Layout;
using Rasm.UI.Typography;
using SkiaSharp;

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

    public static Option<ToneField> Beneath(Skin skin) {
        float background = (float)EtoAppearance.Tone(skin.Canvas.Background).RelativeLuminance;
        float foreground = (float)EtoAppearance.Tone(skin.Canvas.Foreground).RelativeLuminance;
        return Some<ToneField>(new ToneField.Uniform(float.Min(background, foreground), float.Max(background, foreground)));
    }
}
