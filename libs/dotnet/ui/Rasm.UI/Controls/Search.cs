using System.Globalization;
using Rasm.UI.Styling;
using Rasm.UI.Typography;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Search(Seq<string> Terms) {

    // --- [STATE]

    private const CompareOptions Folded = CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace;

    public static Search Everything { get; } = new(Seq<string>());

    public static Search Of(string pattern) => new(toSeq(pattern.Split('*', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)));

    // --- [MATCHING]

    public bool Matches(string text, CultureInfo culture) => Hits(text, culture).IsSome;

    public Seq<Span> Marked(string text, CultureInfo culture) => Marked(text, [text], [], culture);

    internal Seq<Span> Marked(string text, Seq<Span> runs, Seq<(System.Range At, Option<StyleRole> Role, HashSet<StyleState> States)> under, CultureInfo culture)
        => Painted(runs, (under + Hits(text, culture).IfNone([]).Map(static hit => (At: hit, Role: Some(StyleRole.Mark), States: HashSet<StyleState>()))).Strict());

    private static Seq<Span> Painted(Seq<Span> runs, Seq<(System.Range At, Option<StyleRole> Role, HashSet<StyleState> States)> marks)
        => marks.IsEmpty
            ? runs.Filter(static run => run.Text.Length > 0)
            : Overlaid(Span.Cut(runs, marks.Bind(static mark => Seq(mark.At.Start.Value, mark.At.End.Value))).Strict(), marks);

    private static Seq<Span> Overlaid(Seq<Span> pieces, Seq<(System.Range At, Option<StyleRole> Role, HashSet<StyleState> States)> marks)
        => pieces.Zip(pieces.Scan(0, static (at, piece) => at + piece.Text.Length), (piece, at) => marks
            .Filter(mark => mark.At.Start.Value <= at && mark.At.End.Value >= at + piece.Text.Length)
            .Fold(piece, static (held, mark) => held with { Role = mark.Role | held.Role, States = held.States.Union(mark.States) }));

    private Option<Seq<System.Range>> Hits(string text, CultureInfo culture)
        => Terms.FoldM(Seq<System.Range>(), (hits, term) => Located(hits.Last.Map(static hit => hit.End.Value).IfNone(0), text, culture, term).Map(hit => hits.Add(hit))).As();

    private static Option<System.Range> Located(int from, string text, CultureInfo culture, string term)
        => culture.CompareInfo.IndexOf(text.AsSpan(from), term.AsSpan(), Folded, out int length) switch {
            >= 0 and var index => Some((from + index)..(from + index + length)),
            _ => None,
        };
}
