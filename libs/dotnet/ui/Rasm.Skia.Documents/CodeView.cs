using Meziantou.Framework;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;
using Rasm.Typography;
using Rasm.Unicode;
using SkiaSharp;

namespace Rasm.Skia.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LineMark(int Line) {
    public Option<System.Range> Range { get; init; }
    public Option<StyleRole> Role { get; init; }
    public HashSet<StyleState> States { get; init; }
    public Option<StyleRole> Glyph { get; init; }
    public Option<string> Help { get; init; }

    internal static (ILookup<int, LineMark> Lines, Option<LineMark> Glyph) ByLine(Seq<LineMark> marks)
        => (marks.ToLookup(static mark => mark.Line), marks.Find(static mark => mark.Glyph.IsSome));
}

public sealed record CodeView(string Source) : TextView(Source, TextDirection.LeftToRight) {
    public Func<int, string, Seq<Span>> Tokens { get; init; } = static (_, line) => [line];
    public Seq<System.Range> Folds { get; init; }
    public Option<Bound<Selection>> Chosen { get; init; }
    public Option<Func<Key, IO<Unit>>> Activated { get; init; }
    public Option<Func<Option<Key>, IO<Unit>>> Hovered { get; init; }

    public bool Wrap { get; init; }
    public bool Numbered { get; init; } = true;

    public static implicit operator CodeView(string source) => new(source);

    internal override SourceText Parts => SourceText.Of(Source);

    public override View Build(BuildContext context) {
        Reader reader = new(context, Key.IfNone(static () => new Key.Named(nameof(CodeView))), this);
        CodeLines lines = new(this, context, reader, reader.Selecting(Selection, Source));
        HashMap<int, int> folds = context.Remembered((lines.Source, Folds), static given => toHashMap(given.Folds.AsEnumerable().Select(given.Source.Bounded)
            .Where(static fold => fold.End.Value - fold.Start.Value > 1)
            .GroupBy(static fold => fold.Start.Value).Select(static group => (group.Key, group.Max(static fold => fold.End.Value)))));
        Option<int> seen = lines.Anchor || lines.Caret;
        Folding folding = reader.Folded(folds, LineKey, Closed, seen, row => lines.Source.Reached(lines.TextSelection, row));
        Interaction.Choose rows = folding.Closed.IsEmpty ? lines.Source.Lines
            : context.Remembered((lines.Source, folding.Closed), static given => Folding.Shown(given.Source.Count, given.Closed, LineKey));
        List list = lines.Choosing(rows, seen.Map(LineKey)).Listed(PhysicalAxis.Vertical, key => lines.LineOf(key).Map(at => lines.Drawn(at, folding, at)).IfNone(Empty));
        return reader.Searched(lines.Scrolled(list with { Behavior = list.Behavior with { Lift = lines.Lift } }, folding, Estimate), lines.Source, lines.TextSelection);

        Func<Key, float> Estimate() => context.Remembered((lines.Source, Heights: lines.Heights(folding, 1, 0f)),
            static given => new Func<Key, float>(key => key is Key.Ordinal { Index: var at } ? given.Heights(given.Source[(int)at]) : 0f));
    }
}

internal sealed class CodeLines(CodeView view, BuildContext context, Reader reader, Option<Bound<TextSelection>> selection) {
    private static readonly StyleRole s_rightToLeft = new();

    private readonly StyleSheet _sheet = context.Remembered((view.Direction, view.TabSize), static given => new StyleSheet([
        (StyleRole.Line, ViewStyle.Empty with { TextStyle = new TextStyle { Direction = given.Direction, Tab = given.TabSize } }),
        (s_rightToLeft, ViewStyle.Empty with { TextStyle = new TextStyle { Direction = TextDirection.RightToLeft } }),
    ]));

    private readonly (ILookup<int, LineMark> Lines, Option<LineMark> Glyph) _marks = context.Remembered(view.Marks, LineMark.ByLine);

    internal SourceText Source { get; } = view.Parts;

    internal Option<Bound<TextSelection>> TextSelection => selection;
    internal Option<int> Anchor => view.Anchor.Bind(LineOf);
    internal Option<int> Caret => Source.Caret(selection);
    internal Lift Lift => Lift.Text(key => LineOf(key).Map(at => Source[at]));
    private float Figures => field is 0f ? field = float.Ceiling(context.Measure(new View.Text(reader.Culture.Figure(Source.Count)) { Role = TypeRole.Note }).Width) : field;

    internal Option<int> LineOf(Key key) => key is Key.Ordinal { Index: var line } && line < Source.Count ? Some((int)line) : None;

    internal Interaction.Choose Choosing(Interaction.Choose rows, Option<Key> anchor = default)
        => rows with { Chosen = view.Chosen, Activated = view.Activated, Hovered = view.Hovered, Anchor = anchor };

    // --- [ROWS]

    internal View Drawn(int at, Folding folding, int row, Seq<Option<int>> pair = default, Seq<LineMark> changes = default, Option<string> label = default, Seq<View> after = default) {
        string source = Source[at];
        Seq<LineMark> marks = (toSeq(_marks.Lines[at]) + view.MarksAt(at) + changes).Strict();
        (Seq<Span> spans, HashSet<StyleState> states, Option<string> help) = reader.Written(source, Isolated(view.Tokens(at, source)), marks);
        return new View.Flex(PhysicalAxis.Horizontal, [
            .. Gutter(at, pair.IsEmpty ? [Some(at)] : pair, marks.Find(static mark => mark.Glyph.IsSome),
                Reader.Chevron(folding, row, count => reader.Say("Lines", ("first", at + 1), ("last", at + count)))),
            Source.Selectable(new View.Text(spans) { Role = TypeRole.Code, MaxLines = view.Wrap ? None : Some(1) }, at, selection).Stretched(PhysicalAxis.Horizontal),
            .. reader.Hidden(folding, row), .. after,
        ]) {
            Style = new(StyleRole.Line) { States = states, Rules = _sheet },
            Gap = Gap.Row,
            Width = Sizing.Fill,
            Behavior = Behavior.None with { Help = help.Map<View>(static note => new View.Text(note)) },
            Accessibility = new() { Label = label.IfNone(() => reader.Say("Line", ("line", at + 1))), Value = source, Help = help },
        };
    }

    private Seq<View> Gutter(int at, Seq<Option<int>> numbers, Option<LineMark> glyph, Seq<View> chevron) {
        Seq<View> gutter = (view.Numbered ? numbers : []).Map(number => number.Map<View>(line => new View.Text(reader.Culture.Figure(line + 1)) {
            Role = TypeRole.Note, Alignment = TextAlignment.End,
        }).IfNone(View.Empty) with { Width = new Sizing.Fixed(new StyleLength(Figures)) }) + (_marks.Glyph.IsSome || glyph.IsSome ? Seq<View>(new View.Layers {
            Style = glyph.Map(static mark => new ElementStyle(mark.Glyph) { States = mark.States })
                .IfNone(static () => new ElementStyle(StyleRole.Status) { Opacity = Fraction.MinValue }),
        }) : []) + chevron;
        return gutter.IsEmpty ? [] : [new View.Flex(PhysicalAxis.Horizontal, gutter) {
            Style = new(StyleRole.Gutter) { States = Selection.Of(view.Chosen).Holds(TextView.LineKey(at)) ? [StyleState.Chosen] : [] },
            BoxSizing = new(Sizing.Content, Sizing.Fill) { Sticks = view.Wrap ? None : Some(PhysicalAxis.Horizontal) },
        }];
    }

    internal View Choosable(View row, int at)
        => view.Chosen.IsNone && view.Activated.IsNone && view.Hovered.IsNone ? row
            : Choosing(Source.Lines).Drawn(mark => new View.Layers(mark(row, TextView.LineKey(at))) { Behavior = Behavior.None with { Lift = Lift } }.Stretched(PhysicalAxis.Horizontal));

    private Seq<Span> Isolated(Seq<Span> spans)
        => view.Direction is not TextDirection.LeftToRight ? spans : spans.Bind(static span => {
            if (UnicodeBidi.GetParagraphLevel(span.Text) is 0) return Seq(span);
            int first = span.Text.EnumerateRunes().TakeWhile(static rune => UnicodeProperties.GetBidiClass(rune.Value)
                is not (UnicodeBidirectionalCategory.RightToLeft or UnicodeBidirectionalCategory.RightToLeftArabic)).Sum(static rune => rune.Utf16SequenceLength);
            Span isolated = span with { Text = span.Text[first..], Role = span.Role.Map(s_rightToLeft.Over).IfNone(s_rightToLeft) };
            return first is 0 ? Seq(isolated) : Seq(span with { Text = span.Text[..first] }, isolated);
        });

    // --- [SCROLLING]

    internal Func<string, float> Heights(Folding folding, int numbers, float reserved) {
        SKSize row = Measured(folding, numbers);
        return context.Remembered((Text: context.Heights(TypeRole.Code, reserved + row.Width), row.Height, Gap: 2f * context.Theme.Points(Gap.Row)),
            static given => new Func<string, float>(line => float.Max(given.Height, given.Text(line) + given.Gap)));
    }

    internal View Scrolled(View.List list, Folding folding, Func<Func<Key, float>> estimate, Option<Key> follows = default, Option<float> height = default) {
        View rows = new View.Scroll(PhysicalAxis.Vertical, view.Wrap ? list with { Estimate = estimate() } : list with { Extent = new StyleLength(height.IfNone(() => Measured(folding, 1).Height)) }) {
            Follows = Shared(PhysicalAxis.Vertical),
        }.Grown();
        return view.Wrap ? rows : new View.Scroll(PhysicalAxis.Horizontal, rows) { Follows = Shared(PhysicalAxis.Horizontal) }.Grown();

        Option<Seq<Key>> Shared(PhysicalAxis axis) => follows.Map(key => Seq(key, new Key.Ordinal((uint)axis.Key)));
    }

    internal SKSize Measured(Folding folding, int numbers)
        => context.Measure(new View.Flex(PhysicalAxis.Horizontal, [
            .. Gutter(Source.Count - 1, toSeq(Enumerable.Repeat(Some(Source.Count - 1), numbers)), _marks.Glyph, folding.Folds.IsEmpty ? [] : [Buttons.Disclosure(None)]),
            new View.Text(view.Wrap ? [] : [Source.Scripts]) { Role = TypeRole.Code, MaxLines = 1 },
        ]) { Style = new(StyleRole.Line) { Rules = _sheet }, Gap = Gap.Row }, Some(new SKSize(float.PositiveInfinity, float.PositiveInfinity)));
}
