using System.ComponentModel;
using System.Globalization;
using System.Text;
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

namespace Rasm.Skia.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class SourceText {
    private const int ScriptBlock = 7;

    private readonly int[] _starts;
    private readonly int[] _ends;

    internal string Content { get; }
    internal int Count => _starts.Length;
    internal string this[int part] => Content[_starts[part].._ends[part]];
    internal string Scripts => field ??= string.Concat(Content.EnumerateRunes().Where(static rune => !rune.IsAscii)
        .DistinctBy(static rune => rune.Value >> ScriptBlock).Select(static rune => rune.ToString()).Prepend("0"));
    internal Interaction.Choose Lines => field ??= new(toSeq(Range(0, Count)).Map(CodeView.LineKey).Strict());

    private SourceText(string content, Seq<(int Start, int End)> parts)
        => (Content, _starts, _ends) = (content, [.. parts.Map(static part => part.Start)], [.. parts.Map(static part => part.End)]);

    internal static SourceText Of(string file)
        => new(file, toSeq(LanguageExt.List.unfold(0, start => start > file.Length ? Option<((int Start, int End), int)>.None
            : file.AsSpan(start).IndexOfAny('\r', '\n') switch {
                < 0 => Some(((Start: start, End: file.Length), file.Length + 1)),
                var length => Some(((Start: start, End: start + length),
                    start + length + (file.AsSpan(start + length).StartsWith("\r\n", StringComparison.Ordinal) ? 2 : 1))),
            })).Strict());

    internal static SourceText Of(Seq<string> parts)
        => new(string.Join('\n', parts.AsEnumerable()),
            parts.Offsets(0, static (at, part) => at + part.Length + 1, static (part, at) => (Start: at, End: at + part.Length)).Strict());

    // --- [PLACES]

    internal int PartAt(int offset) => int.Clamp(_starts.UpperBound(offset) - 1, 0, int.Max(0, Count - 1));

    internal System.Range Bounded(System.Range parts) {
        int start = int.Clamp(parts.Start.GetOffset(Count), 0, Count);
        return start..int.Clamp(parts.End.GetOffset(Count), start, Count);
    }

    internal Seq<System.Range> Matches(Search find, CultureInfo culture)
        => find.Terms.IsEmpty ? [] : toSeq(Range(0, Count)).Bind(part => Matches(part, find, culture)).Strict();

    internal Seq<System.Range> Matches(int part, Search find, CultureInfo culture)
        => find.Ranges(this[part], culture).Map(hit => (_starts[part] + hit.Start.Value)..(_starts[part] + hit.End.Value));

    // --- [SELECTION]

    internal TextSelection Whole(int part) => new(Content, _starts[part], _ends[part]) { Affinity = CaretAffinity.Trailing };

    internal IO<Unit> Reached(Option<Bound<TextSelection>> selection, int part)
        => selection.Map(bound => bound.Write(EditPhase.Commit, new TextSelection(Content, _ends[part], _ends[part]))).IfNone(unitIO);

    internal View.Text Selectable(View.Text text, int part, Option<Bound<TextSelection>> selection)
        => selection.Map(bound => text with {
            Behavior = text.Behavior with { Interaction = new Interaction.Select(bound) { Start = _starts[part] } },
        }).IfNone(text);
}

internal sealed record Folding(HashMap<int, int> Folds, HashMap<int, int> Closed, Func<int, Option<IO<Unit>>> Toggle) {
    [Description("Rows in sight, going from the first row of a closed fold to the one after its last")]
    internal static Seq<int> Shown(int count, HashMap<int, int> closed)
        => toSeq(LanguageExt.List.unfold(0, row => row < count ? Some((row, closed.Find(row).IfNone(row + 1))) : Option<(int, int)>.None)).Strict();
}

[Description("What a file, a comparison and a page share: words to find, a selection and folds, each kept by the session where the caller holds none")]
internal sealed class Reader {
    private static readonly Messages s_words = Messages.Of(typeof(CodeView).Assembly);

    private readonly BuildContext _context;
    private readonly Key _owner;
    private readonly Option<Bound<SessionLayout>> _layout;
    private readonly Option<Bound<string>> _query;

    internal CultureInfo Culture { get; }
    internal Search Find { get; }

    internal Reader(BuildContext context, Key owner, Search find, Option<Bound<string>> query, bool searchable) {
        (_context, _owner, _layout, Culture) = (context, owner, context.Layout.Filter(static held => held.Settable), context.Format.Culture);
        _query = query || (searchable ? _layout.Map(layout => layout.Query(new Key.Named(nameof(Find)).Under(owner)) with { Name = Say("Find") }) : None);
        Find = _query.Bind(static held => held.Value).Filter(static text => text.AsSpan().ContainsAnyExcept('*')).Map(text => new Search(find.Terms.Add(text))).IfNone(find);
    }

    internal string Say(string text, params Seq<(string Name, MessageValue Value)> arguments) => s_words.Write(Culture, text, arguments);

    // --- [TEXT]

    internal Option<Bound<TextSelection>> Selecting(Option<Bound<TextSelection>> stated, string content, string side = nameof(TextSelection))
        => (stated || _layout.Map(layout => layout.Selected(new Key.Named(side).Under(_owner), content))).Map(bound => bound with {
            Value = bound.Value.Filter(held => string.Equals(held.Text, content, StringComparison.Ordinal)) || Some(new TextSelection(content, 0, 0)),
        });

    [Description("A line as written. Spans that lost or changed a letter of it are left out, so what a person reads is what they copy")]
    internal Seq<Span> Written(string source, Seq<Span> spans, Seq<LineMark> marks)
        => Find.Marked(source, string.Equals(string.Concat(spans.Map(static span => span.Text)), source, StringComparison.Ordinal) ? spans : [source],
            marks.Choose(static mark => (mark.Range || mark.Role.Map(static _ => System.Range.All)).Map(at => (at, mark.Role, mark.States))).Strict(), Culture);

    // --- [FOLDS]

    internal Folding Folded(HashMap<int, int> folds, Func<int, Key> keyOf, Option<Bound<HashSet<Key>>> stated, Option<int> seen, Func<int, IO<Unit>> leaves, bool starts = false) {
        HashSet<Key> turned = (stated.Map(static bound => bound.Value) || _layout.Map(static layout => layout.Value.Map(static held => held.Unfolded))).Bind(identity).IfNone([]);
        return new(folds, folds.Filter((row, end) => Closes(row) && !Holds(row, end)), row => folds.Find(row).Bind(end => Holds(row, end)
            ? Some((Closes(row) ? unitIO : Turn(row).IfNone(unitIO)) >> leaves(row)) : Turn(row)));

        Key Named(int row) => stated.IsSome ? keyOf(row) : keyOf(row).Under(_owner);

        bool Closes(int row) => turned.Contains(Named(row)) != starts;

        bool Holds(int row, int end) => seen.Exists(at => at > row && at < end);

        Option<IO<Unit>> Turn(int row) => stated.Match(
            Some: bound => bound.Settable
                ? Some(bound.Edited(new Edit<HashSet<Key>>(EditPhase.Commit, held => held.SymmetricExcept([Named(row)])) { Value = turned })) : None,
            None: () => _layout.Map(layout => layout.Unfolded(Named(row)).Write(EditPhase.Commit, !turned.Contains(Named(row)))));
    }

    internal static Seq<View> Chevron(Folding folding, int row, Func<int, string> label)
        => folding.Folds.IsEmpty ? [] : [Buttons.Disclosure(folding.Folds.Find(row).Map(_ => folding.Closed.Find(row).IsNone), folding.Toggle(row),
            label: folding.Folds.Find(row).Map(end => label(end - row)))];

    internal Seq<View> Hidden(Folding folding, int row)
        => folding.Closed.Find(row).Map(end => Badge($"\u2026 +{Culture.Figure(end - row - 1)}", folding.Toggle(row), Say("Lines.Hidden", ("count", end - row - 1)))).ToSeq();

    internal static View Badge(string text, Option<IO<Unit>> run, string label)
        => Buttons.Pressable([new View.Text(text) { MaxLines = 1 }], run.Map<Interaction>(static act => new Interaction.Press(_ => act)), new() { Label = label }, role: StyleRole.Badge);

    // --- [SEARCH]

    internal Seq<(Bound<TextSelection> Into, System.Range At)> Found(SourceText text, Option<Bound<TextSelection>> selection)
        => selection.Map(bound => _context.Remembered((Text: text, Find, Culture), static given => given.Text.Matches(given.Find, given.Culture)).Map(at => (Into: bound, At: at)).Strict()).IfNone([]);

    internal View Searched(View body, Seq<(Bound<TextSelection> Into, System.Range At)> hits, Seq<View> beside = default) {
        Option<int> current = Standing(static (hit, held) => (hit.Start.Value, hit.End.Value) == held.Range);
        return _query.Map<View>(query => new View.Flex(PhysicalAxis.Vertical, new View.Flex(PhysicalAxis.Horizontal, [
            new TextField(query) { Kind = ControlKind.Search, Submitted = Some<Func<string, IO<Unit>>>(_ => Step(1).IfNone(unitIO)) }.Stretched(PhysicalAxis.Horizontal),
            .. query.Value.Exists(static text => text.Length > 0) ? Counted().Cons(Steps("Find.Previous", "Find.Next", Step)) : [],
            .. beside,
        ]) {
            Style = StyleRole.Toolbar,
            Align = UnitPoint.Center,
            Width = Sizing.Fill,
            Accessibility = new() { Role = AccessibilityRole.Toolbar, Label = Say("Find") },
        }, body) { Gap = Gap.Row }.Grown()).IfNone(body);

        View Counted() => new View.Text(current.Map(at => Say("Find.At", ("index", at + 1), ("count", hits.Count))).IfNone(() => Say("Find.Count", ("count", hits.Count)))) {
            Role = TypeRole.Note,
            Accessibility = new() { Role = AccessibilityRole.Status, Live = LiveRegion.Polite },
        };

        Option<IO<Unit>> Step(int by)
            => hits.IsEmpty ? None : hits.At(Wrapped(current.Map(at => at + by).IfNone(() => Standing(static (hit, held) => hit.Start.Value >= held.Range.End).IfNone(0) - (by < 0 ? 1 : 0))))
                .Bind(static hit => hit.Into.Value.Map(held => hit.Into.Write(EditPhase.Commit, held.WithRange(hit.At.Start.Value, hit.At.End.Value, CaretAffinity.Trailing))));

        int Wrapped(int at) => (at + hits.Count) % hits.Count;

        Option<int> Standing(Func<System.Range, TextSelection, bool> stands)
            => hits.Map(static (hit, index) => (Hit: hit, Index: index)).Find(row => row.Hit.Into.Value.Exists(held => stands(row.Hit.At, held))).Map(static row => row.Index);
    }

    internal Seq<View> Steps(string previous, string next, Func<int, Option<IO<Unit>>> step)
        => Seq((Label: previous, By: -1), (Label: next, By: 1)).Map<View>(way => Buttons.Pressable(
            [new View.Layers { Style = ElementStyle.Styled(StyleRole.Chevron, new ViewStyle { Turn = 90f * way.By }) }],
            step(way.By).Map<Interaction>(static run => new Interaction.Press(_ => run)), new() { Label = Say(way.Label) })).Strict();
}
