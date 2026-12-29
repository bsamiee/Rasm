using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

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

    public static TrackPartition FromEdges(Seq<float> edges) {
        Seq<float> strict = edges.Strict();
        return strict.Count <= 1 ? Equal(0) : new([
            .. strict.Tail.Init.Scan(0f, static (prior, edge) => float.IsFinite(edge) ? float.Clamp(edge, prior, 1f) : prior),
            1f,
        ]);
    }

    public static TrackPartition FromWidths(Seq<float> widths) => Measured(widths).Partition;

    internal static (TrackPartition Partition, double Extent) Measured(Seq<float> widths) {
        Seq<double> offsets = widths.Scan(0d, static (total, width) => total + (float.IsFinite(width) && width > 0f ? width : 0d)).Strict();
        double sum = offsets[^1];
        return (sum > 0d ? new(offsets.Map(edge => (float)(edge / sum)).Strict()) : Equal(offsets.Count - 1), sum);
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

internal sealed record GridCell<T>(int Line, int Track, T Item) where T : notnull {
    internal TrackSpan Span { get; init; } = TrackSpan.Single;
    internal int Band { get; init; } = Line;
    internal int End => Line + Span.Rows;

    internal static Seq<GridCell<T>> Packed(Seq<Seq<T>> rows, int count, Func<T, int, Option<TrackSpan>> span)
        => rows.Fold((Free: HashMap<int, int>(), Line: 0, Track: 0, Band: 0, End: 0, Cells: Seq<GridCell<T>>()), (held, row) =>
            row.Map(static (item, index) => (Item: item, Index: index))
                .Fold(held.Track > 0 ? held with { Line = held.Line + 1, Track = 0 } : held, (state, entry) => {
                    Option<TrackSpan> stated = span(entry.Item, entry.Index);
                    TrackSpan size = stated.IfNone(TrackSpan.Single);
                    int across = int.Clamp(size.Columns, 1, count);
                    int last = count - across;
                    (int line, int track) = state.Track <= last && Available(state.Track) <= state.Line
                        ? (state.Line, state.Track)
                        : Enumerable.Range(0, last + 1).Min(start => (int.Max(state.Line + (start < state.Track ? 1 : 0), Available(start)), start));
                    int width = stated.IsNone && entry.Index == row.Count - 1
                        ? Enumerable.Range(track, count - track).TakeWhile(column => Free(column) <= line).Count() : across;
                    int height = int.Max(1, size.Rows);
                    GridCell<T> cell = new(line, track, entry.Item) {
                        Span = width == size.Columns && height == size.Rows ? size : new(width, height),
                        Band = line >= state.End ? line : state.Band,
                    };
                    return (state.Free.AddOrUpdateRange(Enumerable.Range(track, width).Select(column => (column, cell.End))),
                        line, track + width, cell.Band, int.Max(state.End, cell.End), state.Cells.Add(cell));

                    int Available(int start) => Enumerable.Range(start, across).Max(Free);
                    int Free(int column) => state.Free.Find(column).IfNone(0);
                })).Cells;
}

internal sealed record Lattice(LayoutNode Layout, PhysicalAxis Axis, int Count, Option<float> Line, Seq<Sizing> Tracks, Seq<GridCell<LayoutNode>> Cells) {
    private static readonly Tracks s_singleTrack = new(Sizing.Fill);

    internal UnitPoint Align { get; init; }

    internal Option<Ruler> Definite => Tracks.Traverse(size => size.Definite(Layout.Cascade.Theme)).As().Map(extents => Ruler.Of(extents, Layout.Gap));

    // --- [CELLS]

    internal static Lattice Of(LayoutNode layout, View.Grid grid) {
        int longest = grid.Rows.Map(static row => row.Count).Max(0);
        Seq<Sizing> columns = Sizes(grid.Columns, PerLine(layout, grid.Columns, PhysicalAxis.Horizontal, longest));
        int count = int.Max(1, columns.Count);
        Seq<Seq<LayoutNode>> rows = toSeq(grid.Rows.Offsets(0, static (start, cells) => start + cells.Count,
            (cells, start) => layout.Members.Skip(start).Take(cells.Count))).Strict();
        Seq<GridCell<LayoutNode>> cells = longest <= count && layout.Members.ForAll(static cell => cell.View.BoxSizing.Span.IsNone)
            ? rows.Map((row, line) => row.Map((cell, track) => new GridCell<LayoutNode>(line, track, cell) {
                Span = track == row.Count - 1 && row.Count < count ? new(count - track, 1) : TrackSpan.Single,
            })).Flatten().Strict()
            : GridCell<LayoutNode>.Packed(rows, count, static (cell, _) => cell.View.BoxSizing.Span);
        return new(layout, PhysicalAxis.Vertical, cells.Map(static cell => cell.End).Max(0), None, columns, cells) { Align = grid.Align };
    }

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
        float gap = layout.Gap;
        Seq<Sizing> sizes = Sizes(tracks, period);
        float widest = sizes.Exists(size => size is Sizing.Fit or Sizing.Grow || (size is Sizing.Share && !float.IsFinite(space)))
            ? layout.Members.Map(member => member.Basis(across, float.PositiveInfinity)).Max(0f)
            : 0f;
        int bound = int.Clamp((most - 1) / period + 1, 1, int.MaxValue / period);
        return period * Fitting(1, bound);

        int Fitting(int least, int last) {
            int count = least + (last - least + 1) / 2;
            float room = Extents.WithoutGaps(space, gap, count * period);
            return least == last ? least
                : room >= 0f && count * sizes.Sum(size => (double)size.Based(widest, room, layout.Cascade.Theme)) <= MathF.BitIncrement(room)
                    ? Fitting(count, last)
                    : Fitting(least, count - 1);
        }
    }

    private Seq<(int Index, int Span, LayoutNode Layout)> Spans(PhysicalAxis along)
        => Cells.Map(cell => along == Axis ? (Index: cell.Line, Span: cell.Span.Rows, Layout: cell.Item) : (Index: cell.Track, Span: cell.Span.Columns, Layout: cell.Item));

    private static HashMap<int, float> Widest(Seq<(int Index, int Span, LayoutNode Layout)> spans, PhysicalAxis along)
        => toHashMap(spans.Filter(static span => span.Span is 1)
            .AggregateBy(static span => span.Index, 0f, (most, span) => float.Max(most, span.Layout.Basis(along, float.PositiveInfinity)))
            .Select(static entry => (entry.Key, entry.Value)));

    private Ruler Ruled(PhysicalAxis along, Seq<(int Index, int Span, LayoutNode Layout)> spans, float space) {
        bool lines = along == Axis;
        float gap = Layout.Gap;
        return (lines ? Layout.Virtual.Map(static held => new Ruler(held.LineCount, held.Total, held.LineSpan))
            || Line.Map(extent => Ruler.Uniform(Count, extent, gap)) : None).IfNone(Solved);

        Ruler Solved() {
            HashMap<int, float> widest = Widest(spans, along);
            float room = lines ? float.PositiveInfinity : Extents.WithoutGaps(space, gap, Tracks.Count);
            SolvedTheme theme = Layout.Cascade.Theme;
            Seq<TrackSize> tracks = lines
                ? toSeq(Range(0, Count)).Map(index => new TrackSize(widest.Find(index).IfNone(0f))).Strict()
                : Tracks.Map((sizing, index) => sizing.Track(
                    float.Max(widest.Find(index).IfNone(0f), sizing is Sizing.Fit ? Layout.Columns.Find(index).IfNone(0f) : 0f), room, theme)).Strict();
            HashMap<int, float> expanded = spans.Filter(static span => span.Span > 1).Fold(HashMap<int, float>(), (held, span) => {
                Seq<(float Minimum, float Maximum, float Weight)> covered = toSeq(Range(span.Index, span.Span)).Map(index => {
                    (float basis, float most, float weight, _, _) = tracks[index];
                    float minimum = held.Find(index).IfNone(basis);
                    float growth = lines ? (index == span.Index + span.Span - 1 ? 1f : 0f) : Tracks[index] is Sizing.Fit ? 1f : weight;
                    return (Minimum: minimum, Maximum: growth > 0f ? most : minimum, Weight: growth);
                });
                float target = Extents.WithoutGaps(span.Layout.Basis(along, float.PositiveInfinity), gap, span.Span);
                return held.AddOrUpdateRange(Sizing.Shared(covered, target).Map((width, index) => (span.Index + index, width)));
            });
            return Ruler.Of(TrackSize.Distributed(tracks.Map((track, index) => track with { Basis = expanded.Find(index).IfNone(track.Basis) }), room), gap);
        }
    }

    internal float Extent(PhysicalAxis along) {
        Seq<(int Index, int Span, LayoutNode Layout)> spans = Spans(along).Strict();
        Ruler ruler = Ruled(along, spans, float.PositiveInfinity);
        return along == Axis ? ruler.Total : spans.Filter(static span => span.Span > 1)
            .Map(span => ruler.At(span.Index).Start + span.Layout.Basis(along, float.PositiveInfinity)).Max(ruler.Total);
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
        return Layout.View is View.Grid ? PlotMargins.Shared(available, PlotMargins.Shared(available, placed, PhysicalAxis.Vertical, index => Cells[index].Line),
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

    // --- [LISTS]

    internal static Lattice Of(LayoutNode layout, View.List list, Seq<(Key Key, float Extent)> measured = default) {
        Tracks across = list.Across.IfNone(s_singleTrack);
        int perLine = PerLine(layout, across, list.Axis.Cross, list.Keys.Count);
        float extent = list.Extent.Map(layout.Cascade.Theme.Points).IfNone(() => layout.Within(list.Rows)[LengthProperty.Extent]);
        Option<VirtualExtentIndex> index = list.UsesVariableExtent
            ? Some(VirtualExtentIndex.Of(list, perLine, list.Axis.Cross.Of(layout.ContentBox.Size), extent, layout.Gap, layout.Virtual).Measured(measured)) : None;
        return new(index == layout.Virtual ? layout : layout with { Virtual = index }, list.Axis,
            list.Keys.IsEmpty ? 0 : 1 + (list.Keys.Count - 1) / perLine, index.IsSome ? None : Some(extent),
            Sizes(across, perLine),
            layout.Members.Zip(layout.Ordinals.Map(ordinal => int.DivRem(ordinal, perLine)),
                static (member, at) => new GridCell<LayoutNode>(at.Quotient, at.Remainder, member))) { Align = list.Align };
    }

    internal static int PerLine(LayoutNode layout, View.List list)
        => layout.Virtual.Map(static held => held.PerLine).IfNone(() =>
            PerLine(layout, list.Across.IfNone(s_singleTrack), list.Axis.Cross, list.Keys.Count));

    internal Seq<(Key Key, int Index)> Visible(LayoutPass pass, View.List list) {
        SKRect shown = Layout.Flowed(pass.Shown.Find(Layout.Path).IfNone(() =>
            SKRect.Create(pass.Width, float.IsFinite(pass.Height) ? pass.Height : pass.Width)), pass.Mirrors);
        Vector2 offset = shown.Location - Layout.ContentBox.Location;
        Vector2 viewport = shown.Size.ToPoint();
        Vector2 low = offset - viewport;
        Vector2 high = offset + 2f * viewport;
        (int first, int last) = Layout.Virtual.Map(held => held.VisibleLines(list.Axis.Of(low), list.Axis.Of(high)))
            .IfNone(() => Line.Map(extent => ((double)extent + Layout.Gap) switch {
                > 0d and var step => (First: FixedLine(list.Axis.Of(low), step), Last: FixedLine(list.Axis.Of(high), step)),
                _ => (First: 0, Last: Count - 1),
            }).IfNone((First: 0, Last: -1)));
        return Count is 0 || last < first ? [] : Window();

        int FixedLine(float at, double step) => int.Clamp(int.CreateSaturating(double.Floor(at / step)), 0, int.Max(0, Count - 1));

        Seq<(Key Key, int Index)> Window() {
            Option<Ruler> definite = Definite;
            Seq<int> tracks = toSeq(Range(0, Tracks.Count)).Filter(track => definite.Map(ruler => ruler.At(track))
                .ForAll(held => held.Start + held.Extent >= list.Axis.Cross.Of(low) && held.Start <= list.Axis.Cross.Of(high))).Strict();
            return toSeq(from line in toSeq(Range(first, last - first + 1))
                         from track in tracks
                         let index = (long)line * Tracks.Count + track
                         where index < list.Keys.Count
                         select (Key: list.Keys[(int)index], Index: (int)index)).Strict();
        }
    }

    internal static bool Covers(LayoutPass pass, LayoutNode layout)
        => layout.Bearing(NodeTrait.Listing).ForAll(node => pass.Prior.Find(node.Path).ForAll(held => held.View.Case<View.List>().ForAll(list
            => Of(held, list).Visible(pass with { Mirrors = held.Mirrors }, list).Map(static row => row.Key) == held.Members.Choose(static member => member.Path.Last))));

    internal static Option<SKRect> Reserved(LayoutNode layout, View.List list, Key key) {
        Lattice lattice = Of(layout, list);
        SKRect box = layout.ContentBox;
        Option<(int Track, float Start, float Extent)> slot = lattice.Layout.Virtual.Match(
            Some: index => index.SlotOf(key),
            None: () => from index in list.Keys.Position(key)
                        from extent in lattice.Line
                        let at = int.DivRem(index, lattice.Tracks.Count)
                        select (Track: at.Remainder, Start: (float)(at.Quotient * ((double)extent + layout.Gap)), Extent: extent));
        return slot.Map(held => {
            SKRect span = list.Axis.Spanned(box, list.Axis.Of(box.Location) + held.Start, held.Extent);
            return layout.Flowed(lattice.Definite.Map(ruler => ruler.At(held.Track))
                .Map(track => list.Axis.Cross.Spanned(span, list.Axis.Cross.Of(box.Location) + track.Start, track.Extent)).IfNone(span), layout.Mirrors);
        });
    }

    internal static LayoutNode Arranged(AvailableSpace available, View.List list) {
        LayoutNode framed = available.Layout;
        bool measured = list.VariableExtent || list.Estimate.IsSome;
        Lattice lattice = Of(framed, list, measured && available.Along == list.Axis ? Measures(framed) : []);
        LayoutNode placed = lattice.Layout.Shown(lattice.Arranged(available));
        return !measured || available.Along == list.Axis ? placed
            : list.Axis == PhysicalAxis.Horizontal ? Reflow(placed) : Of(placed, list, Measures(placed)).Layout;

        Seq<(Key Key, float Extent)> Measures(LayoutNode layout)
            => layout.Members.Choose(member =>
                from key in member.Path.Last
                let value = member.Basis(list.Axis, float.PositiveInfinity)
                where value is > 0f and < float.PositiveInfinity
                select (Key: key, Extent: value));

        LayoutNode Reflow(LayoutNode layout) {
            Seq<LayoutNode> members = layout.Members.Map(static member => {
                float height = member.ContentBox.Height;
                return member.Aspect.Filter(_ => height > 0f).Map(aspect => height * aspect + 2f * member.Inset)
                    .Filter(width => width.CompareTo(member.Intrinsic.Width) is not 0)
                    .Map(width => member with { Intrinsic = new SKSize(width, member.Intrinsic.Height) }).IfNone(member);
            }).Strict();
            LayoutNode fitted = members == layout.Members ? layout : layout.WithMembers(members);
            Lattice settled = Of(fitted, list, Measures(fitted));
            return ReferenceEquals(fitted, layout) && settled.Layout.Virtual == layout.Virtual ? layout
                : settled.Layout.Shown(settled.Arranged(available with { Layout = settled.Layout, Along = list.Axis }));
        }
    }
}
