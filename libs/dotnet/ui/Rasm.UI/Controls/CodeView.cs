using System.Globalization;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SuperLinq;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LineMark(int Line) {
    public Option<System.Range> Range { get; init; }
    public Option<StyleRole> Role { get; init; }
    public HashSet<StyleState> States { get; init; }
    public Option<StyleRole> Glyph { get; init; }
    public Option<string> Help { get; init; }
}

public sealed record CodeView(Seq<string> Lines) : View.Component {

    // --- [STATE]

    public Func<string, Seq<Span>> Tokens { get; init; } = static line => [line];
    public Seq<LineMark> Marks { get; init; }
    public Search Find { get; init; } = Search.Everything;
    public Seq<System.Range> Folds { get; init; }
    public Option<Bound<HashSet<Key>>> Closed { get; init; }
    public Option<Bound<Selection>> Chosen { get; init; }
    public bool Wrap { get; init; }
    public bool Numbered { get; init; } = true;

    private Seq<System.Range> Clamped => Folds.Map(fold => Bounded(fold, Lines.Count));

    private HashSet<Key> Shut => Closed.Bind(static closed => closed.Value).IfNone([]);

    // --- [DRAWING]

    public override View Drawn(Context context)
        => Listed(context, toSeq(Enumerable.Except(Spanned(0..Lines.Count), Clamped.Filter(fold => Shut.Contains(Grips.Keyed(fold.Start.Value))).Bind(static fold => Spanned((fold.Start.Value + 1)..fold.End))))
            .Map(static line => Some(line)), None);

    internal View Listed(Context context, Seq<Option<int>> shown, Option<Seq<Key>> follows) {
        HashMap<int, Seq<LineMark>> marks = toHashMap(Marks.GroupBy(static mark => mark.Line).Select(static group => (group.Key, toSeq(group))));
        Seq<(Key Key, Option<int> Line, Seq<LineMark> Marks)> rows = shown
            .Map((line, index) => (Key: Grips.Keyed(line.IfNone(Lines.Count + index)), Line: line, Marks: line.Bind(at => marks.Find(at)).IfNone([])))
            .Strict();
        HashMap<Key, (Key Key, Option<int> Line, Seq<LineMark> Marks)> keyed = toHashMap(rows.Map(static row => (row.Key, row)));
        Seq<Key> keys = rows.Map(static row => row.Key);
        View.List list = new Part.Choose(keys, Chosen).Listed(PhysicalAxis.Vertical, key => Lined(context, keyed[key]));
        View vertical = new View.Scroll(PhysicalAxis.Vertical, list with {
            Behavior = list.Behavior with { Lift = Lift.Text(key => keyed.Find(key).Bind(static row => row.Line).Map(at => Lines[at])) },
        }) {
            Rules = new ScrollRules { Follows = follows },
        }.Grown;
        return Wrap ? vertical : new View.Scroll(PhysicalAxis.Horizontal, vertical).Grown;
    }

    private View Lined(Context context, (Key Key, Option<int> Line, Seq<LineMark> Marks) row)
        => new View.Stack(PhysicalAxis.Horizontal,
            new View.Stack(PhysicalAxis.Horizontal,
                (Numbered ? Seq(Numbers(Lines.Count, context.Format.Culture)(row.Line.Map(static at => at + 1))) : [])
                + (Marks.Exists(static mark => mark.Glyph.IsSome)
                    ? Seq(row.Marks.Find(static mark => mark.Glyph.IsSome).Map(static mark => (View)new View.Layers { Style = new(mark.Glyph) { States = mark.States } })
                        .IfNone(static () => new View.Layers { Style = new(StyleRole.Status) { Opacity = Fraction.MinValue } }))
                    : [])
                + (Folds.IsEmpty
                    ? []
                    : Seq(Outline.Chevron(
                        row.Line.Filter(line => Clamped.Exists(fold => fold.Start.Value == line)).Map(_ => !Shut.Contains(row.Key)),
                        row.Line.Bind(_ => Closed.Filter(static closed => closed.Settable)).Map(closed => closed.Write(EditPhase.Commit, Shut.SymmetricExcept([row.Key]))))))) {
                Style = new(StyleRole.Gutter) { States = Chosen.Bind(static chosen => chosen.Value).Exists(chosen => chosen.Holds(row.Key)) ? [StyleState.Chosen] : [] },
                Sizing = new BoxSizing(Sizing.Content, Sizing.Fill) { Sticks = Wrap ? None : Some(PhysicalAxis.Horizontal) },
            },
            new View.Text(row.Line.Map(at => Lines[at])
                .Map(text => Find.Marked(text, Tokens(text), row.Marks.Choose(mark => mark.Range.Map(range => (Bounded(range, text.Length), mark.Role, mark.States))), context.Format.Culture))
                .IfNone([])) {
                Role = TypeRole.Code,
                Layout = new TextLayout { MaxLines = Wrap ? None : Some(1) },
            }.Stretched(PhysicalAxis.Horizontal)) {
            Style = new(StyleRole.Line) { States = toHashSet(row.Marks.Filter(static mark => mark.Range.IsNone).Bind(static mark => toSeq(mark.States))) },
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Help = Accessible.Joined(row.Marks.Choose(static mark => mark.Help)) },
        };

    // --- [LINES]

    internal static System.Range Bounded(System.Range range, int length) {
        int start = int.Clamp(range.Start.GetOffset(length), 0, length);
        return start..int.Clamp(range.End.GetOffset(length), start, length);
    }

    internal static Seq<int> Spanned(System.Range lines) => lines.End.Value > lines.Start.Value ? toSeq(Range(lines.Start.Value, lines.End.Value - lines.Start.Value)) : [];

    internal static Func<Option<int>, View> Numbers(int count, CultureInfo culture)
        => number => new View.Layers(
            new View.Text(count.ToString(culture)) { Style = Style.None with { Opacity = Fraction.MinValue } },
            new View.Stack(PhysicalAxis.Horizontal, number.Map(at => (View)new View.Text(at.ToString(culture))).ToSeq()) { Align = new UnitPoint(Fraction.MaxValue, Fraction.Half) }.Grown);
}

public sealed record Diff(CodeView Original, CodeView Modified, Seq<(System.Range Original, System.Range Modified)> Hunks) : View.Component {
    public override View Drawn(Context context) => Paired(context, Aligned(Edges(Original.Lines.Count, Modified.Lines.Count)));

    private View Paired(Context context, Seq<(Option<int> Left, Option<int> Right)> rows)
        => new View.Stack(PhysicalAxis.Horizontal,
            Changed(Original, static hunk => hunk.Original, StyleState.Refused).Listed(context, rows.Map(static row => row.Left), Key.Map(static key => Seq(key))),
            View.Divider(PhysicalAxis.Horizontal),
            Changed(Modified, static hunk => hunk.Modified, StyleState.Good).Listed(context, rows.Map(static row => row.Right), Key.Map(static key => Seq(key)))) {
            Gap = Gap.Row,
        }.Grown;

    private Seq<(System.Range Original, System.Range Modified)> Edges(int originals, int modifieds)
        => toSeq(Hunks
                .Map(hunk => (Original: CodeView.Bounded(hunk.Original, originals), Modified: CodeView.Bounded(hunk.Modified, modifieds)))
                .OrderBy(static hunk => hunk.Original.Start.Value)
                .ThenBy(static hunk => hunk.Modified.Start.Value))
            .Scan((Original: 0..0, Modified: 0..0), static (before, hunk) => (After(before.Original, hunk.Original), After(before.Modified, hunk.Modified)))
            .Add((originals..originals, modifieds..modifieds)).Strict();

    private static Seq<(Option<int> Left, Option<int> Right)> Aligned(Seq<(System.Range Original, System.Range Modified)> edges)
        => toSeq(edges.AsEnumerable().Pairwise(static (before, after) => Matched(before.Original.End..after.Original.Start, before.Modified.End..after.Modified.Start) + Matched(after.Original, after.Modified))).Flatten().Strict();

    private static System.Range After(System.Range before, System.Range hunk) => int.Max(before.End.Value, hunk.Start.Value)..int.Max(before.End.Value, hunk.End.Value);

    private static Seq<(Option<int> Left, Option<int> Right)> Matched(System.Range left, System.Range right)
        => toSeq(CodeView.Spanned(left).Map(static line => Some(line)).ZipLongest(CodeView.Spanned(right).Map(static line => Some(line)), static (from, to) => (Left: from, Right: to)));

    private CodeView Changed(CodeView side, Func<(System.Range Original, System.Range Modified), System.Range> lines, StyleState change)
        => side with { Marks = side.Marks + Hunks.Bind(hunk => CodeView.Spanned(CodeView.Bounded(lines(hunk), side.Lines.Count))).Map(line => new LineMark(line) { States = [change] }) };
}
