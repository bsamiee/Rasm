using Rasm.UI.Plotting;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Layout;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class Layouts {

    // --- [TRACKS]

    private sealed record Lattice(PhysicalAxis Axis, int Count, Option<float> Line, Seq<Sizing> Tracks, Seq<(int Line, int Track, int Down, int Across, LayoutNode Layout)> Cells) {
        internal static Lattice Of(LayoutNode layout, View.Grid grid) {
            int longest = grid.Rows.Map(static row => row.Count).Max(0);
            Seq<Sizing> columns = Sizes(grid.Columns, PerLine(layout, grid.Columns, PhysicalAxis.Horizontal, longest, longest));
            int count = int.Max(1, columns.Count);
            Seq<(int Line, int Track, int Down, int Across, LayoutNode Layout)> cells = grid.Rows.Zip(grid.Rows.Scan(0, static (start, cells) => start + cells.Count)).Fold(
                (Taken: HashSet<(int Line, int Track)>(), Cursor: (Line: 0, Track: 0), Cells: Seq<(int Line, int Track, int Down, int Across, LayoutNode Layout)>()),
                (held, row) => toSeq(Enumerable.Range(row.Second, row.First.Count)).Fold(held with { Cursor = held.Cursor.Track > 0 ? (held.Cursor.Line + 1, 0) : held.Cursor }, (state, member) => {
                    LayoutNode cell = layout.Members[member];
                    (int down, int across) = cell.View.Spanning.Map(spanning => (int.Max(1, spanning.Rows), int.Clamp(spanning.Columns, 1, count))).IfNone((1, 1));
                    (int line, int track) = (from candidate in Enumerable.Range(state.Cursor.Line, int.MaxValue - state.Cursor.Line)
                                             let first = candidate == state.Cursor.Line ? state.Cursor.Track : 0
                                             from column in Enumerable.Range(first, int.Max(0, count - across + 1 - first))
                                             where !Covered(candidate, column, down, across).Exists(state.Taken.Contains)
                                             select (candidate, column)).First();
                    int wide = member == row.Second + row.First.Count - 1 && cell.View.Spanning.IsNone
                        ? Enumerable.Range(track, count - track).TakeWhile(column => !state.Taken.Contains((line, column))).Count()
                        : across;
                    return (state.Taken.Union(Covered(line, track, down, wide)), (line, track + wide), state.Cells.Add((line, track, down, wide, cell)));
                })).Cells;
            return new(PhysicalAxis.Vertical, cells.Map(static cell => cell.Line + cell.Down).Max(0), None, columns, cells);
        }

        internal static Lattice Of(LayoutNode layout, View.Lazy lazy) {
            int perLine = PerLine(layout, lazy.Across, lazy.Axis.Cross, lazy.Items.Count, 1);
            Seq<(int Line, int Track, int Down, int Across, LayoutNode Layout)> cells = layout.Members
                .Zip(lazy.Items.Map(static (key, index) => (Key: key, Index: index)).Filter(held => lazy.Realized.ContainsKey(held.Key)))
                .Map(held => (Line: held.Second.Index / perLine, Track: held.Second.Index % perLine, Down: 1, Across: 1, Layout: held.First));
            return new(lazy.Axis, (lazy.Items.Count + perLine - 1) / perLine, Some(lazy.Extent.IfNone(() => layout.Within(lazy.Rows).Metrics[Metric.Extent])),
                Sizes(lazy.Across, perLine), cells);
        }

        private Seq<(int Index, int Span, LayoutNode Layout)> Spans(PhysicalAxis along)
            => Cells.Map(cell => along == Axis ? (Index: cell.Line, Span: cell.Down, cell.Layout) : (Index: cell.Track, Span: cell.Across, cell.Layout));

        private Seq<(float Start, float Extent)> Tracked(LayoutNode layout, PhysicalAxis along, float space) {
            Seq<(int Index, int Span, LayoutNode Layout)> spans = Spans(along).Strict();
            HashMap<int, float> widest = toHashMap(spans.Filter(static span => span.Span is 1).GroupBy(static span => span.Index)
                .Select(index => (index.Key, IntrinsicSize.MaxContent.Widest(toSeq(index).Map(static span => span.Layout), along))));
            float gap = Gap(layout);
            return Started(layout, (along == Axis) switch {
                true => spans.Filter(static span => span.Span > 1).Fold(toSeq(Range(0, Count)).Map(line => Line.IfNone(() => widest.Find(line).IfNone(0f))).Strict(), (lines, span) =>
                    lines.Map((extent, line) => line == span.Index + span.Span - 1
                        ? float.Max(extent, Basis(span.Layout, along, float.PositiveInfinity) - Summed(lines.Skip(span.Index).Take(span.Span - 1), gap) - gap)
                        : extent).Strict()),
                false => Sizing.Shared(Tracks, Tracks.Map((_, track) => widest.Find(track).IfNone(0f)), space - (gap * float.Max(0, Tracks.Count - 1))),
            });
        }

        internal float Extent(LayoutNode layout, PhysicalAxis along) {
            Seq<(float Start, float Extent)> tracks = Tracked(layout, along, float.PositiveInfinity);
            float extent = Summed(tracks.Map(static track => track.Extent), Gap(layout));
            return along == Axis ? extent : Spans(along).Filter(static span => span.Span > 1).Map(span => tracks[span.Index].Start + Basis(span.Layout, along, float.PositiveInfinity)).Max(extent);
        }

        internal Seq<LayoutNode> Arranged(AvailableSpace available) {
            Seq<(float Start, float Extent)> tracks = Tracked(available.Layout, available.Along, available.Space);
            return from span in Spans(available.Along)
                   let head = tracks[span.Index]
                   let last = tracks[span.Index + span.Span - 1]
                   select Aligned(available, span.Layout, available.Start + head.Start,
                       available.Along != Axis && span.Span > 1 && span.Index + span.Span == tracks.Count ? available.Space - head.Start : last.Start + last.Extent - head.Start,
                       span.Layout.View.Align.Of(available.Along));
        }

        internal Seq<LayoutNode> Guttered(AvailableSpace available)
            => Gutter.Shared(available, Gutter.Shared(available, Arranged(available), PhysicalAxis.Vertical, index => Cells[index].Line), PhysicalAxis.Horizontal, index => Cells[index].Track);

        internal Option<Seq<(float Start, float Extent)>> Definite(LayoutNode layout) => Tracks.Traverse(static size => size.Definite).As().Map(extents => Started(layout, extents));

        internal int LineAt(LayoutNode layout, float extent, float at)
            => (extent + Gap(layout)) switch {
                var step when step > 0f && float.IsFinite(at) => (int)float.Clamp(MathF.Floor(at / step), 0f, float.Max(0f, Count - 1)),
                _ => at > 0f ? int.Max(0, Count - 1) : 0,
            };

        private static Seq<(int Line, int Track)> Covered(int line, int track, int down, int across)
            => toSeq(from row in Enumerable.Range(line, down) from column in Enumerable.Range(track, across) select (row, column));
    }

    private static Seq<Sizing> Sizes(Tracks tracks, int count)
        => toSeq(Range(0, count)).Map(index => tracks.Sizes.At(tracks.AutoFill ? index % int.Max(1, tracks.Sizes.Count) : index).IfNone(Sizing.Fit.Content));

    private static int PerLine(LayoutNode layout, Tracks tracks, PhysicalAxis across, int most, int least)
        => tracks.AutoFill ? Repeats(layout, tracks, across, most) : int.Max(least, tracks.Sizes.Count);

    private static int Repeats(LayoutNode layout, Tracks tracks, PhysicalAxis across, int most) {
        int period = int.Max(1, tracks.Sizes.Count);
        (float space, float gap, float widest) = (across.Of(layout.ContentBox.Size), Gap(layout), IntrinsicSize.MaxContent.Widest(layout.Members, across));
        float pattern = Sizes(tracks, period).Fold(0f, (sum, size) => sum + Based(size, widest, space) + gap);
        return period * (int)float.Clamp(MathF.Floor((space + gap) / float.Max(pattern, float.Epsilon)), 1f, float.Max(1f, MathF.Ceiling(most / (float)period)));
    }

    private static Seq<(float Start, float Extent)> Started(LayoutNode layout, Seq<float> extents) {
        float gap = Gap(layout);
        return extents.Zip(extents.Scan(0f, (start, extent) => start + extent + gap)).Map(static track => (Start: track.Second, Extent: track.First));
    }

    // --- [WINDOWS]

    internal static Seq<Key> Visible(Scene scene, LayoutNode lazy, View.Lazy node)
        => (from frame in scene.Frame(lazy.Path)
            from shown in scene.Visible(lazy.Path)
            let lattice = Lattice.Of(lazy, node)
            from extent in lattice.Line
            let lines = Window(node.Axis, lazy, frame, shown)
            let across = Window(node.Axis.Cross, lazy, frame, shown)
            let first = lattice.LineAt(lazy, extent, lines.From)
            let perLine = lattice.Tracks.Count
            let tracks = lattice.Definite(lazy)
                .Map(definite => definite.Map(static (track, index) => (Track: track, Index: index)).Filter(held => held.Track.Start + held.Track.Extent >= across.From && held.Track.Start <= across.To).Map(static held => held.Index))
                .IfNone(() => toSeq(Range(0, perLine)))
            select toSeq(from line in toSeq(Range(first, lattice.LineAt(lazy, extent, lines.To) - first + 1)) from track in tracks select (line * perLine) + track).Choose(index => node.Items.At(index))).IfNone([]);

    internal static Option<SKRect> Reserved(LayoutNode lazy, View.Lazy node, Key key)
        => from index in node.Items.Position(key)
           let lattice = Lattice.Of(lazy, node)
           from extent in lattice.Line
           let at = int.DivRem(index, lattice.Tracks.Count)
           let box = lazy.ContentBox
           let span = node.Axis.Spanned(box, node.Axis.Of(box.Location) + (at.Quotient * (extent + Gap(lazy))), extent)
           select lattice.Definite(lazy).Map(tracks => node.Axis.Cross.Spanned(span, node.Axis.Cross.Of(box.Location) + tracks[at.Remainder].Start, tracks[at.Remainder].Extent)).IfNone(span);

    private static (float From, float To) Window(PhysicalAxis axis, LayoutNode lazy, SKRect frame, SKRect shown) {
        float offset = axis.Of(shown.Location - frame.Location) - axis.Of(lazy.ContentBox.Location);
        float viewport = axis.Of(shown.Size);
        return (offset - viewport, offset + (2f * viewport));
    }
}
