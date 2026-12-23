using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Mounting;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Controls.Collections;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Board<T>(Seq<T> Items, Func<T, Item<T>> Face, Func<T, Key> Identity, Metric Tile) : View.Component where T : notnull {
    private sealed record TilePosition(T Item, Key Key, int Row, int Column, CellSpan Span, int Band) {
        internal int End => Row + Span.Rows;
    }

    public Func<T, CellSpan> Span { get; init; } = static _ => new(1, 1);
    public Factor Cell { get; init; } = Factor.Unit;
    public Option<Bound<Selection>> Chosen { get; init; }
    public Option<Func<Option<T>, IO<Unit>>> Hovered { get; init; }
    public Option<Func<T, IO<Unit>>> Activated { get; init; }
    public Option<Func<Key, Edit<T>, IO<Unit>>> Edited { get; init; }
    public Option<SessionLayout> Layout { get; init; }
    public Func<Func<SessionLayout, SessionLayout>, IO<Unit>> Relaid { get; init; } = static _ => unitIO;
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;

    public override View Drawn(Context context) => Items.IsEmpty ? new Layers() : Tiled(context);

    private View Tiled(Context context) {
        float gap = context.Theme.Points(Gap.Cell);
        Seq<(T Item, Key Key, CellSpan Span)> items = toSeq(Items.Map(item => (Item: item, Key: Identity(item), Span: Span(item)))
            .DistinctBy(static entry => entry.Key)).Strict();
        int requested = int.CreateSaturating(items.Sum(static entry => (long)int.Max(1, entry.Span.Columns)));
        int columns = context.Theme.Points(Tile) switch {
            > 0f and < float.PositiveInfinity and var size => int.Clamp(int.CreateSaturating((context.Width + gap) / (float.Max(size, 1f) + gap)), 1, requested),
            _ => 1,
        };
        float width = float.Max(1f, Layouts.WithoutGaps(context.Width, gap, columns) / columns);
        float height = float.Max(1f, width / (float)Cell);
        Tracks tracks = new(toSeq(Enumerable.Repeat(Sizing.Fill, columns)));
        Seq<TilePosition> cells = items.Fold((Free: HashMap<int, int>(), Row: 0, Column: 0, Band: 0, End: 0, Cells: Seq<TilePosition>()), (state, entry) => {
            CellSpan wanted = entry.Span;
            CellSpan span = new(int.Clamp(wanted.Columns, 1, columns), int.Max(1, wanted.Rows));
            int last = columns - span.Columns;
            (int row, int column) = state.Column <= last && Available(state.Column) <= state.Row
                ? (state.Row, state.Column)
                : Enumerable.Range(0, last + 1).Min(start => (int.Max(state.Row + (start < state.Column ? 1 : 0), Available(start)), start));
            TilePosition cell = new(entry.Item, entry.Key, row, column, span, row >= state.End ? row : state.Band);
            return (state.Free.AddOrUpdateRange(Enumerable.Range(column, span.Columns).Select(track => (track, cell.End))),
                row, column + span.Columns, cell.Band, int.Max(state.End, cell.End), state.Cells.Add(cell));

            int Available(int start) => Enumerable.Range(start, span.Columns).Max(track => state.Free.Find(track).IfNone(0));
        }).Cells;
        Seq<(Key Key, (Seq<TilePosition> Cells, float Height) Band)> bands = toSeq(cells.GroupAdjacent(static cell => cell.Band, (start, group) => {
            Seq<TilePosition> band = toSeq(group).Strict();
            return ((Key)new Key.Named($"{nameof(Board<>)}:{band[0].Key.Identifier}"), (band, Extent(height, band.Max(static cell => cell.End) - start)));
        })).Strict();
        HashMap<Key, (Seq<TilePosition> Cells, float Height)> byBand = Keyed.Index(bands);
        HashMap<Key, (T Item, Key Band)> byCell = Keyed.Index(bands.Bind(static band => band.Band.Cells.Map(cell => (cell.Key, (cell.Item, band.Key)))));
        Selection selection = Selection.Of(Chosen);
        Option<Key> anchor = selection.Lead.Bind(byCell.Find).Map(static entry => entry.Band);
        HashSet<Key> selected = toHashSet(selection.Ordered);
        Part.Choose choose = new(cells.Map(static cell => cell.Key).Strict(), Chosen) {
            Entry = key => byCell.Find(key).Map(static entry => entry.Band).IfNone(key),
            Hovered = Hovered.Map<Func<Option<Key>, IO<Unit>>>(hover => key => hover(key.Bind(byCell.Find).Map(static entry => entry.Item))),
            Activated = Activated.Map<Func<Key, IO<Unit>>>(activate => key => IO.lift(byCell.Find(key).Map(static entry => entry.Item).ToFin(Fault.Of(SkiaReason.Missing, key))).Bind(activate)),
        };
        int rowCount = cells.Max(static cell => cell.End);
        return choose.Drawn(member => new Scroll(PhysicalAxis.Vertical, new List(PhysicalAxis.Vertical, bands.Map(static band => band.Key),
            key => byBand.Find(key).Map<View>(band => new Grid(tracks, band.Cells.Map(cell =>
                member(Placed(cell, new SKSize(Extent(width, cell.Span.Columns), Extent(height, cell.Span.Rows)), context.Format, selected.Contains(cell.Key)), cell.Key))) {
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            }).IfNone(static () => new Layers())) {
            Estimate = Some<Func<Key, float>>(key => byBand.Find(key).Map(static band => band.Height).IfNone(height)),
            Anchor = anchor,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        }) {
            Spoken = Accessible.Derived with {
                Role = AccessRole.Grid,
                Grid = new AccessGrid { RowCount = rowCount, ColumnCount = columns },
                Collection = new AccessSet { SetSize = choose.Keys.Count, MultiSelectable = Chosen.IsSome && selection is Selection.Many },
            },
        }.Grown());

        float Extent(float size, int count) => count * size + (count - 1) * gap;
    }

    private View Placed(TilePosition cell, SKSize footprint, QuantityFormat format, bool selected) {
        Item<T> face = Face(cell.Item).In(format.Culture);
        Snapshot<T> held = new([cell.Item], (property, edit) => Edited.Map(edited => edited(cell.Key, edit)).IfNone(() => IO.fail<Unit>(Fault.Of(SkiaReason.Derived, property.Key)))) {
            Format = format,
            Locked = Edited.IsNone ? [new Key.Path([])] : [],
        };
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
                Collection = new AccessSet { Selected = selected },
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
