using System.Globalization;
using System.Text;
using HarfBuzzSharp;
using Rasm.Unicode;
using SkiaSharp;

namespace Rasm.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

public enum FontVariant {
    Normal,
    Superscript,
    Subscript,
}

public enum UnderlineStyle {
    None,
    Solid,
    SkipInk,
    Dashed,
    Thick,
}

public sealed record FontPalette {
    public static FontPalette Default { get; } = new() { Index = 0 };

    public bool Dark { get; init; }
    public Option<int> Index { get; init; }
    public HashMap<ushort, SKColor> Colors { get; init; }
}

public sealed record TextStyle : Monoid<TextStyle> {
    public static TextStyle Empty { get; } = new();
    public static TextStyle Tabular { get; } = new() { Features = HashMap((Tag.Parse("tnum"), 1u)) };

    public Option<string> Family { get; init; }
    public Seq<string> FallbackFamilies { get; init; }
    public Option<float> Size { get; init; }
    public Option<int> Weight { get; init; }
    public Option<SKFontStyleWidth> Width { get; init; }
    public Option<SKFontStyleSlant> Slant { get; init; }
    public HashMap<Tag, float> Variations { get; init; }
    public Option<float> LetterSpacing { get; init; }
    public Option<int> Tab { get; init; }
    public Option<float> LineHeight { get; init; }
    public Option<UnderlineStyle> Underline { get; init; }
    public Option<bool> StrikeThrough { get; init; }
    public Option<FontVariant> Variant { get; init; }
    public Option<TextCase> Case { get; init; }
    public HashMap<Tag, uint> Features { get; init; }
    public Option<FontPalette> Palette { get; init; }
    public Option<Rune> Replacement { get; init; }
    public Option<TextDirection> Direction { get; init; }

    public bool Masks => Mask.IsSome;
    internal Option<Rune> Mask => Replacement.Filter(static mask => mask.Value is not 0);

    public TextStyle Combine(TextStyle rhs)
        => ReferenceEquals(rhs, Empty) ? this
            : ReferenceEquals(this, Empty) ? rhs
            : new() {
                Family = rhs.Family | Family,
                FallbackFamilies = toSeq((rhs.FallbackFamilies + FallbackFamilies).AsEnumerable().Distinct(StringComparer.OrdinalIgnoreCase)).Strict(),
                Size = rhs.Size | Size,
                Weight = rhs.Weight | Weight,
                Width = rhs.Width | Width,
                Slant = rhs.Slant | Slant,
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

internal sealed record ResolvedStyle(TextStyle Stated) {
    internal Option<CultureInfo> Language { get; init; }
    internal Option<Script> Script { get; init; }
    internal Option<float> Cell { get; init; }
    internal Option<(int Columns, float Column)> Tab { get; init; }
    internal Option<int> Source { get; init; }
    internal Option<int> Group { get; init; }

    internal string FontFamily => Stated.Family.IfNone(static () => SKTypeface.Default.FamilyName);
    internal float FontSize => Stated.Size.Filter(static size => size > 0f).IfNone(16f);
    internal SKFontStyleWeight Weight => (SKFontStyleWeight)Stated.Weight.IfNone((int)SKFontStyleWeight.Normal);
    internal SKFontStyleWidth Width => Stated.Width.IfNone(SKFontStyleWidth.Normal);
    internal SKFontStyleSlant Slant => Stated.Slant.IfNone(SKFontStyleSlant.Upright);
    internal float LineHeight => Stated.LineHeight.IfNone(1f);
    internal TextDirection Direction => Stated.Direction.IfNone(TextDirection.Auto);
    internal TextCase Case => Stated.Masks ? TextCase.Written : Stated.Case.IfNone(TextCase.Written);
    internal FontPalette Palette => Stated.Palette.IfNone(FontPalette.Default);

    internal static ResolvedStyle Of(FontCatalog fonts, TextStyle stated) {
        ResolvedStyle style = new(stated);
        SKTypeface primary = fonts.Typeface(style);
        FontCatalog.OpenTypeFont font = fonts.HarfBuzzFont(primary);
        return style with {
            Cell = primary.IsFixedPitch ? Advance('0') : None,
            Tab = from columns in stated.Tab.Filter(static columns => columns > 0)
                  from space in Advance(' ')
                  let column = space + stated.LetterSpacing.IfNone(0f)
                  where column > 0f
                  select (columns, column),
        };

        Option<float> Advance(char symbol)
            => (font.TryGetGlyph(symbol, out uint glyph) ? Some(font.GetHorizontalGlyphAdvance(glyph) * (style.FontSize / font.Scale)) : None)
                .Filter(static width => width > 0f);
    }
}
