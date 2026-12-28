using System.Globalization;
using HarfBuzzSharp;
using SkiaSharp;

namespace Rasm.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record TextStyle {
    private const float DefaultFontSize = 16f;
    private const float DefaultLineHeight = 1f;

    internal required string FontFamily { get; init; }
    internal Seq<string> FallbackFamilies { get; init; }
    internal float FontSize { get; init; }
    internal int FontWeight { get; init; }
    internal SKFontStyleWidth FontWidth { get; init; }
    internal bool FontItalic { get; init; }
    internal float LineHeight { get; init; }
    internal float LetterSpacing { get; init; }
    internal TextDirection TextDirection { get; init; }
    internal TextCase Case { get; init; }
    internal char ReplacementCharacter { get; init; }
    internal Seq<Feature> Features { get; init; }
    internal Option<FontVariant> Variant { get; init; }
    internal HashMap<Tag, float> Variations { get; init; }
    internal FontPalette Palette { get; init; } = FontPalette.Default;
    internal Option<CultureInfo> Language { get; init; }
    internal Option<Script> Script { get; init; }
    internal Option<float> Cell { get; init; }
    internal Option<(int Columns, float Column)> Tab { get; init; }
    internal Option<int> Source { get; init; }
    internal Option<int> Group { get; init; }

    internal SKFontStyleSlant Slant => FontItalic ? SKFontStyleSlant.Italic : SKFontStyleSlant.Upright;

    internal static TextStyle Of(FontCollection fonts, TextFace face) {
        using FontCollection.Scope scope = fonts.Borrow();
        TextStyle style = new() {
            FontFamily = face.Family.IfNone(static () => SKTypeface.Default.FamilyName),
            FallbackFamilies = face.FallbackFamilies,
            FontSize = face.Size.Filter(static size => size > 0f).IfNone(DefaultFontSize),
            FontWeight = (int)face.Weight.IfNone(SKFontStyleWeight.Normal),
            FontWidth = face.Width.IfNone(SKFontStyleWidth.Normal),
            FontItalic = face.Italic.IfNone(noneValue: false),
            LineHeight = face.LineHeight.IfNone(DefaultLineHeight),
            LetterSpacing = face.LetterSpacing.IfNone(0f),
            TextDirection = face.Direction.IfNone(TextDirection.Auto),
            Case = face.Case.IfNone(TextCase.Written),
            ReplacementCharacter = face.Replacement.IfNone('\0'),
            Features = toSeq(face.Features.AsIterable().Select(static feature => new Feature(feature.Key, value: feature.Value))).Strict(),
            Variant = face.Variant.Filter(static variant => TextRuns.Variant(variant).IsSome),
            Variations = face.Variations,
            Palette = face.Palette.IfNone(FontPalette.Default),
        };
        SKTypeface primary = fonts.Instance(fonts.Typeface(style), style);
        Font font = fonts.HarfBuzzFont(primary);
        return style with {
            Cell = primary.IsFixedPitch ? Advance('0') : None,
            Tab = from columns in face.Tab.Filter(static columns => columns > 0)
                  from space in Advance(' ')
                  let column = space + style.LetterSpacing
                  where column > 0f
                  select (columns, column),
        };

        Option<float> Advance(char symbol)
            => (font.TryGetGlyph(symbol, out uint glyph) ? Some(font.GetHorizontalGlyphAdvance(glyph) * TextRuns.PerUnit(primary, style.FontSize)) : None)
                .Filter(static width => width > 0f);
    }
}
