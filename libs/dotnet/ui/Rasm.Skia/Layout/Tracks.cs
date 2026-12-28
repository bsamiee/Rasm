using System.Numerics;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Mounting;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Tracks(params Seq<Sizing> Sizes) {
    public bool AutoFill { get; init; }
    public Option<Key> Shared { get; init; }
}

public sealed record TrackPartition : IInterpolated<TrackPartition> {
    public int Count => Edges.Count - 1;

    public Seq<float> Edges { get; }

    private TrackPartition(Seq<float> edges) => Edges = edges;

    public static TrackPartition Equal(int count)
        => new(Fraction.Partition(int.Max(count, 0) + 1).Map(static edge => (float)edge).Strict());

    public static TrackPartition Focused(int count, int index, Fraction share) {
        ArgumentOutOfRangeException.ThrowIfNegative(index);
        ArgumentOutOfRangeException.ThrowIfGreaterThanOrEqual(index, count);
        double other = (1d - double.Max((float)share, 1d / count)) / int.Max(count - 1, 1);
        return new(toSeq(Range(0, count + 1)).Map(edge => (float)(edge <= index ? edge * other : 1d - (count - edge) * other)).Strict());
    }

    public static TrackPartition Weighted(Seq<Fraction> weights) => FromWidths(weights.Map(static weight => (float)weight));

    public static TrackPartition FromEdges(Seq<float> edges) {
        Seq<float> strict = edges.Strict();
        return strict.Count <= 1 ? Equal(0) : new([
            .. strict.Tail.Init.Scan(0f, static (prior, edge) => float.IsFinite(edge) ? float.Clamp(edge, prior, 1f) : prior),
            1f,
        ]);
    }

    public static TrackPartition FromWidths(Seq<float> widths) {
        Seq<double> offsets = widths.Scan(0d, static (total, width) => total + (float.IsFinite(width) && width > 0f ? width : 0d)).Strict();
        double sum = offsets[^1];
        return sum > 0d ? new(offsets.Map(edge => (float)(edge / sum)).Strict()) : Equal(offsets.Count - 1);
    }

    public Seq<(float Start, float End)> Spans => Edges.Zip(Edges.Tail);

    public Seq<float> Widths => Spans.Map(static span => span.End - span.Start);

    public Seq<(float Start, float End)> PixelSpans(float origin, float extent)
        => float.IsFinite(origin) && extent is > 0f and < float.PositiveInfinity
            ? FromEdges(Edges.Map(edge => edge is 0f or 1f ? edge
                : (float)((double.Round(double.FusedMultiplyAdd(edge, extent, origin), MidpointRounding.ToEven) - origin) / extent))).Spans
            : throw new ArgumentOutOfRangeException(!float.IsFinite(origin) ? nameof(origin) : nameof(extent));

    public static Seq<float> MaxWidths(Seq<TrackPartition> states, float overshoot = 1f) {
        Seq<Seq<float>> widths = states.Map(static state => state.Widths.Strict()).Strict();
        float factor = float.IsFinite(overshoot) ? float.Max(overshoot, 1f) : 1f;
        return toSeq(Range(0, widths.Map(static row => row.Count).Max(0)))
            .Map(index => float.Min(1f, widths.Choose(row => row.At(index)).Max(0f) * factor)).Strict();
    }

    public Option<TrackPartition> Toward(TrackPartition to, float progress)
        => Count == to.Count && float.IsFinite(progress)
            ? Some(FromEdges(Edges.Zip(to.Edges, (left, right) => (float)double.Lerp(left, right, progress))))
            : None;

    public float Distance(TrackPartition to) => Count == to.Count
        ? Edges.Zip(to.Edges, static (left, right) => float.Abs(right - left)).Max(0f)
        : float.PositiveInfinity;
}

public sealed record TrackSample(Key Target, TrackPartition Value, NodaTime.Duration Elapsed, Seq<double> Velocities, bool Settled) {
    public Option<double> PointExtent { get; init; }
}

public sealed record TrackMotion {
    private static readonly TimingCurve s_instant = new TimingCurve.Instant();
    private readonly Seq<TimingCurve> _curves;
    private Option<(double From, double To)> Extents { get; init; }

    public Key Target { get; }
    public TrackPartition From { get; }
    public TrackPartition Value { get; }
    public NodaTime.Duration Start { get; }
    public TimingCurve Curve { get; }
    public Seq<Key> Keys { get; }

    private TrackMotion(Key target, TrackPartition from, TrackPartition to, Seq<TimingCurve> curves, NodaTime.Duration start, TimingCurve curve, Seq<Key> keys)
        => (Target, From, Value, _curves, Start, Curve, Keys) = (target, from, to, curves, start, curve, keys);

    public static TrackMotion Settled(Key target, TrackPartition partition, NodaTime.Duration now, Seq<Key> keys = default)
        => new(target, partition, partition, [], now, s_instant, keys.Strict());

    public static TrackMotion Between(Key target, TrackPartition from, TrackPartition to, NodaTime.Duration now, TimingCurve curve, Seq<Key> keys = default)
        => curve.Animates && from.Count == to.Count && from != to
            ? new(target, from, to, [], now, curve, keys.Strict())
            : Settled(target, to, now, keys);

    public static TrackMotion Between(Key target, Seq<float> from, Seq<float> to, NodaTime.Duration now, TimingCurve curve, Seq<Key> keys = default) {
        TrackPartition start = TrackPartition.FromWidths(from);
        TrackPartition end = TrackPartition.FromWidths(to);
        double before = Sum(from);
        double after = Sum(to);
        return curve.Animates && start.Count == end.Count && (start != end || before.CompareTo(after) is not 0)
            ? new TrackMotion(target, start, end, [], now, curve, keys.Strict()) { Extents = Some((before, after)) }
            : Settled(target, end, now, keys) with { Extents = Some((after, after)) };
    }

    public Option<double> PointExtent => Extents.Map(static extents => extents.To);

    public TrackSample Sample(NodaTime.Duration now) {
        NodaTime.Duration elapsed = NodaTime.Duration.Max(NodaTime.Duration.Zero, now - Start);
        (double before, double after) = Extents.IfNone((1d, 1d));
        Seq<(double Edge, double Velocity, bool Moving)> samples = From.Edges.Zip(Value.Edges, (start, end) => (Start: start * before, End: end * after))
            .Map((edges, index) => edges.Start.CompareTo(edges.End) is 0 ? (Edge: edges.End, Velocity: 0d, Moving: false)
                : _curves.At(index).IfNone(Curve).At(elapsed).Match(
                    Some: at => (Edge: double.Lerp(edges.Start, edges.End, at.Progress),
                        Velocity: double.IsFinite(at.Rate) ? at.Rate * (edges.End - edges.Start) : 0d, Moving: true),
                    None: () => (Edge: edges.End, Velocity: 0d, Moving: false))).Strict();
        double extent = double.Max(0d, samples.Last.Map(static sample => sample.Edge).IfNone(after));
        Seq<double> edges = samples.Scan(0d, (prior, sample) => double.Clamp(sample.Edge, prior, extent)).Tail.Strict();
        bool settled = samples.ForAll(static sample => !sample.Moving);
        TrackPartition shown = settled ? Value : extent is 0d ? TrackPartition.Equal(Value.Count)
            : TrackPartition.FromEdges(edges.Map(edge => (float)(edge / extent)));
        return new(Target, shown, elapsed,
            samples.Zip(edges, static (sample, edge) => sample.Edge.CompareTo(edge) is 0 ? sample.Velocity : 0d).Strict(), settled) {
            PointExtent = Extents.Map(_ => extent),
        };
    }

    public TrackMotion Retarget(Key target, TrackPartition to, NodaTime.Duration now, TimingCurve curve, Seq<Key> keys = default)
        => Retarget(target, to, PointExtent, now, curve, keys);

    public TrackMotion Retarget(Key target, Seq<float> to, NodaTime.Duration now, TimingCurve curve, Seq<Key> keys = default)
        => Retarget(target, TrackPartition.FromWidths(to), Some(Sum(to)), now, curve, keys);

    private TrackMotion Retarget(Key target, TrackPartition to, Option<double> extent, NodaTime.Duration now, TimingCurve curve, Seq<Key> keys) {
        Seq<Key> order = keys.IsEmpty && Keys.Count == to.Count ? Keys : keys.Strict();
        bool sameKeys = Keys == order;
        return (Target == target && Value == to && Curve == curve && sameKeys && PointExtent == extent, curve.Animates && to.Count == Value.Count && sameKeys) switch {
            (true, _) => this,
            (false, false) => AtTarget(),
            (false, true) => Retimed(Sample(now)),
        };

        TrackMotion AtTarget() => Settled(target, to, now, order) with { Extents = extent.Map(points => (points, points)) };

        TrackMotion Retimed(TrackSample sample) {
            double before = sample.PointExtent.IfNone(() => extent.IfNone(1d));
            double after = extent.IfNone(1d);
            double velocityScale = sample.PointExtent.IsNone ? before : 1d;
            Seq<TimingCurve> curves = sample.Value.Edges.Zip(to.Edges, (start, end) => end * after - start * before)
                .Zip(sample.Velocities, (change, rate) => change is 0d ? s_instant : curve.WithVelocity(velocityScale * rate / change)).Strict();
            return curves.ForAll(static item => !item.Animates)
                ? AtTarget() : new TrackMotion(target, sample.Value, to, curves, now, curve, order) { Extents = extent.Map(_ => (before, after)) };
        }
    }

    private static double Sum(Seq<float> widths) => widths.Sum(static width => width is > 0f and < float.PositiveInfinity ? (double)width : 0d);
}

public sealed class VirtualExtentIndex {
    private readonly double[] _starts;
    private readonly float[] _extents;
    private readonly FrozenDictionary<Key, int> _positions;
    private readonly float _defaultExtent;
    private readonly Option<Func<Key, float>> _estimate;
    private readonly Option<Func<Key, float>> _exact;

    public Seq<Key> Keys { get; }
    public int PerLine { get; }
    public float Gap { get; }
    public HashMap<Key, float> Measured { get; }

    private VirtualExtentIndex(Seq<Key> keys, int perLine, float defaultExtent, float gap, Option<Func<Key, float>> estimate, Option<Func<Key, float>> exact,
        double[] starts, float[] extents, FrozenDictionary<Key, int> positions, HashMap<Key, float> measured)
        => (Keys, PerLine, _defaultExtent, Gap, _estimate, _exact, _starts, _extents, _positions, Measured)
            = (keys, perLine, defaultExtent, gap, estimate, exact, starts, extents, positions, measured);

    public static VirtualExtentIndex Build(Seq<Key> keys, int perLine, float defaultExtent, float gap,
        Option<Func<Key, float>> estimate = default, HashMap<Key, float> measured = default, Option<Func<Key, float>> exact = default)
        => Build(keys, perLine, defaultExtent, gap, estimate, measured, exact, None);

    internal static VirtualExtentIndex Build(Seq<Key> keys, int perLine, float defaultExtent, float gap,
        Option<Func<Key, float>> estimate, HashMap<Key, float> measured, Option<Func<Key, float>> exact, Option<VirtualExtentIndex> prior) {
        Seq<Key> strict = keys.Strict();
        int columns = int.Max(1, perLine);
        float fallback = Usable(defaultExtent) ? defaultExtent : 1f;
        float space = float.IsFinite(gap) ? float.Max(gap, 0f) : 0f;
        return prior.Filter(held => held.PerLine == columns && held.Gap == space && held._defaultExtent == fallback
            && held.Keys == strict && held.Measured == measured && Layouts.OptionRefEqual(held._estimate, estimate)
            && Layouts.OptionRefEqual(held._exact, exact)).IfNone(Index);

        VirtualExtentIndex Index() {
            FrozenDictionary<Key, int> positions = strict.AsIterable().Select(static (key, index) => (key, index)).DistinctBy(static held => held.key)
                .ToFrozenDictionary(static held => held.key, static held => held.index);
            float[] extents = columns is 1 ? [.. strict.Map(Extent)]
                : [.. strict.AsEnumerable().Chunk(columns).Select(line => line.Max(Extent))];
            double[] starts = [.. toSeq(extents).Scan(0d, (start, extent) => start + extent + space)];
            return new(strict, columns, fallback, space, estimate, exact, starts, extents, positions, measured);
        }

        float Extent(Key key) => (exact.Map(fn => fn(key)).Filter(static value => value is >= 0f and < float.PositiveInfinity)
            || measured.Find(key).Filter(Usable) || estimate.Map(fn => fn(key)).Filter(Usable)).IfNone(fallback);
        static bool Usable(float extent) => extent is > 0f and < float.PositiveInfinity;
    }

    public int Count => Keys.Count;

    public int LineCount => _extents.Length;

    public float Total => LineCount is 0 ? 0f : (float)(_starts[^2] + _extents[^1]);

    public (float Start, float Extent) LineSpan(int line)
        => line >= 0 && line < LineCount ? ((float)_starts[line], _extents[line]) : (0f, 0f);

    public Option<(int Line, int Track, float Start, float Extent)> SlotOf(Key key)
        => _positions.TryGetValue(key, out int index) && int.DivRem(index, PerLine) is var slot
            ? Some((Line: slot.Quotient, Track: slot.Remainder, Start: (float)_starts[slot.Quotient], Extent: _extents[slot.Quotient])) : None;

    public Option<(float Start, float Extent)> SpanOf(Key key)
        => SlotOf(key).Map(static slot => (slot.Start, slot.Extent));

    public int LineAt(float offset)
        => LineCount <= 1 || float.IsNaN(offset) || offset <= 0f ? 0
            : offset >= Total ? LineCount - 1
            : System.Array.BinarySearch(_starts, 0, LineCount, (double)offset) switch {
                >= 0 and var found => found,
                var missing => int.Clamp(~missing - 1, 0, LineCount - 1),
            };

    public (int FirstLine, int LastLine) VisibleLines(float low, float high) {
        int first = LineAt(low);
        return LineCount is 0 ? (0, -1) : (first, int.Max(first, LineAt(high)));
    }

    public Option<Key> FirstVisibleKey(float offset) => Keys.At(LineAt(offset) * PerLine);

    public float AnchorDelta(VirtualExtentIndex prior, float currentOffset, Option<Key> explicitAnchor = default) {
        int first = prior.LineAt(currentOffset) * prior.PerLine;
        return (explicitAnchor.Filter(key => prior._positions.ContainsKey(key) && _positions.ContainsKey(key))
            || prior.Keys.Skip(first).Find(_positions.ContainsKey)
            || prior.Keys.Take(first).Rev().Find(_positions.ContainsKey)).Map(key =>
                (float)(_starts[_positions[key] / PerLine] - prior._starts[prior._positions[key] / prior.PerLine])).Filter(float.IsFinite).IfNone(0f);
    }
}

internal sealed record Ruler(int Count, float Total, Func<int, (float Start, float Extent)> At) {
    internal static Ruler Uniform(int count, float extent, float gap)
        => new(count, (float)((double)count * extent + (double)gap * int.Max(0, count - 1)), index => ((float)(index * ((double)extent + gap)), extent));

    internal static Ruler Of(Seq<float> extents, float gap) {
        Seq<(double Start, float Extent)> spans = extents.Offsets(0d, (start, extent) => start + extent + gap, static (extent, start) => (Start: start, Extent: extent)).Strict();
        return new(spans.Count, spans.Last.Map(static last => (float)(last.Start + last.Extent)).IfNone(0f), index => {
            (double start, float extent) = spans[index];
            return ((float)start, extent);
        });
    }
}

internal sealed record Lattice(LayoutNode Layout, PhysicalAxis Axis, int Count, Option<float> Line, Seq<Sizing> Tracks, Seq<Lattice.Cell> Cells) {
    internal sealed record Cell(int Line, int Track, LayoutNode Layout) {
        internal int Down { get; init; } = 1;
        internal int Across { get; init; } = 1;
    }

    internal UnitPoint Align { get; init; }

    private float Gap => Layouts.Gap(Layout);

    internal Option<Ruler> Definite => Tracks.Traverse(size => size.Definite(Layout.Cascade.Theme)).As().Map(extents => Ruler.Of(extents, Gap));

    // --- [CELLS]

    internal static Lattice Of(LayoutNode layout, View.Grid grid) {
        int longest = grid.Rows.Map(static row => row.Count).Max(0);
        Seq<Sizing> columns = Sizes(grid.Columns, PerLine(layout, grid.Columns, PhysicalAxis.Horizontal, longest));
        int count = int.Max(1, columns.Count);
        Seq<Seq<LayoutNode>> rows = toSeq(grid.Rows.Offsets(0, static (start, cells) => start + cells.Count,
            (cells, start) => layout.Members.Skip(start).Take(cells.Count))).Strict();
        Seq<Cell> cells = longest <= count && layout.Members.ForAll(static cell => cell.View.BoxSizing.Span.IsNone)
            ? rows.Map((row, line) => row.Map((cell, track) => new Cell(line, track, cell) { Across = track == row.Count - 1 ? count - track : 1 })).Flatten().Strict()
            : Spanned(rows, count);
        return new(layout, PhysicalAxis.Vertical, cells.Map(static cell => cell.Line + cell.Down).Max(0), None, columns, cells) { Align = grid.Align };
    }

    private static Seq<Cell> Spanned(Seq<Seq<LayoutNode>> rows, int count)
        => rows.Fold((Taken: HashSet<(int Line, int Track)>(), Cursor: (Line: 0, Track: 0), Cells: Seq<Cell>()),
            (held, row) => row.Map(static (cell, index) => (Cell: cell, Index: index))
                .Fold(held with { Cursor = held.Cursor.Track > 0 ? (held.Cursor.Line + 1, 0) : held.Cursor }, (state, member) => {
                    (int down, int across) = member.Cell.View.BoxSizing.Span.Map(span => (int.Max(1, span.Rows), int.Clamp(span.Columns, 1, count))).IfNone((1, 1));
                    (int line, int track) = (from candidate in Enumerable.InfiniteSequence(state.Cursor.Line, 1)
                                             let first = candidate == state.Cursor.Line ? state.Cursor.Track : 0
                                             from column in Enumerable.Range(first, int.Max(0, count - across + 1 - first))
                                             where !Covered(candidate, column, down, across).Exists(state.Taken.Contains)
                                             select (candidate, column)).First();
                    int wide = member.Index == row.Count - 1 && member.Cell.View.BoxSizing.Span.IsNone
                        ? Enumerable.Range(track, count - track).TakeWhile(column => !state.Taken.Contains((line, column))).Count()
                        : across;
                    return (state.Taken.Union(Covered(line, track, down, wide)), (line, track + wide),
                        state.Cells.Add(new Cell(line, track, member.Cell) { Down = down, Across = wide }));
                })).Cells;

    private static Seq<(int Line, int Track)> Covered(int line, int track, int down, int across)
        => toSeq(from row in Enumerable.Range(line, down) from column in Enumerable.Range(track, across) select (row, column));

    // --- [TRACKS]

    internal static Seq<Sizing> Sizes(Tracks tracks, int count)
        => tracks switch {
            { AutoFill: true, Sizes.IsEmpty: false } => toSeq(Range(0, count)).Map(index => tracks.Sizes[index % tracks.Sizes.Count]).Strict(),
            _ => [.. tracks.Sizes.Take(count), .. Enumerable.Repeat(Sizing.Content, int.Max(0, count - tracks.Sizes.Count))],
        };

    internal static int PerLine(LayoutNode layout, Tracks tracks, PhysicalAxis across, int most) => tracks.AutoFill ? Repeats(layout, tracks, across, most) : int.Max(1, tracks.Sizes.Count);

    private static int Repeats(LayoutNode layout, Tracks tracks, PhysicalAxis across, int most) {
        int period = int.Max(1, tracks.Sizes.Count);
        float space = across.Of(layout.ContentBox.Size);
        float gap = Layouts.Gap(layout);
        Seq<Sizing> sizes = Sizes(tracks, period);
        float widest = sizes.Exists(size => size is Sizing.Fit or Sizing.Grow || (size is Sizing.Share && !float.IsFinite(space)))
            ? layout.Members.Map(member => Layouts.Basis(member, across, float.PositiveInfinity)).Max(0f)
            : 0f;
        int bound = int.Clamp((most - 1) / period + 1, 1, int.MaxValue / period);
        return period * Fitting(1, bound);

        int Fitting(int least, int last) {
            int count = least + (last - least + 1) / 2;
            float room = Layouts.WithoutGaps(space, gap, count * period);
            return least == last ? least
                : room >= 0f && count * sizes.Sum(size => (double)size.Based(widest, room, layout.Cascade.Theme)) <= MathF.BitIncrement(room)
                    ? Fitting(count, last)
                    : Fitting(least, count - 1);
        }
    }

    private Seq<(int Index, int Span, LayoutNode Layout)> Spans(PhysicalAxis along)
        => Cells.Map(cell => along == Axis ? (Index: cell.Line, Span: cell.Down, cell.Layout) : (Index: cell.Track, Span: cell.Across, cell.Layout));

    private static HashMap<int, float> Widest(Seq<(int Index, int Span, LayoutNode Layout)> spans, PhysicalAxis along)
        => toHashMap(spans.Filter(static span => span.Span is 1)
            .AggregateBy(static span => span.Index, 0f, (most, span) => float.Max(most, Layouts.Basis(span.Layout, along, float.PositiveInfinity)))
            .Select(static entry => (entry.Key, entry.Value)));

    private Ruler Ruled(PhysicalAxis along, Seq<(int Index, int Span, LayoutNode Layout)> spans, float space) {
        bool lines = along == Axis;
        float gap = Gap;
        return (lines ? Layout.Virtual.Map(static held => new Ruler(held.Index.LineCount, held.Index.Total, held.Index.LineSpan))
            || Line.Map(extent => Ruler.Uniform(Count, extent, gap)) : None).IfNone(Solved);

        Ruler Solved() {
            HashMap<int, float> widest = Widest(spans, along);
            float room = lines ? float.PositiveInfinity : Layouts.WithoutGaps(space, gap, Tracks.Count);
            SolvedTheme theme = Layout.Cascade.Theme;
            Seq<(float Basis, float Most, float Weight, float Floor, Option<int> Tier)> tracks = lines
                ? toSeq(Range(0, Count)).Map(index => (Basis: widest.Find(index).IfNone(0f), Most: float.PositiveInfinity, Weight: 0f, Floor: 0f, Tier: Option<int>.None)).Strict()
                : Tracks.Map((sizing, index) => sizing.Track(
                    float.Max(widest.Find(index).IfNone(0f), sizing is Sizing.Fit ? Layout.Columns.Find(index).IfNone(0f) : 0f), room, theme)).Strict();
            HashMap<int, float> expanded = spans.Filter(static span => span.Span > 1).Fold(HashMap<int, float>(), (held, span) => {
                Seq<(float Minimum, float Maximum, float Weight)> covered = toSeq(Range(span.Index, span.Span)).Map(index => {
                    (float basis, float most, float weight, _, _) = tracks[index];
                    float minimum = held.Find(index).IfNone(basis);
                    float growth = lines ? (index == span.Index + span.Span - 1 ? 1f : 0f) : Tracks[index] is Sizing.Fit ? 1f : weight;
                    return (Minimum: minimum, Maximum: growth > 0f ? most : minimum, Weight: growth);
                });
                float target = Layouts.WithoutGaps(Layouts.Basis(span.Layout, along, float.PositiveInfinity), gap, span.Span);
                return held.AddOrUpdateRange(Sizing.Shared(covered, target).Map((width, index) => (span.Index + index, width)));
            });
            return Ruler.Of(Layouts.Distribute(tracks.Map((track, index) =>
                (Basis: expanded.Find(index).IfNone(track.Basis), track.Most, track.Weight, track.Floor, track.Tier)), room), gap);
        }
    }

    internal float Extent(PhysicalAxis along) {
        Seq<(int Index, int Span, LayoutNode Layout)> spans = Spans(along).Strict();
        Ruler ruler = Ruled(along, spans, float.PositiveInfinity);
        return along == Axis ? ruler.Total : spans.Filter(static span => span.Span > 1)
            .Map(span => ruler.At(span.Index).Start + Layouts.Basis(span.Layout, along, float.PositiveInfinity)).Max(ruler.Total);
    }

    internal Seq<LayoutNode> Arranged(AvailableSpace available) {
        Seq<(int Index, int Span, LayoutNode Layout)> spans = Spans(available.Along).Strict();
        Ruler ruler = Ruled(available.Along, spans, available.Space);
        bool exact = available.Along == Axis && Layout.View is View.List { ExactExtent.IsSome: true };
        Seq<LayoutNode> placed = spans.Map(span => {
            (float start, float first) = ruler.At(span.Index);
            (float last, float tail) = span.Span is 1 ? (start, first) : ruler.At(span.Index + span.Span - 1);
            float extent = span.Span is 1 ? first : last + tail - start;
            float room = available.Along != Axis && span.Span > 1 && span.Index + span.Span == ruler.Count
                ? float.Max(extent, available.Space - start) : extent;
            float origin = available.Start + start;
            return exact ? Layouts.Placed(available.Pass, span.Layout, available.Along, available.Flowed(origin, room), room)
                : Layouts.Aligned(available, span.Layout, origin, room, available.Along.Of(Align));
        }).Strict();
        return Layout.View is View.Grid ? Gutter.Shared(available, Gutter.Shared(available, placed, PhysicalAxis.Vertical, index => Cells[index].Line),
            PhysicalAxis.Horizontal, index => Cells[index].Track) : placed;
    }

    internal static HashMap<Key, HashMap<int, float>> Columns(LayoutNode root)
        => !root.HasSharedColumns ? [] : toHashMap(toSeq(SuperEnumerable.TraverseDepthFirst(root, static node => node.Children.Filter(static child => child.HasSharedColumns)))
            .Bind(static layout => layout.View.Case<View.Grid>().ToSeq()
            .Bind(grid => grid.Columns.Shared.ToSeq().Map(key => (Key: key, Lattice: Of(layout, grid))))
            .Bind(held => toSeq(Widest(held.Lattice.Spans(PhysicalAxis.Horizontal), PhysicalAxis.Horizontal)
                .Filter((track, _) => held.Lattice.Tracks.At(track).Exists(static size => size is Sizing.Fit))
                .Map((track, extent) => (Grid: held.Key, Track: track, Extent: extent))
                .Values)))
            .AggregateBy(static entry => (entry.Grid, entry.Track), 0f, static (most, entry) => float.Max(most, entry.Extent))
            .GroupBy(static entry => entry.Key.Grid)
            .Select(static group => (group.Key, toHashMap(group.Select(static entry => (entry.Key.Track, entry.Value))))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class Layouts {
    private static readonly Tracks s_singleTrack = new(Sizing.Fill);

    internal static int LineTrackCount(LayoutNode layout, View.List list)
        => layout.Virtual.Map(static held => held.Index.PerLine).IfNone(() =>
            Lattice.PerLine(layout, list.Across.IfNone(s_singleTrack), list.Axis.Cross, list.Keys.Count));

    private static Lattice Listed(LayoutNode layout, View.List list, Seq<(Key Key, float Extent)> measured = default) {
        Tracks across = list.Across.IfNone(s_singleTrack);
        int perLine = Lattice.PerLine(layout, across, list.Axis.Cross, list.Keys.Count);
        float defaultExtent = list.Extent.Map(layout.Cascade.Theme.Points).IfNone(() => layout.Within(list.Rows)[LengthProperty.Extent]);
        float cross = list.Axis.Cross.Of(layout.ContentBox.Size);
        Option<(float CrossExtent, VirtualExtentIndex Index)> current = list.UsesVariableExtent
            ? Some((cross, VirtualExtentIndex.Build(list.Keys, perLine, defaultExtent, Gap(layout), list.Estimate,
                layout.Virtual.Filter(held => held.Index.PerLine == perLine && held.CrossExtent.CompareTo(cross) is 0).Map(held => {
                    HashMap<Key, float> extents = held.Index.Measured;
                    return extents.IsEmpty || held.Index.Keys == list.Keys ? extents : Retained(extents);
                }).IfNone([]).AddOrUpdateRange(measured), list.ExactExtent, layout.Virtual.Map(static held => held.Index))))
            : None;
        return new(current == layout.Virtual ? layout : layout with { Virtual = current }, list.Axis,
            list.Keys.IsEmpty ? 0 : 1 + (list.Keys.Count - 1) / perLine, current.IsSome ? None : Some(defaultExtent),
            Lattice.Sizes(across, perLine),
            layout.Members.Zip(layout.Ordinals.Map(ordinal => int.DivRem(ordinal, perLine)),
                static (member, at) => new Lattice.Cell(at.Quotient, at.Remainder, member))) { Align = list.Align };

        HashMap<Key, float> Retained(HashMap<Key, float> extents) {
            HashSet<Key> active = toHashSet(list.Keys);
            return extents.Filter((key, _) => active.Contains(key));
        }
    }

    private static Seq<(Key Key, int Index)> Visible(LayoutPass pass, Lattice lattice, View.List list) {
        LayoutNode layout = lattice.Layout;
        SKRect shown = layout.Flowed(pass.Shown.Find(layout.Path).IfNone(SKRect.Create(pass.Width, pass.Width)), pass.Mirrors);
        Vector2 offset = shown.Location - layout.ContentBox.Location;
        Vector2 viewport = shown.Size.ToPoint();
        Vector2 low = offset - viewport;
        Vector2 high = offset + 2f * viewport;
        (int first, int last) = layout.Virtual.Map(held => held.Index.VisibleLines(list.Axis.Of(low), list.Axis.Of(high)))
            .IfNone(() => lattice.Line.Map(extent => ((double)extent + Gap(layout)) switch {
                > 0d and var step => (FirstLine: FixedLine(list.Axis.Of(low), step), LastLine: FixedLine(list.Axis.Of(high), step)),
                _ => (FirstLine: 0, LastLine: lattice.Count - 1),
            }).IfNone((FirstLine: 0, LastLine: -1)));
        return lattice.Count is 0 || last < first ? [] : Window();

        int FixedLine(float at, double step) => int.Clamp(int.CreateSaturating(double.Floor(at / step)), 0, int.Max(0, lattice.Count - 1));

        Seq<(Key Key, int Index)> Window() {
            Option<Ruler> definite = lattice.Definite;
            Seq<int> tracks = toSeq(Range(0, lattice.Tracks.Count)).Filter(track => definite.Map(ruler => ruler.At(track))
                .ForAll(held => held.Start + held.Extent >= list.Axis.Cross.Of(low) && held.Start <= list.Axis.Cross.Of(high))).Strict();
            return toSeq(from line in toSeq(Range(first, last - first + 1))
                         from track in tracks
                         let index = (long)line * lattice.Tracks.Count + track
                         where index < list.Keys.Count
                         select (Key: list.Keys[(int)index], Index: (int)index)).Strict();
        }
    }

    internal static bool Listed(LayoutPass pass, LayoutNode layout)
        => layout.Bearing(NodeTrait.Listing).ForAll(node => pass.Prior.Find(node.Path).ForAll(held => held.View.Case<View.List>()
            .ForAll(list => Visible(pass with { Mirrors = held.Mirrors }, Listed(held, list), list).Map(static row => row.Key) == held.Members.Choose(static member => member.Path.Last))));

    internal static Option<SKRect> Reserved(LayoutNode layout, View.List list, Key key) {
        Lattice lattice = Listed(layout, list);
        SKRect box = layout.ContentBox;
        Option<(int Track, float Start, float Extent)> slot = lattice.Layout.Virtual.Match(
            Some: index => index.Index.SlotOf(key).Map(static held => (held.Track, held.Start, held.Extent)),
            None: () => from index in list.Keys.Position(key)
                        from extent in lattice.Line
                        let at = int.DivRem(index, lattice.Tracks.Count)
                        select (Track: at.Remainder, Start: (float)(at.Quotient * ((double)extent + Gap(layout))), Extent: extent));
        return slot.Map(held => {
            SKRect span = list.Axis.Spanned(box, list.Axis.Of(box.Location) + held.Start, held.Extent);
            return layout.Flowed(lattice.Definite.Map(ruler => ruler.At(held.Track))
                .Map(track => list.Axis.Cross.Spanned(span, list.Axis.Cross.Of(box.Location) + track.Start, track.Extent)).IfNone(span), layout.Mirrors);
        });
    }
}
