using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using HarfBuzzSharp;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;
using Topten.RichTextKit;

namespace Rasm.UI.Typography;

// --- [MODELS] --------------------------------------------------------------------------

public enum CaretAffinity {
    Leading,
    Trailing,
}

public enum ImeClauseRole {
    Input,
    Converted,
    TargetConverted,
}

public sealed record ImeClause(int Start, int End, ImeClauseRole Role);

public sealed record Span(string Text) {
    public Option<StyleRole> Role { get; init; }
    public HashSet<StyleState> States { get; init; }
    public Option<CultureInfo> Language { get; init; }
    public Option<Part> Part { get; init; }

    public static implicit operator Span(string text) => new(text);

    public static Seq<Span> Cut(Seq<Span> runs, Seq<int> offsets) {
        Set<int> cuts = toSet(offsets);
        return runs.Offsets(0, static (start, run) => start + run.Text.Length, (run, start) => run.Text.Length switch {
            0 => Seq<Span>(),
            1 => Seq(run),
            var length => toSeq(cuts.FindRange(start + 1, start + length - 1).Cons(start).Add(start + length)
                .Window(2, edges => run with { Text = run.Text[(edges[0] - start)..(edges[1] - start)] })),
        }).Flatten().Strict();
    }
}

public sealed record TextSelection(string Text, int Anchor, int Focus) {
    public Option<(int Start, int End)> Marked { get; init; }
    public CaretAffinity Affinity { get; init; } = CaretAffinity.Leading;
    public Seq<ImeClause> Clauses { get; init; }

    public (int Start, int End) Range => Within(Anchor, Focus);

    private (int Start, int End) Within(int first, int second) => (int.Clamp(int.Min(first, second), 0, Text.Length), int.Clamp(int.Max(first, second), 0, Text.Length));

    public string Selected {
        get {
            (int start, int end) = Range;
            return Text[start..end];
        }
    }

    public Option<int> Caret => Range is var (start, end) && start == end ? Some(start) : None;

    public TextSelection Inserted(string text) => Inserted(text, None);

    internal TextSelection Inserted(string text, Option<(int Start, int End)> replaced)
        => Replaced(new TextSelection(text, text.Length, text.Length), replaced, marking: false);

    public TextSelection Composed(string marked, int caret) => Composed(new TextSelection(marked, caret, caret), None);

    internal TextSelection Composed(TextSelection marked, Option<(int Start, int End)> replaced) => Replaced(marked, replaced, marking: true);

    private TextSelection Replaced(TextSelection inserted, Option<(int Start, int End)> replaced, bool marking) {
        (int start, int end) = (replaced || Marked).Map(range => Within(range.Start, range.End)).IfNone(Range);
        int length = inserted.Text.Length;
        return new TextSelection(string.Concat(Text.AsSpan(..start), inserted.Text, Text.AsSpan(end..)),
            start + int.Clamp(inserted.Anchor, 0, length), start + int.Clamp(inserted.Focus, 0, length)) {
            Marked = marking && length > 0 ? Some((start, start + length)) : None,
            Affinity = inserted.Affinity,
            Clauses = marking && length > 0
                ? inserted.Clauses.Choose(clause => {
                    int lo = int.Clamp(clause.Start, 0, length);
                    int hi = int.Clamp(clause.End, 0, length);
                    return lo < hi ? Some(new ImeClause(start + lo, start + hi, clause.Role)) : None;
                }).Strict()
                : [],
        };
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
    public Seq<string> FallbackFamilies { get; init; }
    public required Option<float> Size { get; init; }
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
            FallbackFamilies = rhs.FallbackFamilies.IsEmpty ? FallbackFamilies : FallbackFamilies.IsEmpty ? rhs.FallbackFamilies
                : toSeq((rhs.FallbackFamilies + FallbackFamilies).AsEnumerable().Distinct(StringComparer.OrdinalIgnoreCase)).Strict(),
            Size = rhs.Size | Size,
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

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SeqOffsets {
    extension<T>(Seq<T> items) {
        internal Seq<TResult> Offsets<TAt, TResult>(TAt seed, Func<TAt, T, TAt> step, Func<T, TAt, TResult> join) => items.Zip(items.Scan(seed, step), join);
    }
}

internal static class TextInfoLists {
    extension(TextInfo text) {
        internal string Listed(Seq<string> items) => string.Join($"{text.ListSeparator} ", items);
    }
}
