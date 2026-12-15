using System.Globalization;
using HarfBuzzSharp;
using SkiaSharp;
using Topten.RichTextKit;

namespace Rasm.UI.Typography;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record TextStyle : IStyle {
    public required string FontFamily { get; init; }
    public float FontSize { get; init; }
    public int FontWeight { get; init; }
    public SKFontStyleWidth FontWidth { get; init; }
    public bool FontItalic { get; init; }
    public float LineHeight { get; init; }
    UnderlineStyle IStyle.Underline => UnderlineStyle.None;
    StrikeThroughStyle IStyle.StrikeThrough => StrikeThroughStyle.None;
    SKColor IStyle.TextColor => SKColors.Transparent;
    SKColor IStyle.BackgroundColor => SKColors.Transparent;
    SKColor IStyle.HaloColor => SKColors.Transparent;
    float IStyle.HaloWidth => 0f;
    float IStyle.HaloBlur => 0f;
    public float LetterSpacing { get; init; }
    public FontVariant FontVariant => FontVariant.Normal;
    public TextDirection TextDirection { get; init; }
    public char ReplacementCharacter { get; init; }
    public Seq<Feature> Features { get; init; }
    public Option<FontVariant> Variant { get; init; }
    public HashMap<Tag, float> Variations { get; init; }
    public Seq<SKFontPaletteOverride> Palette { get; init; }
    public bool Dark { get; init; }
    public Option<SKTypeface> Fallback { get; init; }
    public Option<CultureInfo> Language { get; init; }
    public Option<float> Cell { get; init; }
    public Option<int> Ordinal { get; init; }
    public Option<int> Part { get; init; }
}
