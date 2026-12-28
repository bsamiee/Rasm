using System.ComponentModel;
using System.Globalization;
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
    SkipInk,
    Dashed,
    Thick,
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
    [Description("1 to 1000, where 400 is regular and 700 bold. A variable font takes any weight between its limits, and any other family its nearest")]
    public Option<int> Weight { get; init; }
    public Option<SKFontStyleWidth> Width { get; init; }
    public Option<bool> Italic { get; init; }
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

internal sealed record TextStyle(TextFace Face) {
    internal string FontFamily => Face.Family.IfNone(static () => SKTypeface.Default.FamilyName);
    internal float FontSize => Face.Size.Filter(static size => size > 0f).IfNone(16f);
    internal SKFontStyleWeight Weight => (SKFontStyleWeight)Face.Weight.IfNone((int)SKFontStyleWeight.Normal);
    internal SKFontStyleWidth Width => Face.Width.IfNone(SKFontStyleWidth.Normal);
    internal SKFontStyleSlant Slant => Face.Italic.IfNone(noneValue: false) ? SKFontStyleSlant.Italic : SKFontStyleSlant.Upright;
    internal float LineHeight => Face.LineHeight.IfNone(1f);
    internal TextDirection Direction => Face.Direction.IfNone(TextDirection.Auto);
    internal TextCase Case => Face.Case.IfNone(TextCase.Written);
    internal FontPalette Palette => Face.Palette.IfNone(FontPalette.Default);
    internal Option<char> Mask => Face.Replacement.Filter(static mask => mask is not '\0');
    internal Option<CultureInfo> Language { get; init; }
    internal Option<Script> Script { get; init; }
    internal Option<float> Cell { get; init; }
    internal Option<(int Columns, float Column)> Tab { get; init; }
    internal Option<int> Source { get; init; }
    internal Option<int> Group { get; init; }

    internal static TextStyle Of(FontCollection fonts, TextFace face) {
        using FontCollection.Scope scope = fonts.Borrow();
        TextStyle style = new(face);
        SKTypeface primary = fonts.Instance(fonts.Typeface(style), style);
        Font font = fonts.HarfBuzzFont(primary);
        return style with {
            Cell = primary.IsFixedPitch ? Advance('0') : None,
            Tab = from columns in face.Tab.Filter(static columns => columns > 0)
                  from space in Advance(' ')
                  let column = space + face.LetterSpacing.IfNone(0f)
                  where column > 0f
                  select (columns, column),
        };

        Option<float> Advance(char symbol)
            => (font.TryGetGlyph(symbol, out uint glyph) ? Some(font.GetHorizontalGlyphAdvance(glyph) * TextRuns.PerUnit(primary, style.FontSize)) : None)
                .Filter(static width => width > 0f);
    }
}
