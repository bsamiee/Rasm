using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Mounting;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Presentation.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Board<T>(Seq<T> Items, Func<T, Item<T>> Face, Func<T, Key> Identity, Metric Tile) : View.Component where T : notnull {
    public Func<T, CellSpan> Span { get; init; } = static _ => new(1, 1);
    public Factor Cell { get; init; } = Factor.Unit;
    public Option<Bound<Selection>> Chosen { get; init; }
    public Option<SessionLayout> Layout { get; init; }
    public Func<Func<SessionLayout, SessionLayout>, IO<Unit>> Relaid { get; init; } = static _ => unitIO;
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;

    private sealed record TilePosition(T Item, Key Key, int Row, int Column, CellSpan Span, int Band) {
        internal int End => Row + Span.Rows;
    }

    public override View Drawn(Context context) => Items.IsEmpty ? new Layers() : Tiled(context);

    private View Tiled(Context context) {
        int columns = context.Theme.Points(Tile) switch {
            > 0f and var size => int.Max(1, int.CreateSaturating(context.Width / size)),
            _ => 1,
        };
        float gap = context.Theme.Points(Gap.Cell);
        float width = float.Max(1f, Layouts.WithoutGaps(context.Width, gap, columns) / columns);
        float height = float.Max(1f, width / (float)Cell);
        Tracks tracks = new(toSeq(Enumerable.Repeat(Sizing.Fill, columns)));
        Seq<TilePosition> cells = Items.Fold((Free: HashMap<int, int>(), Row: 0, Column: 0, Band: 0, End: 0, Cells: Seq<TilePosition>()), (state, item) => {
            CellSpan wanted = Span(item);
            CellSpan span = new(int.Clamp(wanted.Columns, 1, columns), int.Max(1, wanted.Rows));
            int last = columns - span.Columns;
            (int row, int column) = state.Column <= last && Available(state.Column) <= state.Row
                ? (state.Row, state.Column)
                : Enumerable.Range(0, last + 1).Min(start => (int.Max(state.Row + (start < state.Column ? 1 : 0), Available(start)), start));
            TilePosition cell = new(item, Identity(item), row, column, span, row >= state.End ? row : state.Band);
            return (state.Free.AddOrUpdateRange(Enumerable.Range(column, span.Columns).Select(track => (track, cell.End))),
                row, column + span.Columns, cell.Band, int.Max(state.End, cell.End), state.Cells.Add(cell));

            int Available(int start) => Enumerable.Range(start, span.Columns).Max(track => state.Free.Find(track).IfNone(0));
        }).Cells;
        Seq<(Key Key, (Seq<TilePosition> Cells, float Height) Band)> bands = toSeq(cells.GroupAdjacent(static cell => cell.Band, (start, group) => {
            Seq<TilePosition> band = toSeq(group).Strict();
            return (Position(start), (band, Extent(height, band.Max(static cell => cell.End) - start)));
        })).Strict();
        HashMap<Key, (Seq<TilePosition> Cells, float Height)> byKey = toHashMap(bands);
        Option<Key> anchor = Selection.Of(Chosen).Lead.Bind(lead => cells.Find(cell => cell.Key == lead)).Map(static cell => Position(cell.Band));
        Part.Choose choose = new(cells.Map(static cell => cell.Key), Chosen);
        return choose.Drawn(member => new Scroll(PhysicalAxis.Vertical, new List(PhysicalAxis.Vertical, bands.Map(static band => band.Key),
            key => new Grid(tracks, byKey[key].Cells.Map(cell => member(Placed(cell, new SKSize(Extent(width, cell.Span.Columns), Extent(height, cell.Span.Rows)), context.Format), cell.Key))) {
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            }) {
            Estimate = Some<Func<Key, float>>(key => byKey[key].Height),
            Anchor = anchor,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        }) {
            Spoken = Accessible.Derived with { Role = AccessRole.Grid },
        }.Grown());

        float Extent(float size, int count) => count * size + (count - 1) * gap;

        static Key Position(int row) => new Key.Position((uint)row);
    }

    private View Placed(TilePosition cell, SKSize footprint, QuantityFormat format) {
        Item<T> face = Face(cell.Item).In(format.Culture);
        Snapshot<T> held = new([cell.Item], (_, _) => IO.fail<Unit>(Fault.Of(PresentationReason.Derived, cell.Key))) { Format = format };
        return CollectionView<T>.Card(face, held, CollectionView<T>.Bodied(face, held, cell.Key, Layout, Relaid, Pictures),
            None, Pictures, Some<View>(new Text(face.Name) { Role = TypeRole.Label }), footprint: Some(footprint)) with {
            BoxSizing = BoxSizing.Content with {
                Width = Sizing.Fill,
                Span = cell.Span,
                Aspect = Factor.Validated(footprint.Width / footprint.Height).ToOption(),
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
