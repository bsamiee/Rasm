using System.Globalization;

namespace Rasm.Editing.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Search(Seq<string> Terms) {
    public static Search Everything { get; } = new(Seq<string>());

    public static Search Of(string pattern) => new(toSeq(pattern.Split('*', StringSplitOptions.RemoveEmptyEntries)));

    public bool Matches(string text, CultureInfo culture) => Hits(text, culture).IsSome;

    public bool Matches<T>(Item<T> item, CultureInfo culture) where T : notnull
        => Terms.IsEmpty || (item.Name.Cons(item.Note.ToSeq()) + item.Terms + item.Section.ToSeq()).Exists(term => Matches(term, culture));

    public Seq<System.Range> Ranges(string text, CultureInfo culture)
        => Terms.IsEmpty ? [] : toSeq(LanguageExt.List.unfold(0, start =>
            from hits in Hits(text, culture, start)
            from last in hits.Last.Filter(hit => hit.End.Value > start)
            select (hits.Filter(static hit => hit.Start.Value < hit.End.Value), last.End.Value))).Flatten();

    public Option<Seq<System.Range>> Hits(string text, CultureInfo culture, int start = 0)
        => Terms.FoldM(Seq<System.Range>(), (hits, term) => Located(hits.Last.Map(static hit => hit.End.Value).IfNone(start), text, culture, term).Map(hit => hits.Add(hit))).As();

    private static Option<System.Range> Located(int from, string text, CultureInfo culture, string term)
        => culture.CompareInfo.IndexOf(text.AsSpan(from), term.AsSpan(), CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace, out int length) switch {
            >= 0 and var index => Some((from + index)..(from + index + length)),
            _ => None,
        };
}
