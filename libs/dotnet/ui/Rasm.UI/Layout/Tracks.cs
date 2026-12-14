using Rasm.UI.Plotting;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Layout;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Ruler(int Count, float Total, Func<int, (float Start, float Extent)> At) {
    internal static Ruler Uniform(int count, float extent, float gap) => new(count, (count * extent) + (gap * int.Max(0, count - 1)), index => (index * (extent + gap), extent));

    internal static Ruler Of(Seq<float> extents, float gap) {
        Seq<(float Start, float Extent)> spans = toSeq(extents.Offsets(0f, (start, extent) => start + extent + gap, static (extent, start) => (Start: start, Extent: extent))).Strict();
        return new(spans.Count, spans.Last.Map(static last => last.Start + last.Extent).IfNone(0f), index => spans[index]);
    }
}

internal sealed record Lattice(LayoutNode Layout, PhysicalAxis Axis, int Count, Option<float> Line, Seq<Sizing> Tracks, Seq<(int Line, int Track, int Down, int Across, LayoutNode Layout)> Cells) {
    private float Gap => Layouts.Gap(Layout);

    // --- [CELLS]

    internal static Lattice Of(LayoutNode layout, View.Grid grid) {
        int longest = grid.Rows.Map(static row => row.Count).Max(0);
        Seq<Sizing> columns = Sizes(grid.Columns, PerLine(layout, grid.Columns, PhysicalAxis.Horizontal, longest, longest));
        int count = int.Max(1, columns.Count);
        Seq<Seq<LayoutNode>> rows = toSeq(grid.Rows.Offsets(0, static (start, cells) => start + cells.Count, (cells, start) => layout.Members.Skip(start).Take(cells.Count))).Strict();
        Seq<(int Line, int Track, int Down, int Across, LayoutNode Layout)> cells = longest <= count && layout.Members.ForAll(static cell => cell.View.Spanning.IsNone)
            ? rows.Map((row, line) => row.Map((cell, track) => (Line: line, Track: track, Down: 1, Across: track == row.Count - 1 ? count - track : 1, Layout: cell))).Flatten().Strict()
            : Spanned(rows, count);
        return new(layout, PhysicalAxis.Vertical, cells.Map(static cell => cell.Line + cell.Down).Max(0), None, columns, cells);
    }

    internal static Lattice Of(LayoutNode layout, View.Lazy lazy) {
        int perLine = PerLine(layout, lazy.Across, lazy.Axis.Cross, lazy.Items.Count, 1);
        return new(layout, lazy.Axis, (lazy.Items.Count + perLine - 1) / perLine, Some(lazy.Extent.IfNone(() => layout.Within(lazy.Rows).Metrics[Metric.Extent])), Sizes(lazy.Across, perLine),
            layout.Members.Zip(layout.Ordinals.Map(ordinal => int.DivRem(ordinal, perLine)), static (member, at) => (Line: at.Quotient, Track: at.Remainder, Down: 1, Across: 1, Layout: member)));
    }

    private static Seq<(int Line, int Track, int Down, int Across, LayoutNode Layout)> Spanned(Seq<Seq<LayoutNode>> rows, int count)
        => rows.Fold((Taken: HashSet<(int Line, int Track)>(), Cursor: (Line: 0, Track: 0), Cells: Seq<(int Line, int Track, int Down, int Across, LayoutNode Layout)>()),
            (held, row) => row.Map(static (cell, index) => (Cell: cell, Index: index)).Fold(held with { Cursor = held.Cursor.Track > 0 ? (held.Cursor.Line + 1, 0) : held.Cursor }, (state, member) => {
                (int down, int across) = member.Cell.View.Spanning.Map(spanning => (int.Max(1, spanning.Rows), int.Clamp(spanning.Columns, 1, count))).IfNone((1, 1));
                (int line, int track) = (from candidate in Enumerable.Range(state.Cursor.Line, int.MaxValue - state.Cursor.Line)
                                         let first = candidate == state.Cursor.Line ? state.Cursor.Track : 0
                                         from column in Enumerable.Range(first, int.Max(0, count - across + 1 - first))
                                         where !Covered(candidate, column, down, across).Exists(state.Taken.Contains)
                                         select (candidate, column)).First();
                int wide = member.Index == row.Count - 1 && member.Cell.View.Spanning.IsNone
                    ? Enumerable.Range(track, count - track).TakeWhile(column => !state.Taken.Contains((line, column))).Count()
                    : across;
                return (state.Taken.Union(Covered(line, track, down, wide)), (line, track + wide), state.Cells.Add((line, track, down, wide, member.Cell)));
            })).Cells;

    private static Seq<(int Line, int Track)> Covered(int line, int track, int down, int across)
        => toSeq(from row in Enumerable.Range(line, down) from column in Enumerable.Range(track, across) select (row, column));

    // --- [TRACKS]

    private static Seq<Sizing> Sizes(Tracks tracks, int count)
        => toSeq(Range(0, count)).Map(index => tracks.Sizes.At(tracks.AutoFill ? index % int.Max(1, tracks.Sizes.Count) : index).IfNone(Sizing.Fit.Content)).Strict();

    private static int PerLine(LayoutNode layout, Tracks tracks, PhysicalAxis across, int most, int least)
        => tracks.AutoFill ? Repeats(layout, tracks, across, most) : int.Max(least, tracks.Sizes.Count);

    private static int Repeats(LayoutNode layout, Tracks tracks, PhysicalAxis across, int most) {
        int period = int.Max(1, tracks.Sizes.Count);
        (float space, float gap, float widest) = (across.Of(layout.ContentBox.Size), Layouts.Gap(layout), Layouts.IntrinsicSize.MaxContent.Widest(layout.Members, across));
        float pattern = Sizes(tracks, period).Fold(0f, (sum, size) => sum + Layouts.Based(size, widest, space) + gap);
        return period * (int)float.Clamp(MathF.Floor((space + gap) / float.Max(pattern, float.Epsilon)), 1f, float.Max(1f, MathF.Ceiling(most / (float)period)));
    }

    private Seq<(int Index, int Span, LayoutNode Layout)> Spans(PhysicalAxis along)
        => Cells.Map(cell => along == Axis ? (Index: cell.Line, Span: cell.Down, cell.Layout) : (Index: cell.Track, Span: cell.Across, cell.Layout));

    private Ruler Ruled(PhysicalAxis along, Seq<(int Index, int Span, LayoutNode Layout)> spans, float space)
        => Line.Filter(_ => along == Axis).Map(extent => Ruler.Uniform(Count, extent, Gap)).IfNone(() => {
            HashMap<int, float> widest = spans.Filter(static span => span.Span is 1).Map(span => (span.Index, Reach: Layouts.IntrinsicSize.MaxContent.Reach(span.Layout, along)))
                .Fold(HashMap<int, float>(), static (held, span) => held.AddOrUpdate(span.Index, most => float.Max(most, span.Reach), span.Reach));
            HashMap<int, float> reached = along != Axis ? widest : spans.Filter(static span => span.Span > 1).Fold(widest, (held, span) => {
                float rest = Layouts.Basis(span.Layout, along, float.PositiveInfinity) - (Gap * (span.Span - 1)) - Range(span.Index, span.Span - 1).Fold(0f, (sum, line) => sum + held.Find(line).IfNone(0f));
                return held.AddOrUpdate(span.Index + span.Span - 1, extent => float.Max(extent, rest), float.Max(0f, rest));
            });
            return Ruler.Of(along == Axis
                ? toSeq(Range(0, Count)).Map(line => reached.Find(line).IfNone(0f)).Strict()
                : Sizing.Shared(Tracks, Tracks.Map((_, track) => widest.Find(track).IfNone(0f)), space - (Gap * int.Max(0, Tracks.Count - 1))), Gap);
        });

    internal float Extent(PhysicalAxis along) {
        Seq<(int Index, int Span, LayoutNode Layout)> spans = Spans(along).Strict();
        Ruler ruler = Ruled(along, spans, float.PositiveInfinity);
        return along == Axis ? ruler.Total : spans.Filter(static span => span.Span > 1).Map(span => ruler.At(span.Index).Start + Layouts.Basis(span.Layout, along, float.PositiveInfinity)).Max(ruler.Total);
    }

    internal Seq<LayoutNode> Arranged(AvailableSpace available) {
        Seq<(int Index, int Span, LayoutNode Layout)> spans = Spans(available.Along).Strict();
        Ruler ruler = Ruled(available.Along, spans, available.Space);
        return (from span in spans
                let head = ruler.At(span.Index)
                let last = ruler.At(span.Index + span.Span - 1)
                select Layouts.Aligned(available, span.Layout, available.Start + head.Start,
                    available.Along != Axis && span.Span > 1 && span.Index + span.Span == ruler.Count ? available.Space - head.Start : last.Start + last.Extent - head.Start,
                    span.Layout.View.Align.Of(available.Along))).Strict();
    }

    internal Seq<LayoutNode> Guttered(AvailableSpace available)
        => Gutter.Shared(available, Gutter.Shared(available, Arranged(available), PhysicalAxis.Vertical, index => Cells[index].Line), PhysicalAxis.Horizontal, index => Cells[index].Track);

    // --- [WINDOWS]

    private Option<Ruler> Definite => Tracks.Traverse(static size => size.Definite).As().Map(extents => Ruler.Of(extents, Gap));

    private int LineAt(float step, float at)
        => step > 0f && float.IsFinite(at) ? (int)float.Clamp(MathF.Floor(at / step), 0f, float.Max(0f, Count - 1)) : at > 0f ? int.Max(0, Count - 1) : 0;

    internal static Seq<Key> Visible(Scene scene, LayoutNode lazy, View.Lazy node)
        => (from frame in scene.Frame(lazy.Path)
            from shown in scene.Visible(lazy.Path)
            let lattice = Of(lazy, node)
            from extent in lattice.Line
            let step = extent + lattice.Gap
            let lines = Window(node.Axis, lazy, frame, shown)
            let across = Window(node.Axis.Cross, lazy, frame, shown)
            let first = lattice.LineAt(step, lines.From)
            let perLine = lattice.Tracks.Count
            let definite = lattice.Definite
            let tracks = toSeq(Range(0, perLine)).Filter(track => definite.Map(ruler => ruler.At(track)).ForAll(held => held.Start + held.Extent >= across.From && held.Start <= across.To)).Strict()
            select toSeq(from line in toSeq(Range(first, lattice.LineAt(step, lines.To) - first + 1)) from track in tracks select (line * perLine) + track).Choose(index => node.Items.At(index))).IfNone([]);

    internal static Option<SKRect> Reserved(LayoutNode lazy, View.Lazy node, Key key)
        => from index in node.Items.Position(key)
           let lattice = Of(lazy, node)
           from extent in lattice.Line
           let at = int.DivRem(index, lattice.Tracks.Count)
           let box = lazy.ContentBox
           let span = node.Axis.Spanned(box, node.Axis.Of(box.Location) + (at.Quotient * (extent + lattice.Gap)), extent)
           select lattice.Definite.Map(ruler => ruler.At(at.Remainder)).Map(track => node.Axis.Cross.Spanned(span, node.Axis.Cross.Of(box.Location) + track.Start, track.Extent)).IfNone(span);

    private static (float From, float To) Window(PhysicalAxis axis, LayoutNode lazy, SKRect frame, SKRect shown) {
        float offset = axis.Of(shown.Location - frame.Location) - axis.Of(lazy.ContentBox.Location);
        float viewport = axis.Of(shown.Size);
        return (offset - viewport, offset + (2f * viewport));
    }
}
