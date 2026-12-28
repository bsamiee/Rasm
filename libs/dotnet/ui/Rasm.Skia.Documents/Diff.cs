using System.ComponentModel;
using System.Globalization;
using DiffPlex;
using DiffPlex.Chunkers;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Typography;
using Rasm.Unicode;
using SuperLinq;

namespace Rasm.Skia.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Shows what changed between two files: lines added, removed and moved, with the words that differ. Each side keeps its own styles and marks. The modified one says what is searched")]
public sealed record Diff(CodeView Original, CodeView Modified) : View.Component {
    [Description("Changed lines, as another tool found them. Without them the files are compared")]
    public Option<Seq<(System.Range Original, System.Range Modified)>> Hunks { get; init; }
    [Description("Removed lines that stand elsewhere in the modified file. Without them they are looked for, and an empty list shows none")]
    public Option<Seq<(System.Range Original, System.Range Modified)>> Moves { get; init; }
    [Description("What of a line counts, such as its text without spaces")]
    public Option<Func<string, string>> Normal { get; init; }
    [Description("Where a line divides into the parts that are compared")]
    public Func<string, Seq<int>> Breaks { get; init; } = TextBoundaries.Words;
    [Description("One column with removed lines above added ones, in place of two side by side")]
    public bool Unified { get; init; }
    [Description("Unchanged lines that stay around a change as the others fold. None folds nothing")]
    public Option<int> Context { get; init; } = 3;
    [Description("Folds of unchanged lines that are open, by LineKey of their first modified line. Without it the session keeps them")]
    public Option<Bound<HashSet<Key>>> Open { get; init; }

    public static Seq<(System.Range Original, System.Range Modified)> Compare(string original, string modified, Option<Func<string, string>> normal = default)
        => Comparison.Changes(Comparison.Lines(SourceText.Of(original), normal), Comparison.Lines(SourceText.Of(modified), normal));

    public override View Build(BuildContext context) {
        Key owner = Key.IfNone(static () => new Key.Named(nameof(Diff)));
        Reader reader = new(context, owner, Modified.Find, Modified.Query, Modified.Searchable);
        Option<Bound<TextSelection>> before = reader.Selecting(Original.Selection, Original.Source, nameof(Original));
        Option<Bound<TextSelection>> after = reader.Selecting(Modified.Selection, Modified.Source, nameof(Modified));
        bool wrap = Original.Wrap || Modified.Wrap;
        CodeLines left = new(Original with { Wrap = wrap }, context, reader, Alone(before, after));
        CodeLines right = new(Modified with { Wrap = wrap }, context, reader, Alone(after, before));
        Comparison compared = context.Remembered((Original: left.Source, Modified: right.Source, Hunks, Moves, Normal, Breaks, Unified, Context),
            static given => new Comparison(given.Original, given.Modified, given.Hunks, given.Moves, given.Normal, given.Breaks, given.Unified, given.Context));
        Option<int> seen = left.Anchor.Map(line => compared.OriginalRows[line]) || right.Anchor.Map(line => compared.ModifiedRows[line])
            || left.Caret.Map(line => compared.OriginalRows[line]) || right.Caret.Map(line => compared.ModifiedRows[line]);
        Folding folding = reader.Folded(compared.Folds, row => compared.Rows[row].Modified.Map(CodeView.LineKey).IfNone(owner), Open, seen, Reached, starts: true);
        Interaction.Choose rows = context.Remembered((compared, folding.Closed), static given => new Interaction.Choose(
            Folding.Shown(given.compared.Rows.Count, given.Closed).Map(static row => (Key)new Key.Position((uint)row)).Strict()));
        (int numbers, float beside) = Unified || !float.IsFinite(context.Width) ? (2, 0f) : (1, context.Width / 2f);
        Func<Key, float> estimate = context.Remembered((compared, Left: left.Heights(numbers, beside), Right: right.Heights(numbers, beside)), static given => new Func<Key, float>(key => {
            (Option<int> original, Option<int> modified, _) = given.compared.Rows[RowOf(key)];
            return float.Max(original.Map(at => given.Left(given.compared.Original[at])).IfNone(0f), modified.Map(at => given.Right(given.compared.Modified[at])).IfNone(0f));
        }));
        Seq<(Bound<TextSelection> Into, System.Range At)> hits = context.Remembered((compared, reader.Find, reader.Culture), static given => given.compared.Matches(given.Find, given.Culture))
            .Choose(hit => (hit.InOriginal ? left : right).TextSelection.Map(bound => (Into: bound, hit.At))).Strict();
        float height = float.Max(left.Height(), right.Height());
        return reader.Searched(Unified ? Column(key => Line(compared.Rows[RowOf(key)].Modified.IsNone, RowOf(key)))
                : wrap ? Column(key => Beside(Named(Line(original: true, RowOf(key))), Named(Line(original: false, RowOf(key)))))
                : Beside(Column(key => Line(original: true, RowOf(key))), Column(key => Line(original: false, RowOf(key)))),
            hits, new Text(reader.Say("Changes", ("count", compared.Starts.Count))) { Role = TypeRole.Note }.Cons(reader.Steps("Changes.Previous", "Changes.Next", Change)));

        static int RowOf(Key key) => key is Key.Position { Index: var row } ? (int)row : 0;

        static View Named(View line) => line with { Accessibility = line.Accessibility with { Role = AccessibilityRole.Group } };

        static View Beside(View first, View second) => new Flex(PhysicalAxis.Horizontal, first.Grown(), Divider(PhysicalAxis.Horizontal), second.Grown()) { Gap = Gap.Row }.Grown();

        View Column(Func<Key, View> element)
            => right.Scrolled((rows with { Anchor = seen.Map(static row => (Key)new Key.Position((uint)row)) }).Listed(PhysicalAxis.Vertical, element), estimate, owner, height);

        IO<Unit> Reached(int row) => compared.Rows[row] switch {
            (_, { IsSome: true } modified, _) => modified.Map(line => right.Source.Reached(right.TextSelection, line)).IfNone(unitIO),
            (var original, _, _) => original.Map(line => left.Source.Reached(left.TextSelection, line)).IfNone(unitIO),
        };

        Option<IO<Unit>> Change(int by)
            => (by > 0 ? compared.Starts.Find(row => row > seen.IfNone(-1)) || compared.Starts.Head
                : compared.Starts.Filter(row => row < seen.IfNone(0)).Last || compared.Starts.Last).Map(Reached);

        static Option<Bound<TextSelection>> Alone(Option<Bound<TextSelection>> own, Option<Bound<TextSelection>> other)
            => own.Map(bound => bound with {
                Edited = edit => other.Bind(static held => held.Value.Filter(static at => at.Range.End > 0).Map(at => held.Write(EditPhase.Commit, at.WithCaret(0)))).IfNone(unitIO)
                    >> bound.Edited(edit),
            });

        View Line(bool original, int row) {
            (Option<int> first, Option<int> second, bool changed) = compared.Rows[row];
            CodeLines side = original ? left : right;
            return (original ? first : second).Map(line => side.Choosable(Changed(line), line)).IfNone(static () => new Layers { Style = StyleRole.Gutter, Width = Sizing.Fill });

            View Changed(int line) {
                HashMap<int, int> places = compared.Moved(original);
                Option<int> moved = places.Find(line);
                (StyleState state, string label) = (changed, original, moved.IsSome) switch {
                    (false, _, _) => (StyleState.Rest, "Line"),
                    (true, true, true) => (StyleState.Warning, "Line.MovedTo"),
                    (true, false, true) => (StyleState.Warning, "Line.MovedFrom"),
                    (true, true, false) => (StyleState.Refused, "Line.Removed"),
                    (true, false, false) => (StyleState.Good, "Line.Added"),
                };
                string said = reader.Say(label, ("line", line + 1), ("other", moved.IfNone(line) + 1));
                return side.Drawn(line, Numbers(line), changed ? new LineMark(line) { States = [state], Help = moved.Map(_ => said) }.Cons(moved.IsSome ? [] : compared.Differing(original, line)
                        .Map(range => new LineMark(line) { Range = range, Role = StyleRole.Mark, States = [state] })) : [],
                    said, side.Chevron(folding, row, line), reader.Hidden(folding, row) + moved.Filter(other => places.Find(line - 1) != Some(other - 1)).Map(other => Reader.Badge(
                        reader.Say(original ? "Moved.To" : "Moved.From", ("line", other + 1)), Reached((original ? compared.ModifiedRows : compared.OriginalRows)[other]), said)).ToSeq());
            }

            Seq<Option<int>> Numbers(int line)
                => !(original ? Original : Modified).Numbered ? [] : Unified ? [first, second] : [Some(line)];
        }
    }
}

internal sealed class Comparison {
    private const int LeastMoved = 20;

    private readonly (HashMap<int, int> ToModified, HashMap<int, int> ToOriginal) _partners;
    private readonly (HashMap<int, int> ToModified, HashMap<int, int> ToOriginal) _moves;
    private readonly Func<string, Seq<int>> _breaks;
    private readonly AtomHashMap<(int Original, int Modified), Seq<(System.Range Original, System.Range Modified)>> _refined
        = AtomHashMap<(int Original, int Modified), Seq<(System.Range Original, System.Range Modified)>>();

    internal SourceText Original { get; }
    internal SourceText Modified { get; }
    internal Seq<(Option<int> Original, Option<int> Modified, bool Changed)> Rows { get; }
    internal Seq<int> OriginalRows { get; }
    internal Seq<int> ModifiedRows { get; }
    internal HashMap<int, int> Folds { get; }
    internal Seq<int> Starts { get; }

    internal Comparison(SourceText original, SourceText modified, Option<Seq<(System.Range Original, System.Range Modified)>> hunks,
        Option<Seq<(System.Range Original, System.Range Modified)>> moves, Option<Func<string, string>> normal, Func<string, Seq<int>> breaks, bool unified, Option<int> context) {
        (Original, Modified, _breaks) = (original, modified, breaks);
        (string[] before, string[] after) = (Lines(original, normal), Lines(modified, normal));
        Seq<(System.Range Original, System.Range Modified)> changes = hunks.Map(Ordered).IfNone(() => Changes(before, after));
        _partners = Crossed(Facing(changes));
        _moves = Crossed(moves.Map(stated => Facing(stated.Map(block => (Original: original.Bounded(block.Original), Modified: modified.Bounded(block.Modified)))))
            .IfNone(() => Relocated(before, after, changes)));
        Rows = (0..0, 0..0).Cons(changes).Zip(changes.Add((original.Count..original.Count, modified.Count..modified.Count)), (last, next) =>
                Paired(last.Item1.End..next.Original.Start, last.Item2.End..next.Modified.Start).Map(static pair => (pair.Original, pair.Modified, Changed: false))
                + (unified ? Paired(next.Original, 0..0) + Paired(0..0, next.Modified) : Paired(next.Original, next.Modified)).Map(static pair => (pair.Original, pair.Modified, Changed: true)))
            .Flatten().Strict();
        OriginalRows = Rows.Map(static (row, at) => row.Original.Map(_ => at)).Somes().Strict();
        ModifiedRows = Rows.Map(static (row, at) => row.Modified.Map(_ => at)).Somes().Strict();
        Seq<(bool Changed, int Start, int End)> parts = toSeq(Rows.Map(static (row, at) => (row.Changed, At: at)).AsEnumerable()
            .GroupAdjacent(static row => row.Changed, static (changed, run) => (Changed: changed, Start: run[0].At, End: run[^1].At + 1))).Strict();
        Starts = parts.Filter(static part => part.Changed).Map(static part => part.Start).Strict();
        Folds = context.Map(kept => toHashMap(parts.Filter(static part => !part.Changed)
            .Map(part => (Start: part.Start is 0 ? 0 : part.Start + int.Max(1, kept) - 1, End: part.End == Rows.Count ? part.End : part.End - int.Max(1, kept)))
            .Filter(static fold => fold.End - fold.Start > 1))).IfNone([]);

        Seq<(System.Range Original, System.Range Modified)> Ordered(Seq<(System.Range Original, System.Range Modified)> stated)
            => toSeq(stated.AsEnumerable().Select(hunk => (Original: original.Bounded(hunk.Original), Modified: modified.Bounded(hunk.Modified)))
                .OrderBy(static hunk => hunk.Original.Start.Value).ThenBy(static hunk => hunk.Modified.Start.Value))
                .Scan((Original: 0..0, Modified: 0..0), static (last, hunk) => (After(last.Original, hunk.Original), After(last.Modified, hunk.Modified)))
                .Tail.Filter(static hunk => Length(hunk.Original) + Length(hunk.Modified) > 0).Strict();

        static System.Range After(System.Range last, System.Range range) => int.Max(last.End.Value, range.Start.Value)..int.Max(last.End.Value, range.End.Value);

        static Seq<(int Original, int Modified)> Facing(Seq<(System.Range Original, System.Range Modified)> blocks)
            => blocks.Bind(static block => Paired(block.Original, block.Modified))
                .Choose(static pair => from line in pair.Original from other in pair.Modified select (Original: line, Modified: other)).Strict();

        static (HashMap<int, int> ToModified, HashMap<int, int> ToOriginal) Crossed(Seq<(int Original, int Modified)> pairs)
            => (toHashMap(pairs.DistinctBy(static pair => pair.Original)), toHashMap(pairs.DistinctBy(static pair => pair.Modified).Select(static pair => (pair.Modified, pair.Original))));
    }

    internal HashMap<int, int> Moved(bool original) => original ? _moves.ToModified : _moves.ToOriginal;

    [Description("Words found, by the rows they stand in. An unchanged line counts once, on the modified side")]
    internal Seq<(bool InOriginal, System.Range At)> Matches(Search find, CultureInfo culture)
        => find.Terms.IsEmpty ? [] : Rows.Bind(row => row.Original.Filter(_ => row.Changed).ToSeq().Bind(line => Original.Matches(line, find, culture)).Map(static at => (InOriginal: true, At: at))
            + row.Modified.ToSeq().Bind(line => Modified.Matches(line, find, culture)).Map(static at => (InOriginal: false, At: at))).Strict();

    // --- [LINES]

    internal static string[] Lines(SourceText text, Option<Func<string, string>> normal)
        => [.. toSeq(Range(0, text.Count)).Map(line => normal.Map(change => change(text[line])).IfNone(() => text[line]))];

    [Description("Lines that only one side holds can match nothing, so they are left out of the comparison and come back as changes")]
    internal static Seq<(System.Range Original, System.Range Modified)> Changes(string[] original, string[] modified) {
        FrozenSet<string> shared = original.Intersect(modified, StringComparer.Ordinal).ToFrozenSet(StringComparer.Ordinal);
        (int[] before, int[] after) = (Kept(original), Kept(modified));
        Seq<(System.Range Original, System.Range Modified)> blocks = Blocks([.. before.Select(line => original[line])], [.. after.Select(line => modified[line])]);
        Seq<(int Original, int Modified)> matched = (0..0, 0..0).Cons(blocks).Zip(blocks.Add((before.Length..before.Length, after.Length..after.Length)), (last, next) =>
            toSeq(Range(0, next.Original.Start.Value - last.Item1.End.Value)).Map(step => (Original: before[last.Item1.End.Value + step], Modified: after[last.Item2.End.Value + step])))
            .Flatten().Strict();
        return (Original: -1, Modified: -1).Cons(matched).Zip(matched.Add((original.Length, modified.Length)),
                static (last, next) => (Original: (last.Original + 1)..next.Original, Modified: (last.Modified + 1)..next.Modified))
            .Filter(static hunk => Length(hunk.Original) + Length(hunk.Modified) > 0).Strict();

        int[] Kept(string[] lines) => [.. Enumerable.Range(0, lines.Length).Where(line => shared.Contains(lines[line]))];
    }

    private static Seq<(System.Range Original, System.Range Modified)> Blocks(string[] original, string[] modified)
        => toSeq(Differ.Instance.CreateDiffs(nameof(original), nameof(modified), ignoreWhiteSpace: false, ignoreCase: false,
                new CustomFunctionChunker(side => string.Equals(side, nameof(original), StringComparison.Ordinal) ? original : modified)).DiffBlocks)
            .Map(static block => (block.DeleteStartA..(block.DeleteStartA + block.DeleteCountA), block.InsertStartB..(block.InsertStartB + block.InsertCountB))).Strict();

    [Description("Blocks removed in one place and added in another. Each grows both ways from a line that stands once on either side, and needs as many letters as Git asks for")]
    private static Seq<(int Original, int Modified)> Relocated(string[] original, string[] modified, Seq<(System.Range Original, System.Range Modified)> changes) {
        (HashSet<int> removed, HashSet<int> added) = (toHashSet(changes.Bind(static change => Spanned(change.Original))), toHashSet(changes.Bind(static change => Spanned(change.Modified))));
        FrozenDictionary<string, int> once = Single(modified, added).ToFrozenDictionary(static row => row.Text, static row => row.Line, StringComparer.Ordinal);
        return toSeq(Single(original, removed).Filter(row => once.ContainsKey(row.Text)).Map(row => (row.Line, Shift: once[row.Text] - row.Line)).OrderBy(static seed => seed.Line))
            .Fold((End: 0, Blocks: Seq<(int Start, int End, int Shift)>()), (held, seed) => seed.Line < held.End ? held
                : (Start: seed.Line - Reach(seed.Line, seed.Shift, -1, held.End), End: seed.Line + Reach(seed.Line, seed.Shift, 1, held.End) + 1, seed.Shift) is var block
                    && toSeq(Range(block.Start, block.End - block.Start)).Sum(line => original[line].Count(char.IsLetterOrDigit)) >= LeastMoved
                        ? (block.End, held.Blocks.Add(block)) : held)
            .Blocks.Bind(static block => toSeq(Range(block.Start, block.End - block.Start)).Map(line => (Original: line, Modified: line + block.Shift))).Strict();

        static Seq<(string Text, int Line)> Single(string[] lines, HashSet<int> among)
            => toSeq(toSeq(among).GroupBy(line => lines[line], StringComparer.Ordinal).Where(static group => !string.IsNullOrWhiteSpace(group.Key) && !group.Skip(1).Any())
                .Select(static group => (Text: group.Key, Line: group.First()))).Strict();

        int Reach(int line, int shift, int way, int least)
            => Enumerable.InfiniteSequence(1, 1).TakeWhile(step => line + way * step is var at && at >= least
                && removed.Contains(at) && added.Contains(at + shift) && string.Equals(original[at], modified[at + shift], StringComparison.Ordinal)).Count();
    }

    // --- [WORDS]

    [Description("Parts of a changed line that its partner lacks. A line without one, or with nothing in common, has none")]
    internal Seq<System.Range> Differing(bool original, int line)
        => (original ? _partners.ToModified : _partners.ToOriginal).Find(line).Map(other => original
                ? Refined(line, other).Map(static change => change.Original) : Refined(other, line).Map(static change => change.Modified))
            .IfNone([]).Filter(range => Length(range) > 0 && Length(range) < (original ? Original : Modified)[line].Length).Strict();

    private Seq<(System.Range Original, System.Range Modified)> Refined(int original, int modified)
        => _refined.FindOrAdd((original, modified), () => {
            (string before, string after) = (Original[original], Modified[modified]);
            (Seq<int> first, Seq<int> second) = (_breaks(before), _breaks(after));
            return Blocks(Parts(before, first), Parts(after, second)).Map(change => (Placed(change.Original, first), Placed(change.Modified, second))).Strict();
        });

    private static string[] Parts(string text, Seq<int> stops) => [.. stops.Zip(stops.Tail, (start, end) => text[start..end])];

    private static System.Range Placed(System.Range parts, Seq<int> stops) => stops[parts.Start.Value]..stops[parts.End.Value];

    // --- [RANGES]

    private static int Length(System.Range range) => range.End.Value - range.Start.Value;

    private static Seq<int> Spanned(System.Range range) => toSeq(Range(range.Start.Value, Length(range)));

    private static Seq<(Option<int> Original, Option<int> Modified)> Paired(System.Range original, System.Range modified)
        => toSeq(Range(0, int.Max(Length(original), Length(modified)))).Map(step => (
            Original: Some(original.Start.Value + step).Filter(line => line < original.End.Value), Modified: Some(modified.Start.Value + step).Filter(line => line < modified.End.Value)));
}
