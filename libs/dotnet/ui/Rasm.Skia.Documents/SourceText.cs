using System.Globalization;
using System.Runtime.CompilerServices;
using Meziantou.Framework;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;
using Rasm.Traversals;
using Rasm.Typography;
using Rasm.Unicode;
using SuperLinq;

namespace Rasm.Skia.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record TextView(string Source, TextDirection Direction) : View.Component {
    public Seq<LineMark> Marks { get; init; }
    public Func<int, Seq<LineMark>> MarksAt { get; init; } = static _ => [];
    public Option<Bound<HashSet<Key>>> Closed { get; init; }
    public Search Find { get; init; } = Search.Everything;
    public Option<Bound<string>> Query { get; init; }
    public bool Searchable { get; init; } = true;
    public Option<Bound<TextSelection>> Selection { get; init; }
    public Option<Key> Anchor { get; init; }
    public int TabSize { get; init; } = 4;

    internal abstract SourceText Parts { get; }
    public static Key LineKey(int line) => new Key.Ordinal((uint)int.Max(0, line));
    public string PlainText() => Parts.Content;
    public Key KeyAt(int offset) => LineKey(Parts.PartAt(offset));
    public Seq<System.Range> Matches(Search find, CultureInfo culture) => Parts.Matches(find, culture);
}

internal sealed class SourceText(string content, Seq<(int Start, int End)> parts) {
    private static readonly ConditionalWeakTable<string, SourceText> s_files = [];

    internal string Content { get; } = content;
    internal int Count => parts.Count;
    internal Interaction.Choose Lines => field ??= Folding.Shown(Count, [], TextView.LineKey);

    internal string Scripts => field ??= string.Concat(Content.EnumerateRunes().Where(static rune => !rune.IsAscii)
        .DistinctBy(static rune => UnicodeBlocks.GetBlock(rune)).Select(static rune => rune.ToString()).Prepend("0"));

    internal string this[int part] => Content[parts[part].Start..parts[part].End];

    internal static SourceText Of(string source)
        => s_files.GetValue(source, static file => new(file, toSeq(SuperEnumerable.Generate(TextBoundaries.ParagraphAt(file, 0),
            line => TextBoundaries.ParagraphAt(file, line.End + (file.AsSpan(line.End).StartsWith("\r\n", StringComparison.Ordinal) ? 2 : 1)))
            .TakeUntil(line => line.End == file.Length)).Strict()));

    internal static SourceText Of(Seq<string> parts)
        => new(string.Join('\n', parts.AsEnumerable()),
            parts.Offsets(0, static (at, part) => at + part.Length + 1, static (part, at) => (Start: at, End: at + part.Length)).Strict());

    // --- [PLACES]

    internal int Length(int part) => parts[part].End - parts[part].Start;
    internal int PartAt(int offset) => int.Max(0, Sequences.LowerBound(0, Count, line => parts[line].Start > offset) - 1);

    internal System.Range Bounded(System.Range range) {
        int start = int.Clamp(range.Start.GetOffset(Count), 0, Count);
        return start..int.Clamp(range.End.GetOffset(Count), start, Count);
    }

    internal Seq<System.Range> Matches(Search find, CultureInfo culture)
        => find.Terms.IsEmpty ? [] : toSeq(Range(0, Count)).Bind(part => Matches(part, find, culture)).Strict();

    internal Seq<System.Range> Matches(int part, Search find, CultureInfo culture) {
        string text = this[part];
        Seq<System.Range> hits = find.Ranges(text, culture);
        int start = parts[part].Start;
        Seq<int> stops = hits.IsEmpty ? [] : TextBoundaries.Graphemes(text);
        return hits.Map(hit => TextBoundaries.Covering(stops, hit)).Distinct().Map(hit => (start + hit.Start.Value)..(start + hit.End.Value));
    }

    // --- [SELECTION]

    internal static Option<TextSelection> Active(Bound<TextSelection> bound)
        => bound.Value.Filter(static held => held.Range.End > 0 || held.Affinity is CaretAffinity.Trailing);

    internal Option<int> Caret(Option<Bound<TextSelection>> selection) => selection.Bind(Active).Filter(_ => Count > 0).Map(held => PartAt(held.Focus));

    internal Option<IO<Unit>> Reached(Option<Bound<TextSelection>> selection, int part, bool whole = false)
        => selection.Filter(static bound => bound.Settable).Map(bound => bound.Write(EditPhase.Commit,
            new TextSelection(Content, whole ? parts[part].Start : parts[part].End, parts[part].End) { Affinity = CaretAffinity.Trailing }));

    internal View.Text Selectable(View.Text text, int part, Option<Bound<TextSelection>> selection)
        => selection.Map(bound => text with {
            Behavior = text.Behavior with { Interaction = new Interaction.Select(bound) { Start = parts[part].Start } },
        }).IfNone(text);
}

internal sealed record Folding(HashMap<int, int> Folds, HashMap<int, int> Closed, Func<int, Option<IO<Unit>>> Toggle) {
    internal static Interaction.Choose Shown(int count, HashMap<int, int> closed, Func<int, Key> key)
        => new(toSeq(SuperEnumerable.Generate(0, row => closed.Find(row).IfNone(row + 1)).TakeWhile(row => row < count).Select(key)).Strict());
}

internal sealed class Reader(BuildContext context, Key owner, TextView view) {
    private static readonly Messages s_words = Messages.Of(typeof(CodeView).Assembly);
    private readonly Option<Bound<SessionLayout>> _layout = context.Layout.Filter(static held => held.Settable);

    private Lazy<Option<Bound<string>>> Query => field ??= new(() => view.Query || (view.Searchable
        ? _layout.Map(layout => layout.Query(new Key.Named(nameof(Find)).Under(owner)) with { Name = Say("Find") }) : None));
    internal CultureInfo Culture => context.Format.Culture;
    internal Search Find => field ??= Query.Value.Bind(static held => held.Value).Filter(static text => text.AsSpan().ContainsAnyExcept('*'))
        .Map(text => new Search(view.Find.Terms.Add(text))).IfNone(view.Find);

    internal string Say(string text, params Seq<(string Name, MessageValue Value)> arguments) => s_words.Write(Culture, text, arguments);

    // --- [TEXT]

    internal Option<Bound<TextSelection>> Selecting(Option<Bound<TextSelection>> stated, string content, string side = nameof(TextSelection))
        => (stated || _layout.Map(layout => layout.Selected(new Key.Named(side).Under(owner), content))).Map(bound => bound with {
            Value = bound.Value.Filter(held => string.Equals(held.Text, content, StringComparison.Ordinal)) || Some(new TextSelection(content, 0, 0)),
        });

    internal (Seq<Span> Spans, HashSet<StyleState> States, Option<string> Help) Written(string source, Seq<Span> spans, Seq<LineMark> marks, Seq<string> notes = default)
        => (Find.Marked(source, string.Equals(string.Concat(spans.Map(static span => span.Text)), source, StringComparison.Ordinal) ? spans : [source],
                marks.Choose(static mark => (mark.Range || mark.Role.Map(static _ => System.Range.All)).Map(at => (at, mark.Role, mark.States))).Strict(), Culture),
            toHashSet(marks.Filter(static mark => mark.Range.IsNone).Bind(static mark => toSeq(mark.States))),
            AccessibilityProperties.Joined(notes + marks.Choose(static mark => mark.Help)));

    // --- [FOLDS]

    internal Folding Folded(HashMap<int, int> folds, Func<int, Key> keyOf, Option<Bound<HashSet<Key>>> stated, Option<int> seen, Func<int, Option<IO<Unit>>> leaves, bool starts = false) {
        HashSet<Key> turned = stated.Match(Some: static bound => bound.Value, None: () => _layout.Bind(static layout => layout.Value).Map(static held => held.Unfolded)).IfNone([]);
        return new(folds, folds.Filter((row, end) => Closes(row) && !Holds(row, end)), row => folds.Find(row).Bind(end => Holds(row, end)
            ? leaves(row).Map(move => (Closes(row) ? unitIO : Turn(row).IfNone(unitIO)) >> move) : Turn(row)));

        Key Named(int row) => stated.IsSome ? keyOf(row) : keyOf(row).Under(owner);
        bool Closes(int row) => turned.Contains(Named(row)) != starts;
        bool Holds(int row, int end) => seen.Exists(at => at > row && at < end);

        Option<IO<Unit>> Turn(int row) => stated.Match(
            Some: bound => bound.Settable
                ? Some(bound.Edited(new Edit<HashSet<Key>>(EditPhase.Commit, held => held.SymmetricExcept([Named(row)])) { Value = turned })) : None,
            None: () => _layout.Map(layout => layout.Unfolded(Named(row)).Write(EditPhase.Commit, !turned.Contains(Named(row)))));
    }

    internal static Seq<View> Chevron(Folding folding, int row, Func<int, Option<string>> label)
        => folding.Folds.IsEmpty ? [] : [Buttons.Disclosure(folding.Folds.Find(row).Map(_ => folding.Closed.Find(row).IsNone), folding.Toggle(row),
            label: folding.Folds.Find(row).Bind(end => label(end - row)))];

    internal Seq<View> Hidden(Folding folding, int row)
        => folding.Closed.Find(row).Map(end => Badge($"\u2026 +{Culture.Figure(end - row - 1)}", folding.Toggle(row), Say("Lines.Hidden", ("count", end - row - 1)))).ToSeq();

    internal static View Badge(string text, Option<IO<Unit>> run, Option<string> label)
        => Buttons.Pressable([new View.Text(text) { MaxLines = 1 }], run.Map<Interaction>(static act => new Interaction.Press(_ => act)), new() { Label = label }, role: StyleRole.Badge);

    // --- [SEARCH]

    internal View Searched(View body, SourceText text, Option<Bound<TextSelection>> selection)
        => Searched(body, () => context.Remembered((text, Find, Culture), static given => given.text.Matches(given.Find, given.Culture)),
            at => (selection, at, 0), selection.Bind(static bound => bound.Value).Map(static held => held.Range).IfNone((0, 0)));

    internal static Option<T> Adjacent<T>(Seq<T> items, int index) => index < 0 ? items.Last : index == items.Count ? items.Head : items.At(index);

    internal View Searched<T>(View body, Func<Seq<T>> matches, Func<T, (Option<Bound<TextSelection>> Into, System.Range At, int Order)> locate,
        (int Start, int End) cursor, Seq<View> beside = default) => Query.Value.Map(query => {
            Seq<T> hits = matches();
            int first = Sequences.LowerBound(0, hits.Count, index => Compare(index, cursor.Start) >= 0);
            Option<int> current = toSeq(Range(first, hits.Count - first)).TakeWhile(index => Compare(index, cursor.Start) is 0)
                .Find(index => locate(hits[index]).At.End.Value == cursor.End);
            int next = current.Map(static at => at + 1).IfNone(() => Sequences.LowerBound(first, hits.Count, index => Compare(index, cursor.End) >= 0));
            return new View.Flex(PhysicalAxis.Vertical, new View.Flex(PhysicalAxis.Horizontal, [
                new TextField(query) { Kind = ControlKind.Search, Submitted = Some<Func<string, IO<Unit>>>(_ => Step(1).IfNone(unitIO)) }.Stretched(PhysicalAxis.Horizontal),
            .. query.Value.Exists(static text => text.Length > 0) ? Counted().Cons(Steps("Find.Previous", "Find.Next", Step)) : [],
            .. beside,
        ]) {
                Style = StyleRole.Toolbar,
                Align = UnitPoint.Center,
                Width = Sizing.Fill,
                Accessibility = new() { Role = AccessibilityRole.Toolbar, Label = Say("Find") },
            }, body) { Gap = Gap.Row }.Grown();

            int Compare(int index, int offset) => locate(hits[index]) switch {
                (_, var at, 0) => at.Start.Value.CompareTo(offset),
                (_, _, var order) => order,
            };

            View Counted() => new View.Text(current.Map(at => Say("Find.At", ("index", at + 1), ("count", hits.Count))).IfNone(() => Say("Find.Count", ("count", hits.Count)))) {
                Role = TypeRole.Note,
                Accessibility = new() { Role = AccessibilityRole.Status, Live = LiveRegion.Polite },
            };

            Option<IO<Unit>> Step(int direction)
                => from hit in Adjacent(hits, direction > 0 ? next : current.IfNone(next) - 1).Map(locate)
                   from bound in hit.Into
                   where bound.Settable
                   from held in bound.Value
                   select bound.Write(EditPhase.Commit, held.WithRange(hit.At.Start.Value, hit.At.End.Value, CaretAffinity.Trailing));
        }).IfNone(body);

    internal Seq<View> Steps(string previous, string next, Func<int, Option<IO<Unit>>> step)
        => Seq((Label: previous, By: -1), (Label: next, By: 1)).Map<View>(way => Buttons.Pressable(
            [new View.Layers { Style = ElementStyle.Styled(StyleRole.Chevron, new ViewStyle { Turn = 90f * way.By }) }],
            step(way.By).Map<Interaction>(static run => new Interaction.Press(_ => run)), new() { Label = Say(way.Label) })).Strict();
}
