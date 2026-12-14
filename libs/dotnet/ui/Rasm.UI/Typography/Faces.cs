using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using HarfBuzzSharp;
using Rasm.UI.Controls.Primitives;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;
using Topten.RichTextKit;

namespace Rasm.UI.Typography;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Span(string Text) {
    public Option<StyleRole> Role { get; init; }
    public HashSet<StyleState> States { get; init; }
    public Option<CultureInfo> Language { get; init; }
    public Option<Part> Part { get; init; }

    public static implicit operator Span(string text) => FromString(text);

    public static Span FromString(string text) => new(text);

    public static Seq<Span> Cut(Seq<Span> runs, Seq<int> offsets) {
        Seq<int> cuts = toSeq(offsets.Distinct().Order()).Strict();
        return toSeq(runs.Offsets(0, static (start, run) => start + run.Text.Length, (run, start) => cuts.Filter(at => at > start && at < start + run.Text.Length).Map(at => at - start).AsEnumerable()
                .Prepend(0).Append(run.Text.Length).Window(2, edges => run with { Text = run.Text[edges[0]..edges[1]] }))
            .SelectMany(identity).Where(static run => run.Text.Length > 0)).Strict();
    }
}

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

internal sealed record Ink(SKColorF Color, UnderlineStyle Underline, StrikeThroughStyle StrikeThrough, Option<SKColorF> Ground, Option<(SKColorF Color, float Width, float Blur)> Halo);

internal sealed record Inking(Ink Plain, Seq<Ink> Spans, Option<float> Stroked, Option<(TextRange Range, SKColorF Color)> Selection) {
    internal Ink Of(Typeset.Run run) => run.Style.Ordinal.Bind(index => Spans.At(index)).IfNone(Plain);
}

internal sealed record Passage(Shaping Shaping, CultureInfo Culture, TextStyle Style, Seq<(string Text, TextStyle Style)> Faces, TextAlignment Alignment, Option<int> MaxLines, Option<float> MaxHeight, Fraction Truncation);
