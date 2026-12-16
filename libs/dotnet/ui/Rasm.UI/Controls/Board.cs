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

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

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
        Seq<(T Item, Key Key)> items = Items.Map(item => (item, Identity(item))).Strict();
        Tracks tracks = new(toSeq(Enumerable.Repeat(Sizing.Fill, columns)));
        return new Part.Choose(items.Map(static item => item.Key), Chosen).Drawn(member => new Grid(tracks,
            [items.Map(item => member(Placed(item.Item, item.Key, columns, context.Format), item.Key))]) {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        });
    }

    private View Placed(T item, Key key, int columns, QuantityFormat format) {
        Item<T> face = Face(item).In(format.Culture);
        Snapshot<T> held = new([item], (_, _) => IO.fail<Unit>(Fault.Of(UIReason.Derived, key))) { Format = format };
        CellSpan wanted = Span(item);
        CellSpan span = new(int.Clamp(wanted.Columns, 1, columns), int.Max(1, wanted.Rows));
        return CollectionView<T>.Card(face, held, CollectionView<T>.Bodied(face, held, key, Layout, Relaid, Pictures),
            None, Pictures, Some<View>(new Text(face.Name) { Role = TypeRole.Label })) with {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Span = span, Aspect = Factor.Validated(span.Columns * (float)Cell / span.Rows).ToOption() },
        };
    }
}
