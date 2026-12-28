using System.Globalization;
using Meziantou.Framework;
using Rasm.Traversals;

namespace Rasm.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record CasedText(string Written, Seq<(int Start, int Length, TextStyle Style)> WrittenStyles,
    string Shown, Seq<(int Start, int Length, TextStyle Style)> ShownStyles) {
    private Option<(int[] ToShown, int[] ToWritten)> Offsets { get; init; }

    internal int ToShown(int written) => Mapped(int.Clamp(written, 0, Written.Length), static offsets => offsets.ToShown);

    internal int ToWritten(int shown) => Mapped(int.Clamp(shown, 0, Shown.Length), static offsets => offsets.ToWritten);

    private int Mapped(int offset, Func<(int[] ToShown, int[] ToWritten), int[]> side) => Offsets.Map(offsets => side(offsets)[offset]).IfNone(offset);

    internal static CasedText Of(TextStyle plain, Seq<(string Text, TextStyle Style)> runs, CultureInfo culture) {
        string written = string.Concat(runs.Map(static run => run.Text));
        Option<(int Columns, float Column)> tab = plain.Tab.Filter(_ => written.Contains('\t', StringComparison.Ordinal));
        Seq<(string Text, TextStyle Style)> faces = runs.Filter(static run => run.Text.Length > 0)
            .Map(run => (run.Text, run.Style with { Tab = run.Style.ReplacementCharacter is '\0' ? tab : None })).Strict();
        Seq<(int Start, int Length, TextStyle Style)> writtenStyles = Located(faces);
        if (faces.ForAll(static face => face.Style.Case is TextCase.Written))
            return new(written, writtenStyles, written, writtenStyles);
        Seq<(string Written, string Shown, TextStyle Style, CultureInfo Culture)> rows = faces.Map(face => {
            CultureInfo language = face.Style.Language.IfNone(culture);
            return (face.Text, Cased(face.Text, face.Style.Case, language), face.Style, language);
        }).Strict();
        string shown = string.Concat(rows.Map(static row => row.Shown));
        CasedText cased = new(written, writtenStyles, shown, Located(rows.Map(static row => (row.Shown, row.Style))));
        Seq<(int Written, int Shown)> spans = rows.Bind(static row => {
            if (ReferenceEquals(row.Written, row.Shown) || !row.Written.AsSpan().ContainsAnyExceptInRange('\0', '\u007f'))
                return Seq((row.Written.Length, row.Shown.Length));
            Seq<int> edges = TextBoundaries.Graphemes(row.Written);
            return edges.Zip(edges.Tail, (first, last) => (last - first, Cased(row.Written[first..last], row.Style.Case, row.Culture).Length));
        }).Strict();
        return spans.ForAll(static span => span.Written == span.Shown) ? cased : cased with { Offsets = Some(Matched(spans, written.Length, shown.Length)) };
    }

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

    private static Seq<(int Start, int Length, TextStyle Style)> Located(Seq<(string Text, TextStyle Style)> runs)
        => runs.Filter(static run => run.Text.Length > 0)
            .Offsets(0, static (offset, run) => offset + run.Text.Length, static (run, start) => (start, run.Text.Length, run.Style)).Strict();

    private static string Cased(string text, TextCase textCase, CultureInfo culture)
        => textCase switch {
            TextCase.Written => text,
            TextCase.Upper => UnicodeCaseMapping.ToUpper(text, culture.Name),
            TextCase.Lower => UnicodeCaseMapping.ToLower(text, culture.Name),
        };
}
