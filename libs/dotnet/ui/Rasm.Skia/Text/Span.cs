using System.Globalization;
using Rasm.Skia.Interactions;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using SuperLinq;

namespace Rasm.Skia.Text;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Span(string Text) {
    public Option<StyleRole> Role { get; init; }
    public HashSet<StyleState> States { get; init; }
    public Option<CultureInfo> Language { get; init; }
    public Option<Interaction> Interaction { get; init; }

    public static implicit operator Span(string text) => new(text);

    public static Seq<Span> Cut(Seq<Span> runs, Seq<int> offsets) => Pieces(runs, offsets).Map(static piece => piece.Span).Strict();

    internal static Seq<(Span Span, int Start, Option<int> Group)> Pieces(Seq<Span> runs, Seq<int> offsets) {
        Set<int> cuts = toSet(offsets);
        Seq<(Span Span, Option<int> Group)> grouped = toSeq(runs.AsEnumerable().Select(static (span, index) => (Span: span, Group: span.Interaction.IsSome ? Some(index) : None))
            .Scan(static (last, next) => next.Span.Interaction == last.Span.Interaction ? (next.Span, last.Group) : next));
        return grouped.Offsets(0, static (start, run) => start + run.Span.Text.Length, Split).Flatten();

        Seq<(Span Span, int Start, Option<int> Group)> Split((Span Span, Option<int> Group) run, int start) {
            string text = run.Span.Text;
            int end = start + text.Length;
            Seq<int> inside = text.Length < 2 || cuts.IsEmpty ? [] : toSeq(cuts.FindRange(start + 1, end - 1));
            return text.Length is 0 ? [] : inside.IsEmpty ? [(run.Span, start, run.Group)]
                : start.Cons(inside).Zip(inside.Add(end), (low, high) => (run.Span with { Text = text[(low - start)..(high - start)] }, low, run.Group));
        }
    }
}
