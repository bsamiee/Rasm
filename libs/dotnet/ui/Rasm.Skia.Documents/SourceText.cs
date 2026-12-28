using System.Globalization;
using System.Runtime.CompilerServices;
using BitFaster.Caching.Lru;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia.Interactions;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;
using Rasm.Traversals;
using Rasm.Typography;
using Rasm.Unicode;
using SuperLinq;

namespace Rasm.Skia.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class TextFlow {
    private static readonly FastConcurrentLru<Seq<string>, TextFlow> s_flows = new(capacity: 32);

    private readonly int[] _starts;

    public Seq<string> Parts { get; }
    public string Content { get; }

    private TextFlow(Seq<string> parts) {
        Parts = parts;
        Content = string.Join('\n', parts.AsEnumerable());
        _starts = [.. parts.Offsets(0, static (at, part) => at + part.Length + 1, static (_, at) => at)];
    }

    public static TextFlow Of(Seq<string> parts) => s_flows.GetOrAdd(parts, static held => new(held));

    public Option<int> PartAt(int offset)
        => Parts.IsEmpty ? None : Some(_starts.AsSpan().BinarySearch(offset) switch { < 0 and var next => int.Max(0, ~next - 1), var exact => exact });

    public Seq<System.Range> Matches(Search find, CultureInfo culture)
        => toSeq(Range(0, Parts.Count)).Bind(part => Located(find, part, culture)).Strict();

    public Option<TextSelection> Next(Search find, TextSelection from, CultureInfo culture, bool backward = false) {
        (int start, int end) = from.Range;
        int count = Parts.Count;
        return PartAt(backward ? start : end).Bind(first => toSeq(Range(0, count + 1)).Choose(step => {
            Seq<System.Range> hits = Located(find, (int)(((long)first + (backward ? count - step : step)) % count), culture);
            return (backward ? hits.Rev() : hits).Find(hit => step > 0 || (backward ? hit.End.Value <= start : hit.Start.Value >= end));
        }).Head).Map(hit => new TextSelection(Content, hit.Start.Value, hit.End.Value) { Affinity = CaretAffinity.Trailing });
    }

    private Seq<System.Range> Located(Search find, int part, CultureInfo culture) {
        int start = _starts[part];
        return find.Ranges(Parts[part], culture).Map(hit => (start + hit.Start.Value)..(start + hit.End.Value));
    }

    internal View.Text Selectable(View.Text text, int part, Bound<TextSelection> selection)
        => string.Equals(text.Content, Parts[part], StringComparison.Ordinal) ? text with {
            Behavior = text.Behavior with {
                Interaction = new Interaction.Select(selection with {
                    Value = selection.Value.Filter(held => string.Equals(held.Text, Content, StringComparison.Ordinal)) || Some(new TextSelection(Content, 0, 0)),
                }) { Start = _starts[part] },
            },
        } : text;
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

    internal static StyleSheet Faced(StyleRole role, TextStyle textStyle) => new([(role, ViewStyle.Empty with { TextStyle = textStyle })]);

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
                .Map(role => (role, ViewStyle.Empty with { TextStyle = mark.TextStyle, TextPaint = mark.TextPaint, States = mark.States })))));
        }
    }
}
