using System.Diagnostics.CodeAnalysis;
using HarfBuzzSharp;
using Rasm.UI.Media;
using SkiaSharp;
using Topten.RichTextKit;

namespace Rasm.UI.Typography;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Halo(ColorValue Color, float Width, float Blur);

public sealed record TextFace : Monoid<TextFace> {
    public static TextFace Empty { get; } = new();

    public static TextFace Tabular { get; } = new() { Features = HashMap((Tag.Parse("tnum"), 1u)) };

    [SetsRequiredMembers]
    public TextFace() { }

    private TextFace(Unit _) { }

    public required Option<string> Family { get; init; }
    public required Option<SKFontStyleWeight> Weight { get; init; }
    public required Option<SKFontStyleWidth> Width { get; init; }
    public required Option<bool> Italic { get; init; }
    public required HashMap<Tag, float> Variations { get; init; }
    public required Option<float> LetterSpacing { get; init; }
    public required Option<float> LineHeight { get; init; }
    public required Option<UnderlineStyle> Underline { get; init; }
    public required Option<StrikeThroughStyle> StrikeThrough { get; init; }
    public required Option<FontVariant> Variant { get; init; }
    public required HashMap<Tag, uint> Features { get; init; }
    public required HashMap<ushort, ColorValue> Palette { get; init; }
    public required Option<ColorValue> Background { get; init; }
    public required Option<Halo> Halo { get; init; }
    public required Option<float> Stroked { get; init; }
    public required Option<char> Replacement { get; init; }
    public required Option<TextDirection> Direction { get; init; }

    public TextFace Combine(TextFace rhs)
        => new(unit) {
            Family = rhs.Family | Family,
            Weight = rhs.Weight | Weight,
            Width = rhs.Width | Width,
            Italic = rhs.Italic | Italic,
            Variations = Variations.Union(rhs.Variations, static (_, _, stated) => stated),
            LetterSpacing = rhs.LetterSpacing | LetterSpacing,
            LineHeight = rhs.LineHeight | LineHeight,
            Underline = rhs.Underline | Underline,
            StrikeThrough = rhs.StrikeThrough | StrikeThrough,
            Variant = rhs.Variant | Variant,
            Features = Features.Union(rhs.Features, static (_, _, stated) => stated),
            Palette = Palette.Union(rhs.Palette, static (_, _, stated) => stated),
            Background = rhs.Background | Background,
            Halo = rhs.Halo | Halo,
            Stroked = rhs.Stroked | Stroked,
            Replacement = rhs.Replacement | Replacement,
            Direction = rhs.Direction | Direction,
        };
}
