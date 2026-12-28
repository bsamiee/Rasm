using HarfBuzzSharp;
using SkiaSharp;

namespace Rasm.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

public enum FontVariant {
    Normal,
    Superscript,
    Subscript,
}

public enum TextCase {
    Written,
    Upper,
    Lower,
}

public enum UnderlineStyle {
    None,
    Solid,
    Gapped,
    ImeInput,
    ImeConverted,
    ImeTargetConverted,
}

public enum StrikeThroughStyle {
    None,
    Solid,
}

public sealed record FontPalette {
    public static FontPalette Default { get; } = new();

    public bool Dark { get; init; }
    public HashMap<ushort, SKColor> Colors { get; init; }
}

public sealed record TextFace : Monoid<TextFace> {
    public static TextFace Empty { get; } = new();

    public static TextFace Tabular { get; } = new() { Features = HashMap((Tag.Parse("tnum"), 1u)) };

    public Option<string> Family { get; init; }
    public Seq<string> FallbackFamilies { get; init; }
    public Option<float> Size { get; init; }
    public Option<SKFontStyleWeight> Weight { get; init; }
    public Option<SKFontStyleWidth> Width { get; init; }
    public Option<bool> Italic { get; init; }
    public HashMap<Tag, float> Variations { get; init; }
    public Option<float> LetterSpacing { get; init; }
    public Option<int> Tab { get; init; }
    public Option<float> LineHeight { get; init; }
    public Option<UnderlineStyle> Underline { get; init; }
    public Option<StrikeThroughStyle> StrikeThrough { get; init; }
    public Option<FontVariant> Variant { get; init; }
    public Option<TextCase> Case { get; init; }
    public HashMap<Tag, uint> Features { get; init; }
    public Option<FontPalette> Palette { get; init; }
    public Option<char> Replacement { get; init; }
    public Option<TextDirection> Direction { get; init; }

    public bool Masks => Replacement.Exists(static mask => mask is not '\0');

    public TextFace Combine(TextFace rhs)
        => ReferenceEquals(rhs, Empty) ? this
            : ReferenceEquals(this, Empty) ? rhs
            : new() {
                Family = rhs.Family | Family,
                FallbackFamilies = toSeq((rhs.FallbackFamilies + FallbackFamilies).AsEnumerable().Distinct(StringComparer.OrdinalIgnoreCase)).Strict(),
                Size = rhs.Size | Size,
                Weight = rhs.Weight | Weight,
                Width = rhs.Width | Width,
                Italic = rhs.Italic | Italic,
                Variations = Variations.Union(rhs.Variations, static (_, _, stated) => stated),
                LetterSpacing = rhs.LetterSpacing | LetterSpacing,
                Tab = rhs.Tab | Tab,
                LineHeight = rhs.LineHeight | LineHeight,
                Underline = rhs.Underline | Underline,
                StrikeThrough = rhs.StrikeThrough | StrikeThrough,
                Variant = rhs.Variant | Variant,
                Case = rhs.Case | Case,
                Features = Features.Union(rhs.Features, static (_, _, stated) => stated),
                Palette = rhs.Palette | Palette,
                Replacement = rhs.Replacement | Replacement,
                Direction = rhs.Direction | Direction,
            };
}
