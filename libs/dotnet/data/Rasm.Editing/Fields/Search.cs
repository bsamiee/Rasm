using System.Globalization;
using Rasm.Editing.Values;
using Wacton.Unicolour;

namespace Rasm.Editing.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Search(Seq<string> Terms) {
    public static Search Everything { get; } = new(Seq<string>());

    public static Search Of(string text)
        => new(toSeq(text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)).Filter(static term => term.AsSpan().ContainsAnyExcept('*')).Strict());

    public bool Matches(string text, CultureInfo culture) => Terms.ForAll(term => Located(term, text, culture).IsSome);

    public bool Matches(Seq<string> texts, CultureInfo culture) => Unanswered(texts, culture).Terms.IsEmpty;

    public bool Matches<T>(Item<T> item, CultureInfo culture) where T : notnull => Matches(item.Index.Texts, culture);

    public Search Unanswered(Seq<string> texts, CultureInfo culture)
        => new(Terms.Filter(term => !texts.Exists(text => Located(term, text, culture).IsSome)).Strict());

    public Search Unanswered(Row row, CultureInfo culture) => Unanswered(row.Name.ToSeq() + row.Help.ToSeq() + row.Terms, culture);

    public Seq<System.Range> Ranges(string text, CultureInfo culture)
        => toSeq(Terms.Bind(term => toSeq(LanguageExt.List.unfold(0, start =>
            from hits in Located(term, text, culture, start)
            from last in hits.Last.Filter(hit => hit.End.Value > start)
            select (hits.Filter(static hit => hit.Start.Value < hit.End.Value), last.End.Value))).Flatten()).OrderBy(static hit => hit.Start.Value)).Strict();

    private static Option<Seq<System.Range>> Located(string term, string text, CultureInfo culture, int start = 0)
        => toSeq(term.Split('*', StringSplitOptions.RemoveEmptyEntries)).FoldM(Seq<System.Range>(), (hits, piece) => {
            int from = hits.Last.Map(static hit => hit.End.Value).IfNone(start);
            return culture.CompareInfo.IndexOf(text.AsSpan(from), piece.AsSpan(), CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace, out int length) switch {
                >= 0 and var index => Some(hits.Add((from + index)..(from + index + length))),
                _ => None,
            };
        }).As();
}

public sealed record SearchMatch(Fraction Score) {
    public Seq<SearchFact> Facts { get; init; }
}

public sealed record SearchFact(string Text) {
    public Option<string> Place { get; init; }

    public Option<Fraction> Share { get; init; }

    public Option<Unicolour> Color { get; init; }
}
