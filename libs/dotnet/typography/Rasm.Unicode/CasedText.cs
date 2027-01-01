using System.Globalization;
using System.Text;
using Meziantou.Framework;

namespace Rasm.Unicode;

// --- [TYPES] ---------------------------------------------------------------------------

public enum TextCase {
    Written,
    Upper,
    Lower,
}

public sealed record CasedText {
    private readonly Seq<int> _toShown;
    private readonly Seq<int> _toWritten;
    public string Written { get; }
    public string Shown { get; }

    private CasedText(Seq<(string Text, TextCase Case, CultureInfo Culture)> runs) {
        Seq<(string Written, string Shown, TextCase Case, CultureInfo Culture)> rows =
            runs.Map(static run => (run.Text, Cased(run.Text, run.Case, run.Culture), run.Case, run.Culture)).Strict();
        Written = string.Concat(rows.Map(static row => row.Written));
        Shown = string.Concat(rows.Map(static row => row.Shown));
        Seq<(int Written, int Shown)> lengths = rows.Bind(static row => {
            if (ReferenceEquals(row.Written, row.Shown) || Ascii.IsValid(row.Written))
                return Seq((row.Written.Length, row.Shown.Length));
            Seq<int> edges = TextBoundaries.Graphemes(row.Written);
            Seq<int> shown = TextBoundaries.Graphemes(row.Shown);
            Seq<int> display = edges.Count == shown.Count ? shown
                : edges.Zip(edges.Tail, (first, last) => Cased(row.Written[first..last], row.Case, row.Culture).Length)
                    .Scan(0, (at, size) => int.Min(row.Shown.Length, at + size)).Init.Add(row.Shown.Length);
            return Sizes(edges).Zip(Sizes(display));
        }).Strict();
        if (lengths.Exists(static pair => pair.Written != pair.Shown))
            (_toShown, _toWritten) = (Offsets(lengths), Offsets(lengths.Map(static pair => (pair.Shown, pair.Written))));
    }

    public static CasedText Of(params Seq<(string Text, TextCase Case, CultureInfo Culture)> runs) => new(runs);

    public int ToShown(int written) => Mapped(_toShown, int.Clamp(written, 0, Written.Length));
    public int ToWritten(int shown) => Mapped(_toWritten, int.Clamp(shown, 0, Shown.Length));

    private static Seq<int> Sizes(Seq<int> edges) => edges.Zip(edges.Tail, static (first, last) => last - first);
    private static int Mapped(Seq<int> offsets, int at) => offsets.IsEmpty ? at : offsets[at];

    private static string Cased(string text, TextCase textCase, CultureInfo culture)
        => textCase switch {
            TextCase.Written => text,
            TextCase.Upper => UnicodeCaseMapping.ToUpper(text, culture.Name),
            TextCase.Lower => UnicodeCaseMapping.ToLower(text, culture.Name),
        };

    private static Seq<int> Offsets(Seq<(int From, int To)> lengths) {
        Seq<int> starts = lengths.Scan(0, static (offset, pair) => offset + pair.To);
        return [.. lengths.Zip(starts, static (pair, start) => pair.From == pair.To ? Enumerable.Range(start, pair.From) : Enumerable.Repeat(start, pair.From))
            .AsEnumerable().SelectMany(static range => range), starts[^1]];
    }
}
