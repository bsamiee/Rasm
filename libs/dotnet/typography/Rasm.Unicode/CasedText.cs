using System.ComponentModel;
using System.Globalization;
using Meziantou.Framework;

namespace Rasm.Unicode;

// --- [TYPES] ---------------------------------------------------------------------------

public enum TextCase {
    Written,
    Upper,
    Lower,
}

[Description("Text shown in another case than it is written in, with every offset found from one to the other where a letter becomes two")]
public sealed record CasedText {
    private CasedText(string written, string shown) => (Written, Shown) = (written, shown);

    public string Written { get; }
    public string Shown { get; }
    private Option<(int[] ToShown, int[] ToWritten)> Offsets { get; init; }

    [Description("Joins runs in the case of each, by the rules of its language")]
    public static CasedText Of(params Seq<(string Text, TextCase Case, CultureInfo Culture)> runs) {
        Seq<(string Written, string Shown, TextCase Case, CultureInfo Culture)> rows = runs.Map(static run => (run.Text, Cased(run.Text, run.Case, run.Culture), run.Case, run.Culture)).Strict();
        Seq<(int Written, int Shown)> spans = rows.Bind(static row => {
            if (ReferenceEquals(row.Written, row.Shown) || !row.Written.AsSpan().ContainsAnyExceptInRange('\0', '\u007f'))
                return Seq((row.Written.Length, row.Shown.Length));
            Seq<int> edges = TextBoundaries.Graphemes(row.Written);
            return edges.Zip(edges.Tail, (first, last) => (last - first, Cased(row.Written[first..last], row.Case, row.Culture).Length));
        }).Strict();
        CasedText cased = new(string.Concat(rows.Map(static row => row.Written)), string.Concat(rows.Map(static row => row.Shown)));
        return spans.ForAll(static span => span.Written == span.Shown) ? cased : cased with { Offsets = Some(Matched(spans, cased.Written.Length, cased.Shown.Length)) };
    }

    private static string Cased(string text, TextCase textCase, CultureInfo culture)
        => textCase switch {
            TextCase.Written => text,
            TextCase.Upper => UnicodeCaseMapping.ToUpper(text, culture.Name),
            TextCase.Lower => UnicodeCaseMapping.ToLower(text, culture.Name),
        };

    // --- [OFFSETS]

    public int ToShown(int written) => Mapped(int.Clamp(written, 0, Written.Length), static offsets => offsets.ToShown);

    public int ToWritten(int shown) => Mapped(int.Clamp(shown, 0, Shown.Length), static offsets => offsets.ToWritten);

    private int Mapped(int offset, Func<(int[] ToShown, int[] ToWritten), int[]> side) => Offsets.Map(offsets => side(offsets)[offset]).IfNone(offset);

    private static (int[] ToShown, int[] ToWritten) Matched(Seq<(int Written, int Shown)> spans, int written, int shown) {
        (int[] toShown, int[] toWritten) = (new int[written + 1], new int[shown + 1]);
        (int writtenAt, int shownAt) = (0, 0);
        foreach ((int source, int display) in spans) {
            if (source == display)
                for (int index = 0; index < source; index++)
                    (toShown[writtenAt + index], toWritten[shownAt + index]) = (shownAt + index, writtenAt + index);
            else {
                toShown.AsSpan(writtenAt, source).Fill(shownAt);
                toWritten.AsSpan(shownAt, display).Fill(writtenAt);
            }

            (writtenAt, shownAt) = (writtenAt + source, shownAt + display);
        }

        (toShown[written], toWritten[shown]) = (shown, written);
        return (toShown, toWritten);
    }
}
