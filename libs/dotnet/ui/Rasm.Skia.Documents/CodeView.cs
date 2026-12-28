using System.ComponentModel;
using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;
using Rasm.Typography;
using Rasm.Unicode;
using SkiaSharp;

namespace Rasm.Skia.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A mark on a line of a file, counted from 0, or on a part of a page by the number KeyAt gives")]
public sealed record LineMark(int Line) {
    [Description("Part of the line it covers. Without one its states color the whole line")]
    public Option<System.Range> Range { get; init; }
    public Option<StyleRole> Role { get; init; }
    public HashSet<StyleState> States { get; init; }
    [Description("Drawn beside the number of the line")]
    public Option<StyleRole> Glyph { get; init; }
    public Option<string> Help { get; init; }

    internal static HashMap<int, Seq<LineMark>> ByLine(Seq<LineMark> marks)
        => toHashMap(marks.AsEnumerable().GroupBy(static mark => mark.Line).Select(static group => (group.Key, toSeq(group).Strict())));
}

[Description("Shows a file with line numbers. It can be searched, folded, selected and copied, and lays out only the lines in sight")]
public sealed record CodeView(string Source) : View.Component {
    [Description("Styles a line, given its number from 0 and its text")]
    public Func<int, string, Seq<Span>> Tokens { get; init; } = static (_, line) => [line];
    public Seq<LineMark> Marks { get; init; }
    [Description("Marks worked out for a line as it comes in sight")]
    public Func<int, Seq<LineMark>> MarksAt { get; init; } = static _ => [];
    [Description("Lines that fold under the first of them")]
    public Seq<System.Range> Folds { get; init; }
    [Description("First lines of the folds that are closed. Without it the session keeps them")]
    public Option<Bound<HashSet<Key>>> Closed { get; init; }

    // --- [FINDING]

    public Search Find { get; init; } = Search.Everything;
    [Description("Words typed into a field above the lines, found together with Find. Without it the session keeps them")]
    public Option<Bound<string>> Query { get; init; }
    [Description("Whether the field stands there without a Query of the caller's")]
    public bool Searchable { get; init; } = true;

    // --- [CHOOSING]

    [Description("Text a person selects and copies, as the file holds it. Without it the session keeps the place")]
    public Option<Bound<TextSelection>> Selection { get; init; }
    [Description("Whole lines a person chooses, by LineKey")]
    public Option<Bound<Selection>> Chosen { get; init; }
    public Option<Func<Key, IO<Unit>>> Activated { get; init; }
    public Option<Func<Option<Key>, IO<Unit>>> Hovered { get; init; }
    [Description("Line to scroll to, by LineKey, out of any fold it is in")]
    public Option<Key> Anchor { get; init; }

    // --- [DRAWING]

    public bool Wrap { get; init; }
    public bool Numbered { get; init; } = true;
    public int TabSize { get; init; } = 4;
    [Description("Direction of a line. In one from left to right, a comment that opens in Persian, Arabic or Hebrew still reads from right to left")]
    public TextDirection Direction { get; init; } = TextDirection.LeftToRight;

    public static implicit operator CodeView(string source) => new(source);

    public static Key LineKey(int line) => new Key.Ordinal((uint)int.Max(0, line));

    public Key KeyAt(int offset) => LineKey(SourceText.Of(Source).PartAt(offset));

    [Description("Every place the words stand, folded lines included, as ranges a selection takes")]
    public Seq<System.Range> Matches(Search find, CultureInfo culture) => SourceText.Of(Source).Matches(find, culture);

    public override View Build(BuildContext context) {
        Reader reader = new(context, Key.IfNone(static () => new Key.Named(nameof(CodeView))), Find, Query, Searchable);
        CodeLines lines = new(this, context, reader, reader.Selecting(Selection, Source));
        HashMap<int, int> folds = context.Remembered((lines.Source, Folds), static given => toHashMap(given.Folds.AsEnumerable().Select(given.Source.Bounded)
            .Where(static fold => fold.End.Value - fold.Start.Value > 1)
            .GroupBy(static fold => fold.Start.Value).Select(static group => (group.Key, group.Max(static fold => fold.End.Value)))));
        Option<int> seen = lines.Anchor || lines.Caret;
        Folding folding = reader.Folded(folds, LineKey, Closed, seen, row => lines.Source.Reached(lines.Selection, row));
        Interaction.Choose rows = context.Remembered((lines.Source, folding.Closed),
            static given => new Interaction.Choose(Folding.Shown(given.Source.Count, given.Closed).Map(LineKey).Strict()));
        List list = lines.Choosing(rows, seen.Map(LineKey)).Listed(PhysicalAxis.Vertical, key => lines.LineOf(key).Map(at =>
            lines.Drawn(at, Numbered ? [Some(at)] : [], chevron: lines.Chevron(folding, at, at), after: reader.Hidden(folding, at))).IfNone(Empty));
        Func<Key, float> estimate = context.Remembered((lines.Source, Heights: lines.Heights(Numbered ? 1 : 0, 0f)),
            static given => new Func<Key, float>(key => key is Key.Ordinal { Index: var at } ? given.Heights(given.Source[(int)at]) : 0f));
        return reader.Searched(lines.Scrolled(list with { Behavior = list.Behavior with { Lift = lines.Lift } }, estimate), reader.Found(lines.Source, lines.Selection));
    }
}

[Description("Lines of one file as rows, for a file alone and for each side of a comparison")]
internal sealed class CodeLines(CodeView view, BuildContext context, Reader reader, Option<Bound<TextSelection>> selection) {
    private static readonly StyleRole s_rightToLeft = new();
    private static readonly Func<(TextDirection Direction, int Tab), StyleSheet> s_sheets = memoUnsafe<(TextDirection Direction, int Tab), StyleSheet>(static given => new([
        (StyleRole.Line, ViewStyle.Empty with { TextStyle = new TextStyle { Direction = given.Direction, Tab = given.Tab } }),
        (s_rightToLeft, ViewStyle.Empty with { TextStyle = new TextStyle { Direction = TextDirection.RightToLeft } }),
    ]));

    private readonly HashMap<int, Seq<LineMark>> _marks = context.Remembered(view.Marks, LineMark.ByLine);
    private readonly bool _glyphs = view.Marks.Exists(static mark => mark.Glyph.IsSome);

    internal SourceText Source { get; } = context.Remembered(view.Source, SourceText.Of);
    internal Option<Bound<TextSelection>> Selection => selection;
    internal Option<int> Anchor => view.Anchor.Bind(LineOf);
    internal Option<int> Caret => selection.Bind(static bound => bound.Value).Filter(static held => held.Range.End > 0).Map(held => Source.PartAt(held.Focus));
    internal Lift Lift => Lift.Text(key => LineOf(key).Map(at => Source[at]));
    private float Figures => field is 0f ? field = float.Ceiling(context.Measure(new View.Text(reader.Culture.Figure(Source.Count)) { Role = TypeRole.Note }).Width) : field;

    internal Option<int> LineOf(Key key) => key is Key.Ordinal { Index: var line } && line < Source.Count ? Some((int)line) : None;

    internal Interaction.Choose Choosing(Interaction.Choose rows, Option<Key> anchor = default)
        => rows with { Chosen = view.Chosen, Activated = view.Activated, Hovered = view.Hovered, Anchor = anchor };

    // --- [ROWS]

    internal View Drawn(int at, Seq<Option<int>> numbers, Seq<LineMark> changes = default, Option<string> label = default, Seq<View> chevron = default, Seq<View> after = default) {
        string source = Source[at];
        Seq<LineMark> marks = (_marks.Find(at).IfNone([]) + view.MarksAt(at) + changes).Strict();
        Option<string> help = AccessibilityProperties.Joined(marks.Choose(static mark => mark.Help));
        Seq<View> gutter = numbers.Map<View>(number => new View.Text(string.Concat(number.Map(line => reader.Culture.Figure(line + 1)).ToSeq())) {
            Role = TypeRole.Note,
            Alignment = TextAlignment.End,
            Width = new Sizing.Fixed(new StyleLength(Figures)),
        }) + (_glyphs ? Seq<View>(new View.Layers {
            Style = marks.Find(static mark => mark.Glyph.IsSome).Match(
            Some: static mark => new ElementStyle(mark.Glyph) { States = mark.States },
            None: static () => new ElementStyle(StyleRole.Status) { Opacity = Fraction.MinValue })
        }) : []) + chevron;
        return new View.Flex(PhysicalAxis.Horizontal, [
            .. gutter.IsEmpty ? Seq<View>() : [new View.Flex(PhysicalAxis.Horizontal, gutter) {
                Style = new(StyleRole.Gutter) { States = Interactions.Selection.Of(view.Chosen).Holds(CodeView.LineKey(at)) ? [StyleState.Chosen] : [] },
                BoxSizing = new(Sizing.Content, Sizing.Fill) { Sticks = view.Wrap ? None : Some(PhysicalAxis.Horizontal) },
            }],
            Source.Selectable(new View.Text(reader.Written(source, Isolated(view.Tokens(at, source)), marks)) { Role = TypeRole.Code, MaxLines = view.Wrap ? None : Some(1) }, at, selection)
                .Stretched(PhysicalAxis.Horizontal),
            .. after,
        ]) {
            Style = new(StyleRole.Line) {
                States = toHashSet(marks.Filter(static mark => mark.Range.IsNone).Bind(static mark => toSeq(mark.States))),
                Rules = s_sheets((view.Direction, view.TabSize)),
            },
            Gap = Gap.Row,
            Width = Sizing.Fill,
            Behavior = Behavior.None with { Help = help.Map<View>(static note => new View.Text(note)) },
            Accessibility = new() { Label = label.IfNone(() => reader.Say("Line", ("line", at + 1))), Value = source, Help = help },
        };
    }

    [Description("A comment that opens in a script from right to left reads that way as a whole, after the marks that open it")]
    private Seq<Span> Isolated(Seq<Span> spans)
        => view.Direction is not TextDirection.LeftToRight ? spans : spans.Bind(static span => span.Text.AsSpan().IndexOfAnyInRange('\u0590', '\u08ff') switch {
            >= 0 and var first when new Bidi(span.Text, CultureInfo.InvariantCulture).ParagraphDirection(0) is TextDirection.RightToLeft => Seq(
                span with { Text = span.Text[..first] },
                span with { Text = span.Text[first..], Role = span.Role.Map(s_rightToLeft.Over).IfNone(s_rightToLeft) }),
            _ => Seq(span),
        });

    [Description("A row that is chosen, activated or pointed at by itself, where its list holds the lines of two files")]
    internal View Choosable(View row, int at)
        => view.Chosen.IsNone && view.Activated.IsNone && view.Hovered.IsNone ? row
            : Choosing(Source.Lines).Drawn(mark => new View.Layers(mark(row, CodeView.LineKey(at))) { Behavior = Behavior.None with { Lift = Lift } }.Stretched(PhysicalAxis.Horizontal));

    internal Seq<View> Chevron(Folding folding, int row, int line)
        => Reader.Chevron(folding, row, count => reader.Say("Lines", ("first", line + 1), ("last", line + count)));

    // --- [SCROLLING]

    internal Func<string, float> Heights(int numbers, float reserved) {
        float gap = 2f * context.Theme.Points(Gap.Row);
        return context.Remembered((Text: context.Heights(TypeRole.Code, reserved + numbers * Figures + 2f * gap), Gap: gap),
            static given => new Func<string, float>(line => given.Text(line) + given.Gap));
    }

    [Description("Lines that do not wrap share the height of the tallest script in the file, so that none is measured before it is in sight")]
    internal View Scrolled(View.List list, Func<Key, float> estimate, Option<Key> follows = default, Option<float> height = default) {
        View rows = new View.Scroll(PhysicalAxis.Vertical, view.Wrap ? list with { Estimate = estimate } : list with { Extent = new StyleLength(height.IfNone(Height)) }) {
            Follows = Shared(PhysicalAxis.Vertical),
        }.Grown();
        return view.Wrap ? rows : new View.Scroll(PhysicalAxis.Horizontal, rows) { Follows = Shared(PhysicalAxis.Horizontal) }.Grown();

        Option<Seq<Key>> Shared(PhysicalAxis axis) => follows.Map(key => Seq<Key>(key, new Key.Ordinal((uint)axis.Key)));
    }

    internal float Height()
        => context.Measure(new View.Flex(PhysicalAxis.Horizontal, new View.Text(Source.Scripts) { Role = TypeRole.Code, MaxLines = 1 }) { Style = StyleRole.Line },
            Some(new SKSize(float.PositiveInfinity, float.PositiveInfinity))).Height;
}
