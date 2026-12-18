using System.Collections.Frozen;
using System.Collections.Generic;
using System.Numerics;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Mounting;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;

namespace Rasm.UI.Layout;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Tracks(params Seq<Sizing> Sizes) {
    public bool AutoFill { get; init; }
    public Option<Key> Shared { get; init; }
}

public sealed record TrackPartition : IInterpolated<TrackPartition> {
    private readonly Seq<float> _edges;

    private TrackPartition(Seq<float> edges) => _edges = edges;

    public int Count => int.Max(0, _edges.Count - 1);

    public Seq<float> Edges => _edges;

    public Seq<(float Start, float End)> Spans => _edges.Zip(_edges.Tail);

    public Seq<float> Widths => Spans.Map(static span => span.End - span.Start).Strict();

    public Seq<(float Start, float End)> PixelSpans(float origin, float extent) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(extent);
        if (!float.IsFinite(origin)) throw new ArgumentOutOfRangeException(nameof(origin));
        if (!float.IsFinite(extent)) throw new ArgumentOutOfRangeException(nameof(extent));
        Seq<float> edges = ProjectEdges(_edges.Map(edge => edge is 0f or 1f ? edge
            : (float.Round(float.FusedMultiplyAdd(edge, extent, origin), MidpointRounding.ToEven) - origin) / extent).Strict());
        return edges.Zip(edges.Tail);
    }

    public static TrackPartition Equal(int count)
        => new(Fraction.Partition(int.Max(count, 0) + 1).Map(static edge => (float)edge).Strict());

    public static TrackPartition Focused(int count, int index, Fraction share) {
        ArgumentOutOfRangeException.ThrowIfNegative(index);
        ArgumentOutOfRangeException.ThrowIfGreaterThanOrEqual(index, count);
        double focus = double.Max((float)share, 1d / count);
        double other = (1d - focus) / int.Max(count - 1, 1);
        return new(ProjectEdges(toSeq(Range(0, count + 1)).Map(edge => (float)(edge <= index ? edge * other : 1d - (count - edge) * other)).Strict()));
    }

    public static TrackPartition Weighted(Seq<Fraction> weights) {
        Seq<double> offsets = weights.Scan(0d, static (total, weight) => total + (float)weight).Strict();
        double sum = offsets[^1];
        return sum > 0d ? new(ProjectEdges(offsets.Map(edge => (float)(edge / sum)).Strict())) : Equal(weights.Count);
    }

    public static TrackPartition FromEdges(Seq<float> edges)
        => edges.Count switch {
            <= 1 => Equal(0),
            _ => new(ProjectEdges(edges.Strict())),
        };

    public static TrackPartition FromWidths(Seq<float> widths) {
        Seq<double> cleaned = widths.Map(static width => float.IsFinite(width) && width > 0f ? (double)width : 0d).Strict();
        Seq<double> offsets = cleaned.Scan(0d, static (total, width) => total + width).Strict();
        double sum = offsets[^1];
        return sum > 0d ? new(ProjectEdges(offsets.Map(edge => (float)(edge / sum)).Strict())) : Equal(cleaned.Count);
    }

    public static Seq<float> MaxWidths(Seq<TrackPartition> states, float overshoot = 1f) {
        Seq<TrackPartition> strict = states.Filter(static state => state.Count > 0).Strict();
        if (strict.IsEmpty) return [];
        int count = strict.Map(static state => state.Count).Max(0);
        float factor = float.IsFinite(overshoot) && overshoot > 1f ? overshoot : 1f;
        return toSeq(Range(0, count))
            .Map(index => float.Min(1f, strict.Choose(state => state.Widths.At(index)).Max(0f) * factor))
            .Strict();
    }

    public Option<TrackPartition> Toward(TrackPartition to, float progress)
        => _edges.Count == to._edges.Count && float.IsFinite(progress)
            ? Some(new TrackPartition(ProjectEdges(_edges.Zip(to._edges, (left, right) => (float)((1d - progress) * left + progress * right)).Strict())))
            : None;

    public float Distance(TrackPartition to) => _edges.Count == to._edges.Count
        ? _edges.Zip(to._edges, static (left, right) => float.Abs(right - left)).Fold(0f, float.Max)
        : float.PositiveInfinity;

    private static Seq<float> ProjectEdges(Seq<float> raw) {
        int count = raw.Count;
        if (count <= 1) return [0f];
        float[] projected = new float[count];
        projected[0] = 0f;
        projected[count - 1] = 1f;
        float previous = 0f;
        for (int i = 1; i < count - 1; i++) {
            float candidate = float.IsFinite(raw[i]) ? raw[i] : previous;
            previous = float.Clamp(candidate, previous, 1f);
            projected[i] = previous;
        }
        return toSeq(projected);
    }
}

public sealed record TrackSample(Key Target, TrackPartition Value, NodaTime.Duration Elapsed, Seq<double> Velocities, bool Settled);

public sealed record TrackMotion {
    private readonly Seq<float> _from;
    private readonly Seq<float> _to;
    private readonly Seq<TimingCurve> _curves;

    private TrackMotion(Key target, Seq<float> from, Seq<float> to, Seq<TimingCurve> curves, NodaTime.Duration start, TimingCurve curve)
        => (Target, _from, _to, _curves, Start, Curve) = (target, from, to, curves, start, curve);

    public Key Target { get; }
    public TrackPartition From => TrackPartition.FromEdges(_from);
    public TrackPartition Value => TrackPartition.FromEdges(_to);
    public NodaTime.Duration Start { get; }
    public TimingCurve Curve { get; }

    public static TrackMotion Settled(Key target, TrackPartition partition, NodaTime.Duration now) {
        Seq<float> edges = partition.Edges;
        TimingCurve instant = new TimingCurve.Instant();
        return new(target, edges, edges, toSeq(Enumerable.Repeat(instant, edges.Count)).Strict(), now, instant);
    }

    public static TrackMotion Between(Key target, TrackPartition from, TrackPartition to, NodaTime.Duration now, TimingCurve curve) {
        if (!curve.Animates || from.Count != to.Count || from == to)
            return Settled(target, to, now);
        Seq<float> startEdges = from.Edges;
        Seq<float> endEdges = to.Edges;
        Seq<TimingCurve> curves = startEdges.Zip(endEdges, (a, b) => a == b ? new TimingCurve.Instant() : curve).Strict();
        return new(target, startEdges, endEdges, curves, now, curve);
    }

    public TrackSample Sample(NodaTime.Duration now) {
        NodaTime.Duration elapsed = NodaTime.Duration.Max(NodaTime.Duration.Zero, now - Start);
        int count = _to.Count;
        if (count <= 1) return new(Target, TrackPartition.Equal(0), elapsed, [0d], true);
        float[] edges = new float[count];
        double[] velocities = new double[count];
        bool settled = true;
        edges[0] = 0f;
        edges[count - 1] = 1f;
        for (int i = 1; i < count - 1; i++) {
            float start = _from[i];
            float end = _to[i];
            double delta = end - start;
            if (double.Abs(delta) <= 1e-6) {
                edges[i] = end;
                velocities[i] = 0d;
                continue;
            }
            Option<(double Progress, double Rate)> at = _curves[i].At(elapsed);
            if (at is { IsSome: true }) {
                (double progress, double rate) = at.IfNone((1d, 0d));
                edges[i] = (float)(start + delta * progress);
                velocities[i] = double.IsFinite(rate) ? rate * delta : 0d;
                settled = false;
            } else {
                edges[i] = end;
                velocities[i] = 0d;
            }
        }
        return new(Target, TrackPartition.FromEdges(toSeq(edges)), elapsed, toSeq(velocities), settled);
    }

    public TrackMotion Retarget(Key target, TrackPartition to, NodaTime.Duration now, TimingCurve curve) {
        if (Target == target && Value == to && Curve == curve) return this;
        if (!curve.Animates || to.Count != Value.Count) return Settled(target, to, now);
        TrackSample sample = Sample(now);
        Seq<float> current = sample.Value.Edges;
        Seq<float> next = to.Edges;
        Seq<TimingCurve> curves = toSeq(Range(0, next.Count)).Map(i => {
            double delta = next[i] - current[i];
            if (double.Abs(delta) <= 1e-6) return (TimingCurve)new TimingCurve.Instant();
            double normalizedVelocity = sample.Velocities.At(i).IfNone(0d) / delta;
            return curve.WithVelocity(double.IsFinite(normalizedVelocity) ? normalizedVelocity : 0d);
        }).Strict();
        return curves.ForAll(static item => !item.Animates)
            ? Settled(target, to, now)
            : new(target, current, next, curves, now, curve);
    }
}

public sealed class VirtualExtentIndex {
    private readonly double[] _lineStarts;
    private readonly float[] _lineExtents;
    private readonly FrozenDictionary<Key, int> _positions;

    private VirtualExtentIndex(Seq<Key> keys, int perLine, float gap, double[] lineStarts, float[] lineExtents,
        FrozenDictionary<Key, int> positions, HashMap<Key, float> measured)
        => (Keys, PerLine, Gap, _lineStarts, _lineExtents, _positions, Measured)
            = (keys, perLine, gap, lineStarts, lineExtents, positions, measured);

    public Seq<Key> Keys { get; }
    public int Count => Keys.Count;
    public int PerLine { get; }
    public int LineCount => _lineExtents.Length;
    public float Gap { get; }
    public float Total => LineCount is 0 ? 0f : (float)(_lineStarts[LineCount - 1] + _lineExtents[LineCount - 1]);
    public HashMap<Key, float> Measured { get; }

    public static VirtualExtentIndex Build(Seq<Key> keys, int perLine, float defaultExtent, float gap,
        Option<Func<Key, float>> estimate = default, HashMap<Key, float> measured = default) {
        Seq<Key> strict = keys.Strict();
        int columns = int.Max(1, perLine);
        int lines = strict.Count is 0 ? 0 : (strict.Count + columns - 1) / columns;
        float safeDefault = float.IsFinite(defaultExtent) && defaultExtent > 0f ? defaultExtent : 1f;
        float safeGap = float.IsFinite(gap) && gap >= 0f ? gap : 0f;

        Dictionary<Key, int> positions = new(strict.Count);
        double[] starts = new double[lines];
        float[] extents = new float[lines];

        double cursor = 0d;
        for (int line = 0; line < lines; line++) {
            float lineExtent = 0f;
            int first = line * columns;
            int end = int.Min(strict.Count, first + columns);
            for (int index = first; index < end; index++) {
                Key key = strict[index];
                positions.TryAdd(key, index);
                float extent = measured.Find(key)
                    .Filter(static value => float.IsFinite(value) && value > 0f)
                    .IfNone(() => estimate.Map(fn => fn(key)).Filter(static value => float.IsFinite(value) && value > 0f).IfNone(safeDefault));
                lineExtent = float.Max(lineExtent, extent);
            }
            starts[line] = cursor;
            extents[line] = lineExtent;
            cursor += lineExtent + safeGap;
        }

        return new(strict, columns, safeGap, starts, extents, positions.ToFrozenDictionary(), measured);
    }

    public (float Start, float Extent) LineSpan(int line)
        => line >= 0 && line < LineCount ? ((float)_lineStarts[line], _lineExtents[line]) : (0f, 0f);

    public Option<(int Line, int Track, float Start, float Extent)> SlotOf(Key key) {
        if (!_positions.TryGetValue(key, out int index)) return None;
        (int line, int track) = int.DivRem(index, PerLine);
        return Some((line, track, (float)_lineStarts[line], _lineExtents[line]));
    }

    public Option<(float Start, float Extent)> SpanOf(Key key)
        => SlotOf(key).Map(static slot => (slot.Start, slot.Extent));

    public int LineAt(float offset) {
        if (LineCount <= 1 || !float.IsFinite(offset) || offset <= 0f) return 0;
        if (offset >= Total) return LineCount - 1;
        int found = Array.BinarySearch(_lineStarts, (double)offset);
        return found >= 0 ? found : int.Clamp(~found - 1, 0, LineCount - 1);
    }

    public (int FirstLine, int LastLine) VisibleLines(float low, float high) {
        if (LineCount is 0) return (0, -1);
        int first = LineAt(low);
        int last = LineAt(high);
        return (first, int.Max(first, last));
    }

    public Option<Key> FirstVisibleKey(float offset) {
        if (LineCount is 0) return None;
        int line = LineAt(offset);
        return Keys.At(line * PerLine);
    }

    public float AnchorDelta(VirtualExtentIndex prior, float currentOffset, Option<Key> explicitAnchor = default)
        => (from anchor in explicitAnchor | prior.FirstVisibleKey(currentOffset)
            from was in prior.SpanOf(anchor)
            from now in SpanOf(anchor)
            let delta = now.Start - was.Start
            where float.IsFinite(delta)
            select delta).IfNone(0f);

    internal Ruler ToRuler() => new(LineCount, Total, LineSpan);
}

internal sealed record Ruler(int Count, float Total, Func<int, (float Start, float Extent)> At) {
    internal static Ruler Uniform(int count, float extent, float gap) => new(count, count * extent + gap * int.Max(0, count - 1), index => (index * (extent + gap), extent));

    internal static Ruler Of(Seq<float> extents, float gap) {
        Seq<(float Start, float Extent)> spans = toSeq(extents.Offsets(0f, (start, extent) => start + extent + gap,
            static (extent, start) => (Start: start, Extent: extent))).Strict();
        return new(spans.Count, spans.Last.Map(static last => last.Start + last.Extent).IfNone(0f), index => spans[index]);
    }
}

internal sealed record Lattice(LayoutNode Layout, PhysicalAxis Axis, int Count, Option<float> Line, Seq<Sizing> Tracks, Seq<Lattice.Cell> Cells) {
    internal UnitPoint Align { get; init; }
    internal Option<VirtualExtentIndex> Variable { get; init; }

    private float Gap => Layouts.Gap(Layout);

    internal Option<Ruler> Definite => Tracks.Traverse(size => size.Definite(Layout.Cascade.Theme)).As().Map(extents => Ruler.Of(extents, Gap));

    // --- [CELLS]

    internal sealed record Cell(int Line, int Track, LayoutNode Layout) {
        internal int Down { get; init; } = 1;
        internal int Across { get; init; } = 1;
    }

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
            ? Layouts.IntrinsicSize.MaxContent.Widest(layout.Members, across)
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
            .AggregateBy(static span => span.Index, 0f, (most, span) => float.Max(most, Layouts.IntrinsicSize.MaxContent.Reach(span.Layout, along)))
            .Select(static entry => (entry.Key, entry.Value)));

    private Ruler Ruled(PhysicalAxis along, Seq<(int Index, int Span, LayoutNode Layout)> spans, float space)
        => (along == Axis ? Variable.Map(static index => index.ToRuler()) : None)
            .IfNone(() => Line.Filter(_ => along == Axis).Map(extent => Ruler.Uniform(Count, extent, Gap)).IfNone(() => {
                HashMap<int, float> widest = Widest(spans, along);
                HashMap<int, float> reached = along != Axis ? widest : spans.Filter(static span => span.Span > 1).Fold(widest, (held, span) => {
                    float rest = Layouts.Basis(span.Layout, along, float.PositiveInfinity) - Gap * (span.Span - 1)
                        - toSeq(Range(span.Index, span.Span - 1)).Sum(line => held.Find(line).IfNone(0f));
                    return held.AddOrUpdate(span.Index + span.Span - 1, extent => float.Max(extent, rest), float.Max(0f, rest));
                });
                Seq<float> content = Tracks.Map((size, track) => float.Max(widest.Find(track).IfNone(0f),
                    size is Sizing.Fit ? Layout.Columns.Find(track).IfNone(0f) : 0f));
                return Ruler.Of(along == Axis
                    ? toSeq(Range(0, Count)).Map(line => reached.Find(line).IfNone(0f)).Strict()
                    : Sizing.Shared(Tracks, content, Layouts.WithoutGaps(space, Gap, Tracks.Count), Layout.Cascade.Theme), Gap);
            }));

    internal float Extent(PhysicalAxis along) {
        Seq<(int Index, int Span, LayoutNode Layout)> spans = Spans(along).Strict();
        Ruler ruler = Ruled(along, spans, float.PositiveInfinity);
        return along == Axis ? ruler.Total : spans.Filter(static span => span.Span > 1)
            .Map(span => ruler.At(span.Index).Start + Layouts.Basis(span.Layout, along, float.PositiveInfinity)).Max(ruler.Total);
    }

    internal Seq<LayoutNode> Arranged(AvailableSpace available) {
        Seq<(int Index, int Span, LayoutNode Layout)> spans = Spans(available.Along).Strict();
        Ruler ruler = Ruled(available.Along, spans, available.Space);
        return (from span in spans
                let head = ruler.At(span.Index)
                let last = span.Span is 1 ? head : ruler.At(span.Index + span.Span - 1)
                select Layouts.Aligned(available, span.Layout, available.Start + head.Start,
                    available.Along != Axis && span.Span > 1 && span.Index + span.Span == ruler.Count
                        ? available.Space - head.Start : last.Start + last.Extent - head.Start, available.Along.Of(Align))).Strict();
    }

    internal Seq<LayoutNode> Guttered(AvailableSpace available)
        => Gutter.Shared(available, Gutter.Shared(available, Arranged(available), PhysicalAxis.Vertical, index => Cells[index].Line),
            PhysicalAxis.Horizontal, index => Cells[index].Track);

    internal static HashMap<Key, HashMap<int, float>> Columns(LayoutNode root)
        => toHashMap(root.Preorder.Bind(static layout => layout.View.Case<View.Grid>().ToSeq()
            .Bind(grid => grid.Columns.Shared.ToSeq().Map(key => (Key: key, Lattice: Of(layout, grid))))
            .Bind(held => toSeq(Widest(held.Lattice.Spans(PhysicalAxis.Horizontal), PhysicalAxis.Horizontal)
                .Filter((track, _) => held.Lattice.Tracks.At(track).Exists(static size => size is Sizing.Fit))
                .Map((track, extent) => (Grid: held.Key, Track: track, Extent: extent))
                .Values)))
            .AggregateBy(static entry => (entry.Grid, entry.Track), 0f, static (most, entry) => float.Max(most, entry.Extent))
            .GroupBy(static entry => entry.Key.Grid)
            .Select(static group => (group.Key, toHashMap(group.Select(static entry => (entry.Key.Track, entry.Value))))));

    // --- [WINDOWS]

    internal int LineAt(float step, float at)
        => (step, at) switch {
            ( > 0f, > float.NegativeInfinity and < float.PositiveInfinity) => (int)float.Clamp(MathF.Floor(at / step), 0f, float.Max(0f, Count - 1)),
            (_, > 0f) => int.Max(0, Count - 1),
            _ => 0,
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class Layouts {
    internal static VirtualExtentIndex VirtualIndex(LayoutNode layout, View.List list, int perLine, float defaultExtent)
        => layout.Virtual.Filter(held => held.PerLine == perLine && held.Gap.CompareTo(Gap(layout)) is 0 && held.Keys == list.Keys && held.Measured == layout.MeasuredExtents)
            .IfNone(() => VirtualExtentIndex.Build(list.Keys, perLine, defaultExtent, Gap(layout), list.Estimate, layout.MeasuredExtents));

    internal static Lattice Listed(LayoutNode layout, View.List list) {
        Tracks across = list.Across.IfNone(() => new Tracks(Sizing.Fill));
        int perLine = Lattice.PerLine(layout, across, list.Axis.Cross, list.Keys.Count);
        float defaultExtent = list.Extent.Map(layout.Cascade.Theme.Points).IfNone(() => layout.Within(list.Rows)[StyleLength.Extent]);
        Option<VirtualExtentIndex> variable = list.UsesVariableExtent
            ? Some(VirtualIndex(layout, list, perLine, defaultExtent))
            : None;
        return new(layout, list.Axis, (list.Keys.Count + perLine - 1) / perLine,
            variable.IsSome ? None : Some(defaultExtent),
            Lattice.Sizes(across, perLine),
            layout.Members.Zip(layout.Ordinals.Map(ordinal => int.DivRem(ordinal, perLine)),
                static (member, at) => new Lattice.Cell(at.Quotient, at.Remainder, member))) {
            Align = list.Align,
            Variable = variable,
        };
    }

    internal static Seq<(Key Key, int Index)> Visible(LayoutPass pass, LayoutNode layout, View.List list) {
        Lattice lattice = Listed(layout, list);
        SKRect shown = layout.Flowed(pass.Shown.Find(layout.Path).IfNone(SKRect.Create(pass.Width, pass.Width)), pass.Mirrors);
        Vector2 offset = shown.Location - layout.ContentBox.Location;
        Vector2 viewport = shown.Size.ToPoint();
        Vector2 low = offset - viewport;
        Vector2 high = offset + 2f * viewport;
        Option<(int First, int Last)> lines = lattice.Variable.Match(
            Some: index => index.LineCount > 0 ? Some(index.VisibleLines(list.Axis.Of(low), list.Axis.Of(high))) : None,
            None: () => lattice.Line.Map(extent => {
                float step = extent + Gap(layout);
                int first = step > 0f ? lattice.LineAt(step, list.Axis.Of(low)) : 0;
                int last = step > 0f ? lattice.LineAt(step, list.Axis.Of(high)) : lattice.Count - 1;
                return (first, last);
            }));
        return lines.Map(range => {
            if (range.Last < range.First) return Seq<(Key Key, int Index)>();
            Option<Ruler> definite = lattice.Definite;
            Seq<int> tracks = toSeq(Range(0, lattice.Tracks.Count)).Filter(track => definite.Map(ruler => ruler.At(track))
                .ForAll(held => held.Start + held.Extent >= list.Axis.Cross.Of(low) && held.Start <= list.Axis.Cross.Of(high))).Strict();
            return toSeq(from line in toSeq(Range(range.First, range.Last - range.First + 1)) from track in tracks select line * lattice.Tracks.Count + track)
                .Choose(index => list.Keys.At(index).Map(key => (Key: key, Index: index))).Strict();
        }).IfNone([]);
    }

    internal static bool Listed(LayoutPass pass, LayoutNode layout)
        => layout.Bearing(NodeTrait.Listing).ForAll(path => pass.Prior.Find(path).ForAll(held => held.View.Case<View.List>()
            .ForAll(list => Visible(pass with { Mirrors = held.Mirrors }, held, list).Map(static row => row.Key) == held.Members.Choose(static member => member.Path.Last))));

    internal static Option<SKRect> Reserved(LayoutNode layout, View.List list, Key key) {
        Lattice lattice = Listed(layout, list);
        SKRect box = layout.ContentBox;
        return lattice.Variable.Match(
            Some: index => from slot in index.SlotOf(key)
                           let span = list.Axis.Spanned(box, list.Axis.Of(box.Location) + slot.Start, slot.Extent)
                           select layout.Flowed(lattice.Definite.Map(ruler => ruler.At(slot.Track))
                               .Map(track => list.Axis.Cross.Spanned(span, list.Axis.Cross.Of(box.Location) + track.Start, track.Extent)).IfNone(span), layout.Mirrors),
            None: () => from index in list.Keys.Position(key)
                        from extent in lattice.Line
                        let at = int.DivRem(index, lattice.Tracks.Count)
                        let span = list.Axis.Spanned(box, list.Axis.Of(box.Location) + at.Quotient * (extent + Gap(layout)), extent)
                        select layout.Flowed(lattice.Definite.Map(ruler => ruler.At(at.Remainder))
                            .Map(track => list.Axis.Cross.Spanned(span, list.Axis.Cross.Of(box.Location) + track.Start, track.Extent)).IfNone(span), layout.Mirrors));
    }
}
