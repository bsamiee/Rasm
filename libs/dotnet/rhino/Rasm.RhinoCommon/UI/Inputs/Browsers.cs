using Eto.Drawing;
using Eto.Forms;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.Telemetry;
using Rhino.UI;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.UI.Inputs;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record BrowserRow<TItem, TKey>(Func<TItem, TKey> Key, Func<TItem, string> Label, Func<RowScope, TItem, Size, IO<Image>> Tile, Seq<TItem> Items, Size TileSize)
    : IRow<BrowserRow<TItem, TKey>>
    where TItem : notnull
    where TKey : notnull {
    public Option<TKey> Current { get; init; }
    public Func<Edit<TKey>, IO<Unit>> Chosen { get; init; } = static _ => IO.pure(unit);
    public Option<ListSearch<TItem>> Search { get; init; }
    public Func<IO<Seq<TItem>>, Seq<Command<Invoke>>> Commands { get; init; } = static _ => [];

    public RowShape Shape { get; init; } = RowShape.Filled;

    static IO<RowCells> IRow<BrowserRow<TItem, TKey>>.Realize(IO<BrowserRow<TItem, TKey>> latest, LocalizeStringPair label, RowScope scope)
        => Products.Serialized(run =>
        from owned in IO.env
        from first in latest
        from tiles in IO.lift(static () => Ref(HashMap<(TKey Key, TItem Item, Size Size), Owned<Image>>()))
        from buttons in IO.lift(static () => Ref(HashMap<TKey, Owned<ImageButton>>()))
        from keep in atomIO<Func<TItem, bool>>(static _ => true)
        from loads in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
        from asked in atomIO(HashSet<(TKey Key, TItem Item, Size Size)>())
        from grid in Containers.Frame(static () => new ControlGridLayout { Wrap = true, GridWrapMode = GridWrapMode.Horizontal, ItemPadding = RhinoLayout.Padding(RhinoLayout.PaddingType.ButtonRow) })
        from scroll in Containers.Frame(static () => new Scrollable { Border = BorderType.None, ExpandContentWidth = true, ExpandContentHeight = false })
        from placed in IO.lift(() => { scroll.Content = grid; })
        from commands in Lists.Commanded(None, first.Commands(from current in latest from kept in keep.ValueIO select current.Items.Filter(kept)), scope)
        from post in Mailboxes.Idle<TKey, (TKey Key, TItem Item, Size Size)>(arrived => run(Pictured(buttons, tiles, toSeq(arrived.Values))))
        let shown =
            from current in latest
            from kept in keep.ValueIO
            let requests = current.Items.Map(item => (Key: current.Key(item), Item: item, Size: current.TileSize)).Strict()
            let wanted = toHashSet(requests)
            from prior in asked.ValueIO
            from loaded in unless(prior == wanted,
                from cleared in Products.Clear(loads)
                from marked in writeIO(asked, wanted)
                from started in Products.Replace(loads, Loaded(current, tiles, asked, requests, scope, owned, post)).Scoped(owned)
                select unit).As()
            from arranged in Arranged(grid, current, latest, buttons, tiles, requests.Filter(request => kept(request.Item)), commands.Menu, scope, owned)
            from images in atomicIO(() => tiles.Value)
            from pruned in toSeq(images.Keys).Filter(request => !wanted.Contains(request)).TraverseM(request => Products.Clear(tiles, request).Scoped(owned)).As()
            from sized in IO.lift(() => { grid.ItemSize = current.TileSize; })
            select unit
        from keys in Subscriptions.Inline<KeyEventArgs>(h => grid.KeyDown += h, h => grid.KeyDown -= h).Attach(args => run(CommandRows.Pressed(commands.Keyed, args)))
        from content in Lists.Searched(scroll, first.Search, kept => run(writeIO(keep, kept).Bind(_ => shown)))
        select (new RowCells(content.Control, run(latest.Bind(current => content.Shown(current.Search)) >> shown >> commands.Refresh)) { Menu = commands.Menu },
            IO.lift(grid.Items.Clear).Finally(Products.Clear(loads))));

    private static IO<Unit> Arranged(
        ControlGridLayout grid, BrowserRow<TItem, TKey> current, IO<BrowserRow<TItem, TKey>> latest, Ref<HashMap<TKey, Owned<ImageButton>>> buttons, Ref<HashMap<(TKey Key, TItem Item, Size Size), Owned<Image>>> tiles,
        Seq<(TKey Key, TItem Item, Size Size)> listed, Seq<Seq<Command<Invoke>>> menu, RowScope scope, EnvIO owned)
        => from prior in atomicIO(() => buttons.Value)
           from made in listed.Filter(request => !prior.ContainsKey(request.Key)).TraverseM(request => Products.Replace(buttons, request.Key, Tiled(latest, request.Key, menu, scope)).Scoped(owned)).As()
           from held in atomicIO(() => (Buttons: buttons.Value, Tiles: tiles.Value))
           let placed = listed.Choose(request => held.Buttons.Find(request.Key).Map(button => (Button: button.Value, Request: request))).Strict()
           from faced in IO.lift(() => placed.Iter(tile => Faced(
               tile.Button, tile.Request.Size, current.Label(tile.Request.Item), held.Tiles.Find(tile.Request).Map(static image => image.Value),
               current.Current == Some(tile.Request.Key) ? SystemColors.Highlight : Colors.Transparent)))
           let controls = placed.Map(static tile => (Control)tile.Button)
           from ordered in unless(toSeq(grid.Items) == controls, IO.lift(() => {
               grid.Items.Clear();
               controls.Iter(control => grid.Items.Add(control));
           })).As()
           let kept = toHashSet(current.Items.Map(current.Key))
           from dropped in toSeq(held.Buttons.Keys).Filter(key => !kept.Contains(key)).TraverseM(key => Products.Clear(buttons, key).Scoped(owned)).As()
           select unit;

    private static IO<Unit> Pictured(Ref<HashMap<TKey, Owned<ImageButton>>> buttons, Ref<HashMap<(TKey Key, TItem Item, Size Size), Owned<Image>>> tiles, Seq<(TKey Key, TItem Item, Size Size)> arrived)
        => from held in atomicIO(() => (Buttons: buttons.Value, Tiles: tiles.Value))
           let pairs =
               from request in arrived
               from button in held.Buttons.Find(request.Key).ToSeq()
               from tile in held.Tiles.Find(request).ToSeq()
               select (Button: button.Value, Tile: tile.Value)
           from faced in IO.lift(() => pairs.Iter(static pair => pair.Button.Image = pair.Tile))
           select unit;

    private static void Faced(ImageButton button, Size size, string caption, Option<Image> image, Color background)
        => Conversions.Present((button.Size, button.ToolTip, button.Image, button.BackgroundColor) != (size, caption, image.ValueUnsafe(), background), button)
            .Iter(held => (held.Size, held.ToolTip, held.Image, held.BackgroundColor) = (size, caption, image.ValueUnsafe(), background));

    private static IO<ImageButton> Tiled(IO<BrowserRow<TItem, TKey>> latest, TKey key, Seq<Seq<Command<Invoke>>> menu, RowScope scope)
        => from made in use(static () => new ImageButton())
           from pressed in Subscriptions.On<EventArgs>(h => made.Click += h, h => made.Click -= h).Attach(_ => latest.Bind(last => last.Chosen(new Edit<TKey>.Changed(Applies: true, key))))
           from popup in unless(menu.IsEmpty, CommandRows.Menu(menu, scope).Bind(held => IO.lift(() => { made.ContextMenu = held; }))).As()
           select made;

    private static IO<Unit> Loaded(
        BrowserRow<TItem, TKey> current, Ref<HashMap<(TKey Key, TItem Item, Size Size), Owned<Image>>> tiles, Atom<HashSet<(TKey Key, TItem Item, Size Size)>> asked,
        Seq<(TKey Key, TItem Item, Size Size)> requests, RowScope scope, EnvIO owned, Func<TKey, (TKey Key, TItem Item, Size Size), IO<Unit>> post)
        => from prior in atomicIO(() => tiles.Value)
           let missing = requests.Filter(request => !prior.ContainsKey(request)).Strict()
           let lanes = int.Min(missing.Count, Environment.ProcessorCount)
           from forked in toSeq(Range(0, lanes)).TraverseM(lane => Products.Forked(
               toSeq(missing.Where((_, at) => at % lanes == lane)).TraverseM(K<IO, Unit> ((TKey Key, TItem Item, Size Size) request) =>
                   Products.Replace(tiles, request, Products.Acquired(current.Tile(scope, request.Item, request.Size))).Scoped(owned.Resources)
                       .Bind(_ => post(request.Key, request))
                       .Catch(static error => !error.IsCancellation, error => Reopened(asked, request, error))).As())).As()
           select unit;

    private static IO<Unit> Reopened(Atom<HashSet<(TKey Key, TItem Item, Size Size)>> asked, (TKey Key, TItem Item, Size Size) request, Error error)
        => from reopened in asked.SwapIO(held => held.Remove(request))
           from logged in IO.lift(() => Session.Failed(error, nameof(BrowserRow<,>)))
           select unit;
}
