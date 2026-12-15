using System.Globalization;
using Rasm.UI.Parts;
using Rasm.UI.Styling;
using SuperLinq;

namespace Rasm.UI.Typography;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Span(string Text) {
    public Option<StyleRole> Role { get; init; }
    public HashSet<StyleState> States { get; init; }
    public Option<CultureInfo> Language { get; init; }
    public Option<Part> Part { get; init; }

    public static implicit operator Span(string text) => FromString(text);

    public static Span FromString(string text) => new(text);

    public static Seq<Span> Cut(Seq<Span> runs, Seq<int> offsets) => Pieces(runs, toSeq(offsets.Distinct().Order()).Strict());

    private static Seq<Span> Pieces(Seq<Span> runs, Seq<int> cuts)
        => toSeq(runs.Offsets(0, static (start, run) => start + run.Text.Length, (run, start) => cuts.Filter(at => at > start && at < start + run.Text.Length).Map(at => at - start).AsEnumerable()
                .Prepend(0).Append(run.Text.Length).Window(2, edges => run with { Text = run.Text[edges[0]..edges[1]] }))
            .SelectMany(identity).Where(static run => run.Text.Length > 0)).Strict();
}
