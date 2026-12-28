using System.Globalization;
using Rasm.Editing.Fields;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;
using Rasm.Traversals;

namespace Rasm.Skia.Controls.Fields;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SearchMarks {
    extension(Search search) {
        public Seq<Span> Marked(string text, CultureInfo culture) => search.Marked(text, [text], [], culture);

        internal Seq<Span> Marked(string text, Seq<Span> runs, Seq<(System.Range At, Option<StyleRole> Role, HashSet<StyleState> States)> under, CultureInfo culture)
            => (under + search.Hits(text, culture).IfNone([]).Map(static hit => (At: hit, Role: Some(StyleRole.Mark), States: HashSet<StyleState>()))).Strict() switch {
                { IsEmpty: true } => runs.Filter(static run => run.Text.Length > 0),
                var marks => Span.Cut(runs, marks.Bind(static mark => Seq(mark.At.Start.Value, mark.At.End.Value)))
                    .Offsets(0, static (at, piece) => at + piece.Text.Length, (piece, at) => marks
                        .Filter(mark => mark.At.Start.Value <= at && mark.At.End.Value >= at + piece.Text.Length)
                        .Fold(piece, static (held, mark) => held with { Role = mark.Role | held.Role, States = held.States.Union(mark.States) })),
            };
    }
}
