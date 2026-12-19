using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Mounting;
using Rasm.UI.Parts;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record BoardCell<T>(T Item, Key Key, int Row, int Column, CellSpan Span) where T : notnull;

internal sealed record BoardBand<T>(Key Key, int StartRow, int RowCount, Seq<BoardCell<T>> Cells) where T : notnull;

internal sealed record BoardProjection<T>(int Columns, Seq<BoardBand<T>> Bands, HashMap<Key, BoardBand<T>> ByBand, Seq<Key> ItemKeys) where T : notnull {
    internal static BoardProjection<T> Project(Seq<T> items, Func<T, Key> identity, Func<T, CellSpan> spanOf, int columns) {
        int cols = int.Max(1, columns);
        Seq<BoardCell<T>> cells = items.Fold(
            (Taken: HashSet<(int Row, int Column)>(), Cursor: (Row: 0, Column: 0), Placed: Seq<BoardCell<T>>()),
            (state, item) => {
                CellSpan wanted = spanOf(item);
                CellSpan clamped = new(int.Clamp(wanted.Columns, 1, cols), int.Max(1, wanted.Rows));
                (int row, int col) = (from candidate in Enumerable.InfiniteSequence(state.Cursor.Row, 1)
                                      let first = candidate == state.Cursor.Row ? state.Cursor.Column : 0
                                      from track in Enumerable.Range(first, int.Max(0, cols - clamped.Columns + 1 - first))
                                      where !Covered(candidate, track, clamped.Rows, clamped.Columns).Exists(state.Taken.Contains)
                                      select (candidate, track)).First();
                return (
                    state.Taken.Union(Covered(row, col, clamped.Rows, clamped.Columns)),
                    (row, col + clamped.Columns),
                    state.Placed.Add(new BoardCell<T>(item, identity(item), row, col, clamped)));
            }).Placed.Strict();

        Seq<BoardBand<T>> bands = PartitionBands(cells);
        return new(cols, bands, toHashMap(bands.Map(static band => (band.Key, band))), cells.Map(static cell => cell.Key).Strict());
    }

    private static Seq<BoardBand<T>> PartitionBands(Seq<BoardCell<T>> cells) {
        if (cells.IsEmpty) return [];
        (Seq<BoardBand<T>> Done, Seq<BoardCell<T>> Current, int Start, int End) folded = cells
            .Fold((Done: Seq<BoardBand<T>>(), Current: Seq<BoardCell<T>>(), Start: 0, End: 0), static (acc, cell) => {
                int cellEnd = cell.Row + cell.Span.Rows;
                if (acc.Current.IsEmpty) return (acc.Done, [cell], cell.Row, cellEnd);
                if (cell.Row >= acc.End) {
                    BoardBand<T> finished = new(new Key.Ordinal((uint)acc.Start), acc.Start, int.Max(1, acc.End - acc.Start), acc.Current);
                    return (acc.Done.Add(finished), [cell], cell.Row, cellEnd);
                }

                return (acc.Done, acc.Current.Add(cell), acc.Start, int.Max(acc.End, cellEnd));
            });
        return folded.Current.IsEmpty
            ? folded.Done
            : folded.Done.Add(new BoardBand<T>(new Key.Ordinal((uint)folded.Start), folded.Start, int.Max(1, folded.End - folded.Start), folded.Current));
    }

    private static Seq<(int Row, int Column)> Covered(int row, int col, int rows, int cols)
        => toSeq(from r in Enumerable.Range(row, rows) from c in Enumerable.Range(col, cols) select (r, c));
}

public sealed record Board<T>(Seq<T> Items, Func<T, Item<T>> Face, Func<T, Key> Identity, Metric Tile) : View.Component where T : notnull {
    public Func<T, CellSpan> Span { get; init; } = static _ => new(1, 1);
    public Factor Cell { get; init; } = Factor.Unit;
    public Option<Bound<Selection>> Chosen { get; init; }
    public Option<SessionLayout> Layout { get; init; }
    public Func<Func<SessionLayout, SessionLayout>, IO<Unit>> Relaid { get; init; } = static _ => IO.pure(unit);
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;

    public override View Drawn(Context context) {
        float tile = context.Theme.Points(Tile);
        int columns = tile > 0f ? int.Max(1, int.CreateSaturating(context.Width / tile)) : 1;
        BoardProjection<T> projection = BoardProjection<T>.Project(Items, Identity, Span, columns);
        if (projection.Bands.IsEmpty) return new Layers();
        float gap = context.Theme.Points(Gap.Cell);
        float cellWidth = float.Max(1f, (context.Width - gap * int.Max(0, columns - 1)) / columns);
        float rowHeight = float.Max(1f, cellWidth / (float)Cell);
        Tracks tracks = new(toSeq(Enumerable.Repeat(Sizing.Fill, columns)));
        Part.Choose choose = new(projection.ItemKeys, Chosen);
        Option<Key> anchorBand = Chosen.Bind(static chosen => chosen.Value).Bind(static value => value.Lead)
            .Bind(lead => projection.Bands.Find(band => band.Cells.Exists(cell => cell.Key == lead)).Map(static band => band.Key));

        return choose.Drawn(member => new Scroll(PhysicalAxis.Vertical, new List(PhysicalAxis.Vertical, projection.Bands.Map(static band => band.Key).Strict(), bandKey =>
            projection.ByBand.Find(bandKey).Map(band => (View)new Grid(tracks, [band.Cells.Map(cell =>
                member(Placed(cell, cellWidth, rowHeight, context.Format), cell.Key))]) {
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            }).IfNone(static () => new Layers())) {
            VariableExtent = true,
            Estimate = Some<Func<Key, float>>(bandKey => projection.ByBand.Find(bandKey)
                .Map(band => band.RowCount * rowHeight + int.Max(0, band.RowCount - 1) * gap)
                .IfNone(rowHeight)),
            Anchor = anchorBand,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        }) {
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
            Spoken = Accessible.Derived with { Role = AccessRole.Grid },
        });
    }

    private View Placed(BoardCell<T> cell, float cellWidth, float rowHeight, QuantityFormat format) {
        Item<T> face = Face(cell.Item).In(format.Culture);
        Snapshot<T> held = new([cell.Item], (_, _) => IO.fail<Unit>(Fault.Of(UIReason.Derived, cell.Key))) { Format = format };
        SKSize footprint = new(cell.Span.Columns * cellWidth, cell.Span.Rows * rowHeight);
        return CollectionView<T>.Card(face, held, CollectionView<T>.Bodied(face, held, cell.Key, Layout, Relaid, Pictures),
            None, Pictures, Some<View>(new Text(face.Name) { Role = TypeRole.Label }), footprint: Some(footprint)) with {
            BoxSizing = BoxSizing.Content with {
                Width = Sizing.Fill,
                Span = cell.Span,
                Aspect = Factor.Validated(cell.Span.Columns * (float)Cell / cell.Span.Rows).ToOption(),
            },
            Spoken = Accessible.Derived with {
                Role = AccessRole.GridCell,
                Label = face.Name,
                Help = face.Note,
                Grid = new AccessGrid {
                    RowIndex = cell.Row,
                    ColumnIndex = cell.Column,
                    RowSpan = cell.Span.Rows,
                    ColumnSpan = cell.Span.Columns,
                },
            },
        };
    }
}
