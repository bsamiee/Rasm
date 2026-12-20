using System.Globalization;
using BitFaster.Caching.Lru;
using DiffPlex;
using DiffPlex.Chunkers;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using SuperLinq;

namespace Rasm.Skia.Controls.SourceCode;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Diff(CodeView Original, CodeView Modified, Seq<(System.Range Original, System.Range Modified)> Hunks) : View.Component {

    // --- [STATE]

    private sealed record Alignment(
        Seq<(System.Range Original, System.Range Modified)> Changes,
        Seq<(System.Range Original, System.Range Modified, int Row)> Kept,
        Seq<(Option<int> Original, Option<int> Modified)> Rows,
        HashMap<int, Option<int>> Removed,
        HashMap<int, Option<int>> Added);

    private static readonly FastConcurrentLru<(Seq<(System.Range Original, System.Range Modified)> Hunks, int Originals, int Modifieds, bool Unified), Alignment>
        s_alignments = new(capacity: 32);
    private static readonly FastConcurrentLru<(string Original, string Modified, Func<Context, string, Seq<int>> Breaks, CultureInfo Culture),
        (Seq<System.Range> Original, Seq<System.Range> Modified)> s_refined = new(capacity: 1024);

    public Func<Context, string, Seq<int>> Breaks { get; init; } = static (context, text) => context.Theme.Host.Shaping.WordBreaks(text, context.Format.Culture);
    public bool Unified { get; init; }
    public Option<(int Context, Bound<HashSet<Key>> Opened)> Collapsed { get; init; }

    private Alignment Aligned => s_alignments.GetOrAdd((Hunks, Original.Lines.Count, Modified.Lines.Count, Unified),
        static source => Align(source.Hunks, source.Originals, source.Modifieds, source.Unified));

    // --- [COMPARISON]

    public static Diff Between(CodeView original, CodeView modified, Option<Func<string, string>> normal = default)
        => new(original, modified, Compare(original.Lines, modified.Lines, normal));

    public static Seq<(System.Range Original, System.Range Modified)> Compare(Seq<string> original, Seq<string> modified, Option<Func<string, string>> normal = default) {
        (string[] before, string[] after) = normal.Match<(string[], string[])>(
            Some: change => ([.. original.Map(change)], [.. modified.Map(change)]),
            None: () => ([.. original], [.. modified]));
        return toSeq(Differ.Instance.CreateDiffs(nameof(original), nameof(modified), ignoreWhiteSpace: false, ignoreCase: false,
            new CustomFunctionChunker(side => string.Equals(side, nameof(original), StringComparison.Ordinal) ? before : after)).DiffBlocks)
            .Map(static edit => (edit.DeleteStartA..(edit.DeleteStartA + edit.DeleteCountA), edit.InsertStartB..(edit.InsertStartB + edit.InsertCountB)))
            .Strict();
    }

    public Option<(System.Range Original, System.Range Modified)> NextChange(int fromModified, bool backward = false) {
        Seq<(System.Range Original, System.Range Modified)> changes = Aligned.Changes;
        return backward
            ? changes.Filter(change => change.Modified.Start.Value < fromModified).Last || changes.Last
            : changes.Find(change => change.Modified.Start.Value > fromModified) || changes.Head;
    }

    private static Alignment Align(Seq<(System.Range Original, System.Range Modified)> hunks, int originals, int modifieds, bool unified) {
        Seq<(System.Range Original, System.Range Modified)> changes = toSeq(hunks.AsEnumerable()
            .Select(hunk => (Original: SourceText.Bounded(hunk.Original, originals), Modified: SourceText.Bounded(hunk.Modified, modifieds)))
            .OrderBy(static hunk => hunk.Original.Start.Value).ThenBy(static hunk => hunk.Modified.Start.Value))
            .Scan((Original: 0..0, Modified: 0..0), static (prior, hunk) => (After(prior.Original, hunk.Original), After(prior.Modified, hunk.Modified)))
            .Tail.Filter(static hunk => hunk.Original.Start.Value < hunk.Original.End.Value || hunk.Modified.Start.Value < hunk.Modified.End.Value).Strict();
        Seq<(System.Range Original, System.Range Modified, bool Changed)> parts = (0..0, 0..0).Cons(changes).Zip(changes.Add((originals..originals, modifieds..modifieds)),
            static (before, after) => Seq((before.Item1.End..after.Original.Start, before.Item2.End..after.Modified.Start, false), (after.Original, after.Modified, true)))
            .Flatten().Strict();
        Seq<(Option<int> Original, Option<int> Modified)> paired = changes.Bind(static change => Zipped(change.Original, change.Modified)).Strict();
        return new(changes,
            parts.Offsets(0, (at, part) => at + Rowed(part).Count, static (part, at) => (part.Original, part.Modified, Row: at, part.Changed))
                .Filter(static part => !part.Changed).Map(static part => (part.Original, part.Modified, part.Row)).Strict(),
            parts.Bind(Rowed).Strict(),
            toHashMap(paired.Choose(static pair => pair.Original.Map(line => (line, pair.Modified)))),
            toHashMap(paired.Choose(static pair => pair.Modified.Map(line => (line, pair.Original)))));

        static System.Range After(System.Range prior, System.Range range)
            => int.Max(prior.End.Value, range.Start.Value)..int.Max(prior.End.Value, range.End.Value);

        static Seq<(Option<int> Original, Option<int> Modified)> Zipped(System.Range left, System.Range right)
            => toSeq(SourceText.Spanned(left).Map(static line => Some(line))
                .ZipLongest(SourceText.Spanned(right).Map(static line => Some(line)), static (before, after) => (before, after)));

        Seq<(Option<int> Original, Option<int> Modified)> Rowed((System.Range Original, System.Range Modified, bool Changed) part)
            => unified && part.Changed ? Zipped(part.Original, 0..0) + Zipped(0..0, part.Modified) : Zipped(part.Original, part.Modified);
    }

    private static (Seq<System.Range> Original, Seq<System.Range> Modified) Refined(Context context, string original, string modified, Func<Context, string, Seq<int>> breaks) {
        Seq<int> before = breaks(context, original);
        Seq<int> after = breaks(context, modified);
        Seq<(System.Range Original, System.Range Modified)> changes = Compare(Chunks(original, before), Chunks(modified, after));
        return (Located(changes.Map(static change => change.Original), before), Located(changes.Map(static change => change.Modified), after));

        static Seq<string> Chunks(string text, Seq<int> stops) => stops.Zip(stops.Tail, (start, end) => text[start..end]).Strict();

        static Seq<System.Range> Located(Seq<System.Range> ranges, Seq<int> stops)
            => ranges.Filter(range => range.Start.Value < range.End.Value && range.End.Value - range.Start.Value < stops.Count - 1)
                .Map(range => stops[range.Start.Value]..stops[range.End.Value]).Strict();
    }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Alignment aligned = Aligned;
        Seq<(int Row, int Count, Key Original, Key Modified)> folds = Collapsed.Map(held => aligned.Kept.Choose(kept => Folded(kept, int.Max(1, held.Context)))).IfNone([]).Strict();
        Func<HashSet<Key>, Seq<(int Row, int Count, Key Original, Key Modified)>> closing = revealed => folds.Filter(fold => !revealed.Contains(fold.Modified)
            && !Reaches(Original.Anchor, fold.Original, fold.Count) && !Reaches(Modified.Anchor, fold.Modified, fold.Count)).Strict();
        Option<Bound<HashSet<Key>>> opened = Collapsed.Map(static held => held.Opened with { Value = held.Opened.Value || Some(HashSet<Key>()) });
        Seq<int> shown = SourceText.Outside(opened.Bind(static bound => bound.Value).Map(closing).IfNone([])
            .Map(static fold => (fold.Row + 1)..(fold.Row + fold.Count)), aligned.Rows.Count);
        CodeView left = Marked(Original, aligned.Removed, StyleState.Refused, static fold => fold.Original, (line, partner) => Intraline(line, partner).Original);
        CodeView right = Marked(Modified, aligned.Added, StyleState.Good, static fold => fold.Modified, (line, partner) => Intraline(partner, line).Modified);
        Seq<(Key Original, Key Modified)> keys = shown.Map(row => {
            (Option<int> before, Option<int> after) = aligned.Rows[row];
            Key gap = new Key.Position((uint)row);
            return (before.Map(CodeView.LineKey).IfNone(gap), after.Map(CodeView.LineKey).IfNone(gap));
        }).Strict();
        (Seq<Key> originals, Seq<Key> modifieds) = (keys.Map(static pair => pair.Original).Strict(), keys.Map(static pair => pair.Modified).Strict());
        return Unified || left.Wrap ? Joined() : Parallel();

        View Parallel() {
            (CodeRows before, CodeRows after) = (left.Rowed(context, originals), right.Rowed(context, modifieds));
            Option<Key> scroll = Key || Some<Key>(new Key.Named(HashCode.Combine(Original.Lines, Modified.Lines).ToString(CultureInfo.InvariantCulture)));
            Option<float> extent = Some(Tallest(before, after)).Filter(static height => height > 0f);
            return new Flex(PhysicalAxis.Horizontal, left.Panned(before, scroll, extent), Divider(PhysicalAxis.Horizontal), right.Panned(after, scroll, extent)) {
                Gap = Gap.Row,
            }.Grown();
        }

        View Joined() {
            CultureInfo culture = context.Format.Culture;
            (Func<Option<int>, Seq<View>> leftNumbers, Func<Option<int>, Seq<View>> rightNumbers) = (left.Numbering(culture), right.Numbering(culture));
            CodeRows before = left.Rowed(context, originals, Unified ? Some<Func<Option<int>, (Seq<View>, Seq<View>)>>(_ => ([], rightNumbers(None))) : None);
            CodeRows after = right.Rowed(context, modifieds, Unified ? Some<Func<Option<int>, (Seq<View>, Seq<View>)>>(line => (leftNumbers(line.Bind(Counterpart)), [])) : None);
            float reserved = Unified || !float.IsFinite(context.Width) ? 0f : context.Width / 2f;
            (Func<Key, float> leftHeight, Func<Key, float> rightHeight) = (before.Estimate(reserved), after.Estimate(reserved));
            Seq<Key> rows = shown.Map(static row => (Key)new Key.Position((uint)row)).Strict();
            HashMap<Key, (Key Original, Key Modified)> pairs = toHashMap(rows.Zip(keys));
            Option<Key> target = (before.List.Anchor.Bind(key => originals.Position(key)) || after.List.Anchor.Bind(key => modifieds.Position(key))).Map(at => rows[at]);
            View list = new Scroll(PhysicalAxis.Vertical, new List(PhysicalAxis.Vertical, rows, key => pairs.Find(key).Map(Row).IfNone(Empty)) {
                Estimate = left.Wrap ? Some<Func<Key, float>>(key => pairs.Find(key).Map(pair => float.Max(leftHeight(pair.Original), rightHeight(pair.Modified))).IfNone(0f)) : None,
                Extent = new Metric.Points(Tallest(before, after)),
                VariableExtent = true,
                Rows = StyleRole.Flex,
                Anchor = target,
                Behavior = Behavior.None with { Part = (Original.Anchor || Modified.Anchor).Bind(_ => target).Map<Part>(key => new Part.Choose(rows) { Anchor = key }) },
            }).Grown();
            return left.Wrap ? list : new Scroll(PhysicalAxis.Horizontal, list).Grown();

            View Row((Key Original, Key Modified) pair)
                => !Unified ? new Flex(PhysicalAxis.Horizontal, before.Row(pair.Original).Grown(), Divider(PhysicalAxis.Horizontal), after.Row(pair.Modified).Grown()) {
                    Gap = Gap.Row,
                }.Stretched(PhysicalAxis.Horizontal)
                    : pair.Modified is Key.Position ? before.Row(pair.Original) : after.Row(pair.Modified);
        }

        static float Tallest(CodeRows before, CodeRows after) => float.Max(before.Extent(), after.Extent());

        Option<int> Counterpart(int line)
            => aligned.Kept.Find(kept => kept.Modified.Start.Value <= line && line < kept.Modified.End.Value)
                .Map(kept => kept.Original.Start.Value + line - kept.Modified.Start.Value).Filter(at => at < Original.Lines.Count);

        (Seq<System.Range> Original, Seq<System.Range> Modified) Intraline(int line, int partner)
            => s_refined.GetOrAdd((Original.Lines[line], Modified.Lines[partner], Breaks, context.Format.Culture),
                static (pair, held) => Refined(held, pair.Original, pair.Modified, pair.Breaks), context);

        CodeView Marked(CodeView code, HashMap<int, Option<int>> changed, StyleState state, Func<(int Row, int Count, Key Original, Key Modified), Key> side,
            Func<int, int, Seq<System.Range>> refined)
            => code with {
                Wrap = Original.Wrap || Modified.Wrap,
                Folds = folds.Choose(fold => side(fold) is Key.Ordinal { Index: var start } ? Some((int)start..((int)start + fold.Count)) : None).Strict(),
                Closed = opened.Map(bound => bound.Focused(
                    held => Some(toHashSet(closing(held).Map(side))),
                    (_, closed) => toHashSet(folds.Filter(fold => !closed.Contains(side(fold))).Map(static fold => fold.Modified)))),
                MarksAt = line => code.MarksAt(line) + changed.Find(line).Map(partner => new LineMark(line) { States = [state] }.Cons(
                    partner.Map(at => refined(line, at)).IfNone([]).Map(range => new LineMark(line) { Range = range, Role = StyleRole.Mark, States = [state] }))).IfNone([]),
            };

        Option<(int Row, int Count, Key Original, Key Modified)> Folded((System.Range Original, System.Range Modified, int Row) kept, int around) {
            int lines = int.Min(kept.Original.End.Value - kept.Original.Start.Value, kept.Modified.End.Value - kept.Modified.Start.Value);
            int lead = kept.Row is 0 ? 0 : around - 1;
            int count = lines - lead - (kept.Row + lines == aligned.Rows.Count ? 0 : around);
            return count > 1 ? Some((kept.Row + lead, count, CodeView.LineKey(kept.Original.Start.Value + lead), CodeView.LineKey(kept.Modified.Start.Value + lead))) : None;
        }

        static bool Reaches(Option<Key> anchor, Key start, int count)
            => anchor.Exists(key => key is Key.Ordinal { Index: var at } && start is Key.Ordinal { Index: var first } && at > first && at < first + (uint)count);
    }
}
