using System.Globalization;
using BitFaster.Caching.Lru;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using SkiaSharp;
using Topten.RichTextKit;

namespace Rasm.Skia.Controls.SourceCode;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LineMark(int Line) {
    public Option<System.Range> Range { get; init; }
    public Option<StyleRole> Role { get; init; }
    public HashSet<StyleState> States { get; init; }
    public Option<StyleRole> Glyph { get; init; }
    public Option<string> Help { get; init; }
}

internal sealed record CodeRows(View.List List, Func<float, Func<Key, float>> Estimate, Func<float> Extent) {
    internal View Row(Key key) => new View.Layers(List.Element(key)) { Behavior = List.Behavior }.Stretched(PhysicalAxis.Horizontal);
}

public sealed record CodeView(Seq<string> Lines) : View.Component {

    // --- [STATE]

    private sealed record Structure(HashMap<int, Seq<LineMark>> Marks, HashMap<int, int> Folds, HashMap<int, int> Hidden, Seq<Key> Keys) {
        internal bool HasGlyphs { get; } = Marks.Values.Any(static marks => marks.Exists(static mark => mark.Glyph.IsSome));
    }

    private static readonly FastConcurrentLru<(int Count, Seq<LineMark> Marks, Seq<System.Range> Folds, HashSet<Key> Closed, Option<int> Target), Structure> s_structures = new(capacity: 32);

    public Func<string, Seq<Span>> Tokens { get; init; } = static line => [line];
    public Seq<LineMark> Marks { get; init; }
    public Func<int, Seq<LineMark>> MarksAt { get; init; } = static _ => [];
    public Search Find { get; init; } = Search.Everything;
    public Seq<System.Range> Folds { get; init; }
    public Option<Bound<HashSet<Key>>> Closed { get; init; }
    public Option<Bound<Selection>> Chosen { get; init; }
    public Option<Bound<TextSelection>> SelectedText { get; init; }
    public Option<Func<Key, IO<Unit>>> Activated { get; init; }
    public Option<Func<Option<Key>, IO<Unit>>> Hovered { get; init; }
    public Option<Key> Anchor { get; init; }
    public bool Wrap { get; init; }
    public bool Numbered { get; init; } = true;
    public int TabSize { get; init; } = 4;
    public TextDirection Direction { get; init; } = TextDirection.LTR;

    public TextFlow Flow => TextFlow.Of(Lines);

    // --- [STRUCTURE]

    public static Key LineKey(int line) => Grips.Keyed(int.Max(0, line));

    private Structure Structured()
        => s_structures.GetOrAdd((Lines.Count, Marks, Folds, Folds.IsEmpty ? [] : Closed.Bind(static binding => binding.Value).IfNone([]),
            Folds.IsEmpty ? None : Anchor.Bind(LineOf)), static source => {
                HashMap<int, int> folds = toHashMap(source.Folds.AsEnumerable().Select(fold => SourceText.Bounded(fold, source.Count))
                    .Where(static fold => fold.End.Value - fold.Start.Value > 1)
                    .GroupBy(static fold => fold.Start.Value).Select(static group => (group.Key, group.Max(static fold => fold.End.Value))));
                HashMap<int, int> hidden = folds.Filter((start, end) => source.Closed.Contains(LineKey(start)) && !source.Target.Exists(line => line > start && line < end));
                return new(toHashMap(source.Marks.AsEnumerable().Where(mark => mark.Line >= 0 && mark.Line < source.Count)
                    .GroupBy(static mark => mark.Line).Select(static group => (group.Key, toSeq(group).Strict()))), folds, hidden,
                    SourceText.Outside(toSeq(hidden.AsIterable().Select(static fold => (fold.Key + 1)..fold.Value)), source.Count).Map(LineKey).Strict());
            });

    private Option<int> LineOf(Key key)
        => key is Key.Ordinal { Index: var index } && index < Lines.Count ? Some((int)index) : None;

    // --- [DRAWING]

    public override View Drawn(Context context) => Panned(Rowed(context, Structured().Keys), None, None);

    internal View Panned(CodeRows rows, Option<Key> follows, Option<float> extent) {
        View vertical = new Scroll(PhysicalAxis.Vertical, rows.List with {
            Estimate = Wrap ? Some(rows.Estimate(0f)) : None,
            Extent = extent.Map<Metric>(static height => new Metric.Points(height)),
            VariableExtent = Wrap || extent.IsNone,
        }) { Follows = Shared(PhysicalAxis.Vertical) }.Grown();
        return Wrap ? vertical : new Scroll(PhysicalAxis.Horizontal, vertical) { Follows = Shared(PhysicalAxis.Horizontal) }.Grown();

        Option<Seq<Key>> Shared(PhysicalAxis axis) => follows.Map(key => Seq(key, Grips.Keyed(axis.Key)));
    }

    internal CodeRows Rowed(Context context, Seq<Key> keys, Option<Func<Option<int>, (Seq<View> Before, Seq<View> After)>> beside = default) {
        Structure structure = Structured();
        CultureInfo culture = context.Format.Culture;
        Func<Option<int>, Seq<View>> numbers = Numbering(culture);
        Option<(TextFlow Flow, Bound<TextSelection> Bound)> selecting = SelectedText.Map(bound => (Flow, bound));
        Lift lift = Lift.Text(key => LineOf(key).Map(at => Lines[at]));
        Part.Choose choose = new(keys.Filter(key => LineOf(key).IsSome).Strict(), Chosen) {
            Anchor = Anchor.Filter(key => keys.Position(key).IsSome),
            Activated = Activated,
            Hovered = Hovered,
            Lifted = lift.Payload,
        };
        StyleSheet face = SourceText.Faced(StyleRole.Line, new TextFace { Direction = Direction, Tab = TabSize });
        StyleSheet styles = context.Enclosing.Map(static cascade => cascade.Sheet).IfNone(context.Theme.Sheet);
        List list = choose.Listed(PhysicalAxis.Vertical, key => LineOf(key).Map(Line).IfNone(static () => new Layers {
            Style = new(StyleRole.Gutter),
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        }));
        return new(list with { Keys = keys, Anchor = choose.Anchor || Selection.Of(Chosen).Lead, Behavior = list.Behavior with { Lift = lift } }, Estimate,
            () => Lines.IsEmpty ? 0f : context.Measure(Line(0), Some(new SKSize(context.Width, float.PositiveInfinity))).Height);

        Func<Key, float> Estimate(float reserved) {
            float padding = 2f * context.Theme.Points(Gap.Row);
            LineGeometry geometry = LineGeometry.Measure(context, TypeRole.Code,
                reserved + padding + Gutter(None, [], selected: false).Map(gutter => context.Measure(gutter).Width).IfNone(0f), padding);
            return key => geometry.Height(LineOf(key).Map(at => Lines[at].Length).IfNone(0));
        }

        Option<IO<Unit>> Toggled(Key key) => Closed.Filter(static closed => closed.Settable).Map(closed =>
            closed.Edited(new Edit<HashSet<Key>>(EditPhase.Commit, held => held.SymmetricExcept([key])) { Value = closed.Value.IfNone([]) }));

        View Line(int at) {
            Key key = LineKey(at);
            string source = Lines[at];
            Seq<LineMark> marks = (structure.Marks.Find(at).IfNone([]) + MarksAt(at)).Strict();
            Option<int> hidden = structure.Hidden.Find(at).Map(end => end - at - 1);
            Option<IO<Unit>> toggle = Toggled(key);
            (Seq<Span> spans, StyleSheet painted) = SourceText.Marked(source, Tokens(source), Find, styles, culture, marks.Choose(static mark =>
                (mark.Range || mark.Role.Map(static _ => System.Range.All)).Map(range => (range, mark.Role, mark.States))));
            Option<string> help = Accessible.Joined(marks.Choose(static mark => mark.Help));
            Text text = new(spans) { Key = new Key.Named(nameof(Text)).Under(key), Role = TypeRole.Code, MaxLines = Wrap ? None : Some(1) };
            return new Flex(PhysicalAxis.Horizontal, [
                .. Gutter(at, marks, Selection.Of(Chosen).Holds(key)).ToSeq(),
                selecting.Map(held => held.Flow.Selectable(text, at, held.Bound)).IfNone(text).Stretched(PhysicalAxis.Horizontal),
                .. hidden.Map<View>(count => new Text(string.Create(culture, $"\u2026 +{count}")) {
                    Style = new(StyleRole.Badge),
                    Behavior = Behavior.None with { Part = toggle.Map(static run => (Part)new Part.Press(_ => run)) },
                    Spoken = Accessible.Derived with { Role = toggle.IsSome ? AccessRole.Button : AccessRole.Text },
                }).ToSeq(),
            ]) {
                Style = new(StyleRole.Line) {
                    States = toHashSet(marks.Filter(static mark => mark.Range.IsNone).Bind(static mark => toSeq(mark.States))),
                    Rules = face.Combine(painted),
                },
                Gap = Gap.Row,
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                Behavior = Behavior.None with { Help = help.Map<View>(static note => new Text(note)) },
                Spoken = Accessible.Derived with { Help = help },
            };
        }

        Option<View> Gutter(Option<int> line, Seq<LineMark> marks, bool selected) {
            (Seq<View> before, Seq<View> after) = beside.Map(sides => sides(line)).IfNone(([], []));
            Seq<View> items = before + numbers(line) + after
                + (structure.HasGlyphs ? Seq(marks.Find(static mark => mark.Glyph.IsSome)
                    .Map(static mark => (View)new Layers { Style = new(mark.Glyph) { States = mark.States } })
                    .IfNone(static () => new Layers { Style = new(StyleRole.Status) { Opacity = Fraction.MinValue } })) : [])
                + (structure.Folds.IsEmpty ? [] : Seq(line.Filter(structure.Folds.ContainsKey).Map(at => DisclosureState.Of(structure.Hidden.Find(at).IsNone)
                    .Drawn(Toggled(LineKey(at)), LineKey(at), (at + 1).ToString(culture))).IfNone(DisclosureState.Spacer)));
            return items.IsEmpty ? None : new Flex(PhysicalAxis.Horizontal, items) {
                Style = new(StyleRole.Gutter) { States = selected ? [StyleState.Chosen] : [] },
                BoxSizing = new(Sizing.Content, Sizing.Fill) { Sticks = Wrap ? None : Some(PhysicalAxis.Horizontal) },
            };
        }
    }

    // --- [NUMBERS]

    internal Func<Option<int>, Seq<View>> Numbering(CultureInfo culture) {
        Func<Option<int>, View> number = Numbers(Lines.Count, culture);
        return line => Numbered ? [number(line.Map(static at => at + 1))] : [];
    }

    internal static Func<Option<int>, View> Numbers(int count, CultureInfo culture) {
        View widest = new Text(count.ToString(culture)) { Style = Look.None with { Opacity = Fraction.MinValue } };
        return number => new Layers(widest,
            new Flex(PhysicalAxis.Horizontal, number.Map(at => (View)new Text(at.ToString(culture))).ToSeq()) { Align = UnitPoint.Trailing }.Grown());
    }
}
