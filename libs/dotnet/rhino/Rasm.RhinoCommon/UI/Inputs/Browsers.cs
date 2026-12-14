using Eto.Drawing;
using Eto.Forms;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.Telemetry;
using Rasm.Traversals;
using Rhino.UI;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.UI.Inputs;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record BrowserRow<TItem, TKey>(Func<TItem, TKey> Key, Func<TItem, string> Label, Func<RowScope, TItem, Size, IO<Image>> Tile, Seq<TItem> Items, Size TileSize)
    : IRow<BrowserRow<TItem, TKey>>
    where TItem : notnull
    where TKey : notnull {
    public RowValue<TKey> Current { get; init; } = RowValue.Of<TKey>();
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
        from loads in IO.lift(static () => Ref(Option<Owned<HashSet<(TKey Key, TItem Item, Size Size)>>>.None))
        from failed in atomIO(HashSet<(TKey Key, TItem Item, Size Size)>())
        from chosen in RowValue.Open(latest.Map(static row => row.Current))
        from grid in Containers.Frame(static () => new ControlGridLayout { Wrap = true, GridWrapMode = GridWrapMode.Horizontal, ItemPadding = RhinoLayout.Padding(RhinoLayout.PaddingType.ButtonRow) })
        from scroll in Containers.Frame(() => new Scrollable { Border = BorderType.None, ExpandContentWidth = true, ExpandContentHeight = false, Content = grid })
        let offered = from current in latest from kept in keep.ValueIO select current.Items.Filter(kept).Strict()
        from commands in CommandHost.Open(latest.Map(row => Seq(row.Commands(offered))), scope)
        from post in Mailboxes.Idle<TKey, (TKey Key, TItem Item, Size Size)>(arrived => run(IO.lift(() => toSeq(arrived.Values).Iter(request =>
            (from button in buttons.Value.Find(request.Key) from tile in tiles.Value.Find(request) select (Button: button.Value, Image: tile.Value)).Iter(static pair => pair.Button.Image = pair.Image)))))
        let shown =
            from current in latest
            from kept in keep.ValueIO
            let requests = current.Items.Map(item => (Key: current.Key(item), Item: item, Size: current.TileSize)).Strict()
            let wanted = toHashSet(requests)
            from prior in loads.ValueIO
            from loaded in unless(prior.Exists(held => held.Value == wanted),
                from cleared in Products.Clear(loads)
                from refused in failed.SwapIO(held => held.Intersect(wanted))
                from started in Products.Replace(loads, Loaded(current, tiles, failed, requests.Filter(request => !refused.Contains(request)), scope, owned, post).Map(_ => wanted)).Scoped(owned)
                select unit).As()
            from picked in chosen.Shown
            from arranged in Arranged(grid, current, picked, buttons, tiles, requests.Filter(request => kept(request.Item)), Tiled(chosen, commands), owned)
            from images in tiles.ValueIO
            from pruned in toSeq(images.Keys).Filter(request => !wanted.Contains(request)).MapM(request => Products.Clear(tiles, request).Scoped(owned))
            from sized in IO.lift(() => { grid.ItemSize = current.TileSize; })
            select unit
        from keys in Subscriptions.On<KeyEventArgs>(h => grid.KeyDown += h, h => grid.KeyDown -= h).Within(args => run(commands.Keyed(args)))
        from content in Lists.Searched(scroll, first.Search, latest.Map(static row => row.Search), kept => run(writeIO(keep, kept).Bind(_ => shown)))
        let whole = run(content.Shown >> shown >> commands.Refresh)
        from following in chosen.Following(whole)
        select (new RowCells(content.Control, whole >> following) { Menu = Some(commands) },
            IO.lift(grid.Items.Clear).Finally(Products.Clear(loads))));

    private static IO<Unit> Arranged(
        ControlGridLayout grid, BrowserRow<TItem, TKey> current, Option<TKey> picked, Ref<HashMap<TKey, Owned<ImageButton>>> buttons, Ref<HashMap<(TKey Key, TItem Item, Size Size), Owned<Image>>> tiles,
        Seq<(TKey Key, TItem Item, Size Size)> listed, Func<TKey, IO<ImageButton>> tiled, EnvIO owned)
        => from prior in buttons.ValueIO
           from made in listed.Filter(request => !prior.ContainsKey(request.Key)).MapM(request => Products.Replace(buttons, request.Key, tiled(request.Key)).Scoped(owned))
           from held in buttons.ValueIO
           from images in tiles.ValueIO
           let placed = listed.Choose(request => held.Find(request.Key).Map(button => (Button: button.Value, Face: (
               request.Size, current.Label(request.Item), images.Find(request).Map<Image?>(static image => image.Value).ValueUnsafe(),
               picked == Some(request.Key) ? SystemColors.Highlight : Colors.Transparent)))).Strict()
           from faced in IO.lift(() => placed.Filter(static tile => (tile.Button.Size, tile.Button.ToolTip, tile.Button.Image, tile.Button.BackgroundColor) != tile.Face)
               .Iter(static tile => (tile.Button.Size, tile.Button.ToolTip, tile.Button.Image, tile.Button.BackgroundColor) = tile.Face))
           let controls = placed.Map(static tile => (Control)tile.Button)
           from ordered in unless(toSeq(grid.Items) == controls, IO.lift(() => {
               grid.Items.Clear();
               controls.Iter(control => grid.Items.Add(control));
           })).As()
           let kept = toHashSet(current.Items.Map(current.Key))
           from dropped in toSeq(held.Keys).Filter(key => !kept.Contains(key)).MapM(key => Products.Clear(buttons, key).Scoped(owned))
           select unit;

    private static Func<TKey, IO<ImageButton>> Tiled(RowEditor<TKey> chosen, CommandHost commands)
        => key =>
            from made in use(static () => new ImageButton())
            from pressed in Subscriptions.On<EventArgs>(h => made.Click += h, h => made.Click -= h).Attach(_ => chosen.Edited(new Edit<TKey>.Changed(Applies: true, key)))
            from popup in commands.Menu
            from placed in IO.lift(() => { made.ContextMenu = popup; })
            select made;

    private static IO<Unit> Loaded(
        BrowserRow<TItem, TKey> current, Ref<HashMap<(TKey Key, TItem Item, Size Size), Owned<Image>>> tiles, Atom<HashSet<(TKey Key, TItem Item, Size Size)>> failed,
        Seq<(TKey Key, TItem Item, Size Size)> requests, RowScope scope, EnvIO owned, Func<TKey, (TKey Key, TItem Item, Size Size), IO<Unit>> post) {
        return from prior in tiles.ValueIO
               let missing = requests.Filter(request => !prior.ContainsKey(request)).Strict()
               let lanes = int.Min(missing.Count, Environment.ProcessorCount)
               from forked in toSeq(Range(0, lanes)).MapM(lane => Products.Forked(toSeq(missing.Where((_, at) => at % lanes == lane)).MapM(Load).Map(unit)))
               select unit;

        IO<Unit> Load((TKey Key, TItem Item, Size Size) request)
            => Products.Replace(tiles, request, Products.Acquired(current.Tile(scope, request.Item, request.Size))).Scoped(owned.Resources)
                .Bind(_ => post(request.Key, request))
                | @catch(static error => !error.IsCancellation, error => failed.SwapIO(held => held.TryAdd(request)).Bind(_ => IO.lift(() => Session.Failed(error, nameof(BrowserRow<,>)))));
    }
}
