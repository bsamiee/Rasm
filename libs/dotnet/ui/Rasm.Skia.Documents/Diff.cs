using System.Globalization;
using System.Text;
using DiffPlex;
using DiffPlex.Chunkers;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rasm.Typography;
using Rasm.Unicode;
using SuperLinq;

namespace Rasm.Skia.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Diff(CodeView Original, CodeView Modified) : View.Component {
    public Option<Seq<(System.Range Original, System.Range Modified)>> Hunks { get; init; }
    public Option<Seq<(System.Range Original, System.Range Modified)>> Moves { get; init; }
    public int MinimumMoveLength { get; init; } = 20;
    public Option<Func<string, string>> Normal { get; init; }
    public Func<string, Seq<int>> Breaks { get; init; } = TextBoundaries.Words;

    public bool Unified { get; init; }
    public Option<int> Context { get; init; } = 3;
    public Option<Bound<HashSet<Key>>> Open { get; init; }

    public static Seq<(System.Range Original, System.Range Modified)> Compare(string original, string modified, Option<Func<string, string>> normal = default)
        => Comparison.Changes(Comparison.Lines(SourceText.Of(original), normal), Comparison.Lines(SourceText.Of(modified), normal));

    public override View Build(BuildContext context) {
        Key owner = Key.IfNone(static () => new Key.Named(nameof(Diff)));
        Reader reader = new(context, owner, Modified);
        Option<Bound<TextSelection>> before = reader.Selecting(Original.Selection, Original.Source, nameof(Original));
        Option<Bound<TextSelection>> after = reader.Selecting(Modified.Selection, Modified.Source, nameof(Modified));
        bool useOriginal = before.Exists(static bound => bound.Settable);
        bool useModified = after.Exists(static bound => bound.Settable);
        bool wrap = Original.Wrap || Modified.Wrap;
        CodeLines left = new(Original with { Wrap = wrap }, context, reader, Alone(before, after));
        CodeLines right = new(Modified with { Wrap = wrap }, context, reader, Alone(after, before));
        Comparison compared = context.Remembered((Original: left.Source, Modified: right.Source, Hunks, Moves, MinimumMoveLength, Normal, Breaks, Unified, Context),
            static given => new Comparison(given.Original, given.Modified, given.Hunks, given.Moves, given.MinimumMoveLength, given.Normal, given.Breaks, given.Unified, given.Context));
        Option<int> seen = left.Anchor.Map(line => compared.OriginalRows[line]) || right.Anchor.Map(line => compared.ModifiedRows[line])
            || left.Caret.Map(line => compared.OriginalRows[line]) || right.Caret.Map(line => compared.ModifiedRows[line]);
        Folding folding = reader.Folded(compared.Folds, row => compared.Rows[row].Modified.Map(TextView.LineKey).IfNone(owner), Open, seen, Reached, starts: true);
        Interaction.Choose rows = context.Remembered((compared, folding.Closed), static given => Folding.Shown(given.compared.Rows.Count, given.Closed, static row => new Key.Position((uint)row)));
        int numbers = Unified ? 2 : 1;
        Option<float> height = wrap ? None : Some(float.Max(left.Measured(folding, numbers).Height, right.Measured(folding, numbers).Height));
        (int Row, bool Modified, (int Start, int End) Range) cursor = (Position(left, compared.OriginalRows) || Position(right, compared.ModifiedRows)).IfNone((0, false, (0, 0)));
        return reader.Searched(Unified ? Column(row => Line(compared.Rows[row].Modified.IsNone || (useOriginal && !useModified && compared.Rows[row].Original.IsSome), row))
                : wrap ? Column(row => Beside(Named(Line(original: true, row)), Named(Line(original: false, row))))
                : Beside(Column(row => Line(original: true, row)), Column(row => Line(original: false, row))),
            () => context.Remembered((compared, reader.Find, reader.Culture, Original: useOriginal, Modified: useModified),
                static given => given.compared.Matches(given.Find, given.Culture, given.Original || !given.Modified, given.Modified || !given.Original)),
            hit => ((hit.InOriginal ? left : right).TextSelection, hit.At, (hit.Row, !hit.InOriginal).CompareTo((cursor.Row, cursor.Modified))), cursor.Range,
            new Text(reader.Say("Changes", ("count", compared.Starts.Count))) { Role = TypeRole.Note }.Cons(reader.Steps("Changes.Previous", "Changes.Next", Change)));

        static int RowOf(Key key) => key is Key.Position { Index: var row } ? (int)row : 0;
        static View Named(View line) => line with { Accessibility = line.Accessibility with { Role = AccessibilityRole.Group } };
        static View Beside(View first, View second) => new Flex(PhysicalAxis.Horizontal, first.Grown(), Divider(PhysicalAxis.Horizontal), second.Grown()) { Gap = Gap.Row }.Grown();

        Option<(int Row, bool Modified, (int Start, int End) Range)> Position(CodeLines side, Seq<int> positions)
            => side.TextSelection.Bind(SourceText.Active).Map(held => (positions[side.Source.PartAt(held.Range.End)], side == right, held.Range));

        View Column(Func<int, View> element)
            => right.Scrolled((rows with { Anchor = seen.Map(static row => (Key)new Key.Position((uint)row)) }).Listed(PhysicalAxis.Vertical, key => element(RowOf(key))),
                folding, Estimate, owner, height);

        Func<Key, float> Estimate() {
            float beside = Unified || !float.IsFinite(context.Width) ? 0f : (context.Width + context.Measure(Divider(PhysicalAxis.Horizontal)).Width) / 2f + context.Theme.Points(Gap.Row);
            return context.Remembered((compared, Left: left.Heights(folding, numbers, beside), Right: right.Heights(folding, numbers, beside)), static given => new Func<Key, float>(key => {
                (Option<int> original, Option<int> modified, _) = given.compared.Rows[RowOf(key)];
                return float.Max(original.Map(at => given.Left(given.compared.Original[at])).IfNone(0f), modified.Map(at => given.Right(given.compared.Modified[at])).IfNone(0f));
            }));
        }

        Option<IO<Unit>> Reached(int row)
            => compared.Rows[row].Modified.Bind(line => right.Source.Reached(right.TextSelection, line))
                || compared.Rows[row].Original.Bind(line => left.Source.Reached(left.TextSelection, line));

        Option<IO<Unit>> Change(int by)
            => Reader.Adjacent(compared.Starts, by > 0 ? compared.Starts.AsSpan().UpperBound(seen.IfNone(-1))
                : compared.Starts.AsSpan().UpperBound(seen.IfNone(0) - 1) - 1).Bind(Reached);

        static Option<Bound<TextSelection>> Alone(Option<Bound<TextSelection>> own, Option<Bound<TextSelection>> other)
            => (from bound in own
                from sibling in other
                where sibling.Settable && sibling.Key != bound.Key
                from at in SourceText.Active(sibling)
                select bound with {
                    Edited = edit => bound.Edited(edit).Bind(_ => edit.Phase == EditPhase.Commit ? sibling.Write(EditPhase.Commit, at.WithCaret(0)) : unitIO),
                }) || own;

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
                return side.Drawn(line, folding, row, Unified ? [first, second] : [],
                    changed ? new LineMark(line) { States = [state], Help = moved.Map(_ => said) }.Cons(moved.IsSome ? [] : compared.Differing(original, line)
                        .Map(range => new LineMark(line) { Range = range, Role = StyleRole.Mark, States = [state] })) : [],
                    said, moved.Filter(other => places.Find(line - 1) != Some(other - 1)).Map(other => Reader.Badge(
                        reader.Say(original ? "Moved.To" : "Moved.From", ("line", other + 1)), Reached((original ? compared.ModifiedRows : compared.OriginalRows)[other]), said)).ToSeq());
            }
        }
    }
}

internal sealed class Comparison {
    private readonly Seq<(System.Range Original, System.Range Modified)> _changes;
    private readonly (HashMap<int, int> ToModified, HashMap<int, int> ToOriginal) _moves;
    private readonly Func<string, Seq<int>> _breaks;

    internal SourceText Original { get; }
    internal SourceText Modified { get; }
    internal Seq<(Option<int> Original, Option<int> Modified, bool Changed)> Rows { get; }
    internal Seq<int> OriginalRows { get; }
    internal Seq<int> ModifiedRows { get; }
    internal HashMap<int, int> Folds { get; }
    internal Seq<int> Starts { get; }

    internal Comparison(SourceText original, SourceText modified, Option<Seq<(System.Range Original, System.Range Modified)>> hunks,
        Option<Seq<(System.Range Original, System.Range Modified)>> moves, int minimumMoveLength, Option<Func<string, string>> normal,
        Func<string, Seq<int>> breaks, bool unified, Option<int> context) {
        (Original, Modified, _breaks) = (original, modified, breaks);
        (string[] Before, string[] After) lines = hunks.IsSome && moves.IsSome ? ([], []) : (Lines(original, normal), Lines(modified, normal));
        _changes = hunks.Map(Ordered).IfNone(() => Changes(lines.Before, lines.After));
        _moves = moves.Map(stated => stated.Bind(block => Spanned(original.Bounded(block.Original)).Zip(Spanned(modified.Bounded(block.Modified))))
            .Fold((ToModified: HashMap<int, int>(), ToOriginal: HashMap<int, int>()), static (held, pair) =>
                held.ToModified.ContainsKey(pair.First) || held.ToOriginal.ContainsKey(pair.Second) ? held
                    : (held.ToModified.Add(pair.First, pair.Second), held.ToOriginal.Add(pair.Second, pair.First))))
            .IfNone(() => Relocated(lines.Before, lines.After, _changes, minimumMoveLength));
        Rows = toSeq(_changes.AsEnumerable().Append((Original: original.Count..original.Count, Modified: modified.Count..modified.Count))
            .Lag(1, (next, last) => Paired(last.Original.End..next.Original.Start, last.Modified.End..next.Modified.Start).Map(static pair => (pair.Original, pair.Modified, Changed: false))
                + (unified ? Paired(next.Original, 0..0) + Paired(0..0, next.Modified) : Paired(next.Original, next.Modified)).Map(static pair => (pair.Original, pair.Modified, Changed: true))))
            .Flatten().Strict();
        OriginalRows = Rows.Choose(static (at, row) => row.Original.IsSome ? Some(at) : None).Strict();
        ModifiedRows = Rows.Choose(static (at, row) => row.Modified.IsSome ? Some(at) : None).Strict();
        Seq<(bool Changed, int Start, int End)> parts = toSeq(Rows.AsEnumerable().Select(static row => row.Changed).RunLengthEncode())
            .Offsets(0, static (start, run) => start + run.count, static (run, start) => (run.value, start, start + run.count)).Strict();
        Starts = parts.Filter(static part => part.Changed).Map(static part => part.Start).Strict();
        Folds = context.Map(static kept => int.Max(1, kept)).Map(kept => toHashMap(parts.Filter(static part => !part.Changed)
            .Map(part => (Start: part.Start is 0 ? 0 : part.Start + int.Min(kept - 1, part.End - part.Start), End: part.End == Rows.Count ? part.End : part.End - kept))
            .Filter(static fold => fold.End - fold.Start > 1))).IfNone([]);

        Seq<(System.Range Original, System.Range Modified)> Ordered(Seq<(System.Range Original, System.Range Modified)> stated)
            => toSeq(stated.AsEnumerable().Select(hunk => (Original: original.Bounded(hunk.Original), Modified: modified.Bounded(hunk.Modified)))
                .OrderBy(static hunk => hunk.Original.Start.Value).ThenBy(static hunk => hunk.Modified.Start.Value))
                .Scan((Original: 0..0, Modified: 0..0), static (last, hunk) => (After(last.Original, hunk.Original), After(last.Modified, hunk.Modified)))
                .Tail.Filter(static hunk => Length(hunk.Original) + Length(hunk.Modified) > 0).Strict();

        static System.Range After(System.Range last, System.Range range) => int.Max(last.End.Value, range.Start.Value)..int.Max(last.End.Value, range.End.Value);
    }

    internal HashMap<int, int> Moved(bool original) => original ? _moves.ToModified : _moves.ToOriginal;

    internal Seq<(int Row, bool InOriginal, System.Range At)> Matches(Search find, CultureInfo culture, bool original, bool modified)
        => find.Terms.IsEmpty ? [] : Rows.Map((row, index) =>
            (original && (row.Changed || !modified || row.Modified.IsNone) ? row.Original : None).ToSeq().Bind(line => Original.Matches(line, find, culture)).Map(at => (Row: index, InOriginal: true, At: at))
            + (modified ? row.Modified : None).ToSeq().Bind(line => Modified.Matches(line, find, culture)).Map(at => (Row: index, InOriginal: false, At: at))).Flatten().Strict();

    // --- [LINES]

    internal static string[] Lines(SourceText text, Option<Func<string, string>> normal) {
        Func<string, string> normalize = normal.IfNone(static value => value);
        return [.. Enumerable.Range(0, text.Count).Select(line => normalize(text[line]))];
    }

    internal static Seq<(System.Range Original, System.Range Modified)> Changes(string[] original, string[] modified) {
        FrozenSet<string> shared = original.Intersect(modified, StringComparer.Ordinal).ToFrozenSet(StringComparer.Ordinal);
        (int[] before, int[] after) = (Kept(original), Kept(modified));
        return before.Length == original.Length && after.Length == modified.Length ? Blocks(original, modified)
            : toSeq(Blocks([.. before.Select(line => original[line])], [.. after.Select(line => modified[line])]).AsEnumerable()
                .Append((Original: before.Length..before.Length, Modified: after.Length..after.Length))
                .Lag(1, static (next, last) => (Original: last.Original.End.Value, Modified: last.Modified.End.Value, End: next.Original.Start.Value))
                .SelectMany(run => Enumerable.Range(run.Original, run.End - run.Original)
                    .Select(line => (Original: before[line], Modified: after[run.Modified + (line - run.Original)])))
                .Append((Original: original.Length, Modified: modified.Length))
                .Lag(1, (Original: -1, Modified: -1), static (next, last) => (Original: (last.Original + 1)..next.Original, Modified: (last.Modified + 1)..next.Modified))
                .Where(static hunk => Length(hunk.Original) + Length(hunk.Modified) > 0)).Strict();

        int[] Kept(string[] lines) => [.. Enumerable.Range(0, lines.Length).Where(line => shared.Contains(lines[line]))];
    }

    private static Seq<(System.Range Original, System.Range Modified)> Blocks(string[] original, string[] modified)
        => toSeq(Differ.Instance.CreateDiffs(nameof(original), nameof(modified), ignoreWhiteSpace: false, ignoreCase: false,
                new CustomFunctionChunker(side => string.Equals(side, nameof(original), StringComparison.Ordinal) ? original : modified)).DiffBlocks)
            .Map(static block => (block.DeleteStartA..(block.DeleteStartA + block.DeleteCountA), block.InsertStartB..(block.InsertStartB + block.InsertCountB))).Strict();

    private static (HashMap<int, int> ToModified, HashMap<int, int> ToOriginal) Relocated(string[] original, string[] modified, Seq<(System.Range Original, System.Range Modified)> changes, int minimumLength) {
        (HashSet<int> removed, HashSet<int> added) = (toHashSet(changes.Bind(static change => Spanned(change.Original))), toHashSet(changes.Bind(static change => Spanned(change.Modified))));
        (int _, HashMap<int, int> forward, HashMap<int, int> backward) = toSeq(Single(original, removed).Join(Single(modified, added), static row => row.Text, static row => row.Text,
            static (before, after) => (before.Line, Shift: after.Line - before.Line), StringComparer.Ordinal).OrderBy(static seed => seed.Line))
            .Fold((End: 0, ToModified: HashMap<int, int>(), ToOriginal: HashMap<int, int>()), (held, seed) =>
                seed.Line < held.End || held.ToOriginal.ContainsKey(seed.Line + seed.Shift) ? held : Include(held, seed.Line, seed.Shift));
        return (forward, backward);

        static System.Collections.Generic.IEnumerable<(string Text, int Line)> Single(string[] lines, HashSet<int> among)
            => among.GroupBy(line => lines[line], StringComparer.Ordinal).Where(static group => !string.IsNullOrWhiteSpace(group.Key) && group.Count() is 1)
                .Select(static group => (Text: group.Key, Line: group.First()));

        (int, HashMap<int, int>, HashMap<int, int>) Include((int End, HashMap<int, int> ToModified, HashMap<int, int> ToOriginal) held, int line, int shift) {
            int start = line - Reach(-1);
            int end = line + Reach(1) + 1;
            Seq<int> block = Spanned(start..end);
            return block.AsEnumerable().SelectMany(at => original[at].EnumerateRunes()).Where(Rune.IsLetterOrDigit).Take(minimumLength).Count() >= minimumLength
                ? (end, held.ToModified.AddRange(block.Map(at => (at, at + shift))), held.ToOriginal.AddRange(block.Map(at => (at + shift, at))))
                : (end, held.ToModified, held.ToOriginal);

            int Reach(int way)
                => Enumerable.InfiniteSequence(1, 1).TakeWhile(step => line + way * step is var at && removed.Contains(at) && added.Contains(at + shift)
                    && !held.ToModified.ContainsKey(at) && !held.ToOriginal.ContainsKey(at + shift) && string.Equals(original[at], modified[at + shift], StringComparison.Ordinal)).Count();
        }
    }

    // --- [WORDS]

    private Func<(int Original, int Modified), Seq<(System.Range Original, System.Range Modified)>> Refined
        => field ??= memoUnsafe<(int Original, int Modified), Seq<(System.Range Original, System.Range Modified)>>(pair => {
            (string before, string after) = (Original[pair.Original], Modified[pair.Modified]);
            (Seq<int> first, Seq<int> second) = (_breaks(before), _breaks(after));
            return Blocks(Parts(before, first), Parts(after, second)).Map(change => (Placed(change.Original, first), Placed(change.Modified, second))).Strict();
        });

    internal Seq<System.Range> Differing(bool original, int line) {
        (System.Range before, System.Range after) = _changes[Sequences.LowerBound(0, _changes.Count,
            index => (original ? _changes[index].Original : _changes[index].Modified).End.Value > line)];
        int offset = line - (original ? before : after).Start.Value;
        int length = (original ? Original : Modified).Length(line);
        return offset >= Length(original ? after : before) ? [] : Refined((before.Start.Value + offset, after.Start.Value + offset))
            .Map(change => original ? change.Original : change.Modified).Filter(range => Length(range) is > 0 and var size && size < length).Strict();
    }

    private static string[] Parts(string text, Seq<int> stops) => [.. stops.Zip(stops.Tail, (start, end) => text[start..end])];
    private static System.Range Placed(System.Range parts, Seq<int> stops) => stops[parts.Start.Value]..stops[parts.End.Value];

    // --- [RANGES]

    private static int Length(System.Range range) => range.End.Value - range.Start.Value;
    private static Seq<int> Spanned(System.Range range) => toSeq(Range(range.Start.Value, Length(range)));

    private static Seq<(Option<int> Original, Option<int> Modified)> Paired(System.Range original, System.Range modified)
        => toSeq(Spanned(original).Map(Some).ZipLongest(Spanned(modified).Map(Some)));
}
