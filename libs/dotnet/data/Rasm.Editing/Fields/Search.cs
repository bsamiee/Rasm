using System.ComponentModel;
using System.Globalization;
using Rasm.Editing.Values;
using Wacton.Unicolour;

namespace Rasm.Editing.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Words a person typed. Each can stand in another text of an item, and a * inside one stands for any letters between")]
public sealed record Search(Seq<string> Terms) {
    public static Search Everything { get; } = new(Seq<string>());

    [Description("Words apart at each space. A search made from one term keeps a phrase whole")]
    public static Search Of(string text)
        => new(toSeq(text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)).Filter(static term => term.AsSpan().ContainsAnyExcept('*')).Strict());

    public bool Matches(string text, CultureInfo culture) => Terms.ForAll(term => Located(term, text, culture).IsSome);

    public bool Matches(Seq<string> texts, CultureInfo culture) => Unanswered(texts, culture).Terms.IsEmpty;

    public bool Matches<T>(Item<T> item, CultureInfo culture) where T : notnull => Matches(item.Index.Texts, culture);

    [Description("Words none of these texts holds, left for what stands inside them to answer")]
    public Search Unanswered(Seq<string> texts, CultureInfo culture)
        => new(Terms.Filter(term => !texts.Exists(text => Located(term, text, culture).IsSome)).Strict());

    [Description("Words neither the name, the help nor the terms of a row holds, left for what stands inside it to answer")]
    public Search Unanswered(Row row, CultureInfo culture) => Unanswered(row.Name.ToSeq() + row.Help.ToSeq() + row.Terms, culture);

    [Description("Every place a word stands in the text, from its start")]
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

[Description("How well an item answers a question asked outside its list, as a picture or a ranked search")]
public sealed record SearchMatch(Fraction Score) {
    [Description("Strongest first")]
    public Seq<SearchFact> Facts { get; init; }
}

[Description("One reason an item was found, as a person reads it")]
public sealed record SearchFact(string Text) {
    [Description("Where it stands in the item, as a path its editor opens")]
    public Option<string> Place { get; init; }

    [Description("How much it agrees")]
    public Option<Fraction> Share { get; init; }

    [Description("Color it speaks of, shown as a swatch")]
    public Option<Unicolour> Color { get; init; }
}
