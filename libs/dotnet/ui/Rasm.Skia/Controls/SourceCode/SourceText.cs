using System.Globalization;
using System.Runtime.CompilerServices;
using Rasm.Editing.Fields;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;
using Rasm.Traversals;
using Rasm.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Controls.SourceCode;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct LineGeometry(float Columns, float LineHeight, float Padding) {
    internal static LineGeometry Measure(Context context, TypeRole role, float reservedWidth = 0f, float padding = 0f) {
        SolvedType type = context.Theme.Typed(role);
        string sample = role == TypeRole.Code ? "0" : "0n";
        SKSize advance = context.Theme.Host.Fonts.Layout([sample], type.Face, context.Format.Culture).Size;
        float columns = float.IsFinite(context.Width) && context.Width > 0f && advance.Width > 0f
            ? float.Max(1f, (context.Width - reservedWidth) * sample.Length / advance.Width) : float.PositiveInfinity;
        return new(columns, float.Max(1f, advance.Height), padding);
    }

    internal float Height(int units) => float.Max(1f, float.Ceiling(units / Columns)) * LineHeight + Padding;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SourceText {
    private static readonly ConditionalWeakTable<StyleRole, StyleRole> s_marked = [];

    internal static System.Range Bounded(System.Range range, int length) {
        int start = int.Clamp(range.Start.GetOffset(length), 0, length);
        return start..int.Clamp(range.End.GetOffset(length), start, length);
    }

    internal static Seq<int> Spanned(System.Range lines) => toSeq(Range(lines.Start.Value, lines.End.Value - lines.Start.Value));

    internal static Seq<int> Outside(Seq<System.Range> hidden, int count)
        => toSeq(toSeq(hidden.OrderBy(static range => range.Start.Value))
            .Fold(Seq<System.Range>(), static (held, next) => held.Last.Filter(prior => next.Start.Value <= prior.End.Value).Match(
                Some: prior => held.Init.Add(prior.Start..int.Max(prior.End.Value, next.End.Value)),
                None: () => held.Add(next)))
            .Prepend(0..0).Append(count..count)
            .Window(2, static pair => Spanned(pair[0].End..pair[1].Start))).Flatten().Strict();

    internal static StyleSheet Faced(StyleRole role, TextFace face) => new([(role, ViewStyle.Empty with { Face = face })]);

    internal static (Seq<Span> Runs, StyleSheet Rules) Marked(string source, Seq<Span> runs, Search find, StyleSheet styles, CultureInfo culture,
        Seq<(System.Range Range, Option<StyleRole> Role, HashSet<StyleState> States)> marks = default) {
        Seq<(System.Range Range, Option<StyleRole> Role, HashSet<StyleState> States)> hits = find.Ranges(source, culture)
            .Map(static hit => (Range: hit, Role: Some(StyleRole.Mark), States: HashSet<StyleState>()));
        Lazy<Seq<int>> stops = new(() => TextBoundaries.Graphemes(source));
        bool simple = !source.AsSpan().ContainsAnyExceptInRange('\0', '\x7f') && !source.Contains("\r\n", StringComparison.Ordinal);
        Seq<(int Start, int End, Option<StyleRole> Role, HashSet<StyleState> States)> ranges = (marks + hits).Map(mark => {
            System.Range range = Bounded(mark.Range, source.Length);
            return simple || range.Start.Value == range.End.Value ? (range.Start.Value, range.End.Value, mark.Role, mark.States)
                : (TextBoundaries.Nearest(stops.Value, range.Start.Value), TextBoundaries.Nearest(stops.Value, range.End.Value, after: true), mark.Role, mark.States);
        }).Filter(static range => range.Item1 < range.Item2).Strict();
        return ranges.IsEmpty ? (runs, StyleSheet.Empty) : Painted();

        (Seq<Span>, StyleSheet) Painted() {
            Seq<(Span Span, Option<StyleRole> Shaded)> parts = Span.Cut(runs, ranges.Bind(static range => Seq(range.Start, range.End)))
                .Offsets(0, static (at, run) => at + run.Text.Length, (run, at) => {
                    Seq<(int Start, int End, Option<StyleRole> Role, HashSet<StyleState> States)> over = ranges.Filter(range => range.Start <= at && range.End >= at + run.Text.Length);
                    Span styled = over.Fold(run, static (span, mark) => span with {
                        Role = mark.Role.Filter(static role => role != StyleRole.Mark) || span.Role,
                        States = span.States.Union(mark.States),
                    });
                    return over.Exists(static mark => mark.Role == Some(StyleRole.Mark))
                        ? styled.Role.Filter(static role => role != StyleRole.Mark).Match(
                            Some: origin => {
                                StyleRole shade = s_marked.GetOrAdd(origin, static role => new(role));
                                return (styled with { Role = shade }, Some(shade));
                            }, None: () => (styled with { Role = StyleRole.Mark }, None))
                        : (styled, None);
                }).Strict();
            ViewStyle mark = styles.Resolve(StyleRole.Mark);
            return (parts.Map(static part => part.Span), new StyleSheet(toHashMap(parts.Choose(static part => part.Shaded).Distinct()
                .Map(role => (role, ViewStyle.Empty with { Face = mark.Face, TextPaint = mark.TextPaint, States = mark.States })))));
        }
    }
}
