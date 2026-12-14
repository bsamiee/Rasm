using System.Globalization;
using Eto.Drawing;
using Eto.Forms;
using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Traversals;
using Rhino.UI;
using Rhino.UI.Controls;
using SuperLinq;

namespace Rasm.RhinoCommon.UI.Inputs;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ListColumn<TItem> where TItem : notnull {
    private ListColumn(Option<string> caption) => Caption = caption;

    public Option<string> Caption { get; init; }
    public bool Renames => Switch(label: static label => label.Rename.IsSome, check: static _ => false, glyph: static _ => false, progress: static _ => false);
    public bool Edits => Switch(label: static label => label.Rename.IsSome, check: static _ => true, glyph: static _ => false, progress: static _ => false);
    public bool Stretches => Switch(label: static _ => true, check: static _ => false, glyph: static _ => false, progress: static _ => true);
    internal Option<Func<TItem, IconResource>> Pictures => Switch(label: static label => label.Icon, check: static _ => None, glyph: static glyph => Some(glyph.Icon), progress: static _ => None);
    public Option<Comparison<TItem>> Order => Switch(
        label: static label => Some<Comparison<TItem>>((left, right) => Localization.LogicalSort(label.Read(left), label.Read(right))),
        check: static check => Some<Comparison<TItem>>((left, right) => check.Value.Get(left).CompareTo(check.Value.Get(right))),
        glyph: static _ => None,
        progress: static progress => Some<Comparison<TItem>>((left, right) => progress.Read(left).IfNone(-1f).CompareTo(progress.Read(right).IfNone(-1f))));

    public sealed record Label(Option<string> Caption, Func<TItem, string> Read, Option<Func<TItem, IconResource>> Icon, Option<Func<TItem, string, Fin<TItem>>> Rename)
        : ListColumn<TItem>(Caption);

    public sealed record Check(Option<string> Caption, Lens<TItem, bool> Value)
        : ListColumn<TItem>(Caption);

    public sealed record Glyph(Option<string> Caption, Func<TItem, IconResource> Icon) : ListColumn<TItem>(Caption);

    public sealed record Progress(Option<string> Caption, Func<TItem, Option<float>> Read)
        : ListColumn<TItem>(Caption);
}

public sealed record ListSearch<TItem>(string Placeholder, Func<TItem, string> Text) where TItem : notnull {
    public bool Shown { get; init; } = true;
}

public sealed record ListBranches<TItem, TKey>(Lens<TItem, Seq<TItem>> Children) where TItem : notnull where TKey : notnull {
    public RowValue<HashSet<TKey>> Expanded { get; init; } = RowValue.Of<HashSet<TKey>>();
}

public sealed record ListRow<TItem, TKey>(IterableNE<ListColumn<TItem>> Columns, Func<TItem, TKey> Key, RowValue<Seq<TItem>> Items) : IRow<ListRow<TItem, TKey>>
    where TItem : notnull
    where TKey : notnull {
    public RowValue<HashSet<TKey>> Selected { get; init; } = RowValue.Of<HashSet<TKey>>();
    public Option<ListBranches<TItem, TKey>> Branches { get; init; }
    public Option<TKey> Current { get; init; }
    public Option<Func<TItem, string>> Ordered { get; init; }
    public Option<ListSearch<TItem>> Search { get; init; }
    public Option<Func<TItem, bool>> Available { get; init; }
    public Option<Func<TItem, IO<Unit>>> Activate { get; init; }
    public Option<Func<RowEditor<Seq<TItem>>, IO<Seq<TItem>>, (Command<Invoke>.Run Add, Command<Invoke>.Run Remove)>> Pair { get; init; }
    public Func<RowEditor<Seq<TItem>>, IO<Seq<TItem>>, Seq<Command<Invoke>>> Commands { get; init; } = static (_, _) => [];
    public bool AllowMultipleSelection { get; init; }
    public bool Reorderable { get; init; }

    public RowShape Shape { get; init; } = RowShape.Filled;

    static IO<RowCells> IRow<ListRow<TItem, TKey>>.Realize(IO<ListRow<TItem, TKey>> latest, LocalizeStringPair label, RowScope scope)
        => from first in latest
           from items in RowEditor<Seq<TItem>>.Open(latest.Map(static row => row.Items))
           from selected in RowEditor<HashSet<TKey>>.Open(latest.Map(static row => row.Selected))
           from expanded in RowEditor<HashSet<TKey>>.Open(latest.Map(static row => row.Branches.Map(static branches => branches.Expanded).IfNone(static () => RowValue.Of<HashSet<TKey>>())))
           from grid in use(static () => new TreeGridView { GridLines = GridLines.None, Border = BorderType.None, AllowEmptySelection = true })
           from emphasis in IO.lift(static () => SystemFonts.Bold(SystemFonts.Label().Size))
           from list in IO.lift(static () => Atom(new ListState<TItem>([], [], [], [], None)))
           from keep in atomIO<Func<TItem, bool>>(static _ => true)
           from centered in atomIO(Option<TKey>.None)
           let chosen = IO.lift(() => Lists.Chosen<TItem>(grid).Map(static node => node.Row).Strict())
           from commands in CommandHost.Open(latest.Map(row =>
               row.Pair.Map(pair => pair(items, chosen)).Map(static pair => Seq<Command<Invoke>>(pair.Add, pair.Remove)).ToSeq().Add(row.Commands(items, chosen))), scope)
           from columned in Lists.Columned<TItem, TKey>(grid, list)
           let shown =
               from current in latest
               from held in items.Shown
               from open in expanded.Shown
               from columns in columned(current)
               from filled in Lists.Fill(grid, list, keep, current, held.IfNone([]), open)
               from opened in open.Traverse(keys => Lists.Expand(grid, list, current, keys)).As()
               from state in list.ValueIO
               from kept in IO.lift(() => ReferenceEquals(grid.DataStore, state.Store))
               from reselected in unless(kept, IO.lift(() => { grid.DataStore = state.Store; })).As()
               from prior in centered.ValueIO
               from scrolled in unless(kept && prior == current.Current,
                   from index in IO.pure(current.Current.Bind(key => Lists.Indices(current, state.Nodes.Bind(static node => node.Shown), [key]).Head))
                   from placed in IO.lift(() => index.Iter(grid.ScrollToRow))
                   from marked in writeIO(centered, current.Current.Filter(_ => index.IsSome))
                   select unit).As()
               select unit
           from selection in Values.Bound(grid, new BindableBinding<TreeGridView, Option<HashSet<TKey>>>(grid,
                   held => Some(toHashSet(Lists.Chosen<TItem>(held).Map(node => first.Key(node.Row)))),
                   (held, keys) => keys.Iter(picked => held.SelectedRows = Lists.Indices(first, list.Value.Nodes.Bind(static node => node.Shown), picked)),
                   static (held, handler) => held.SelectionChanged += handler,
                   static (held, handler) => held.SelectionChanged -= handler),
               static _ => false, None, edit => selected.Edited(edit) >> commands.Refresh)
           from editing in Subscriptions.On<GridViewCellEventArgs>(h => grid.CellEdited += h, h => grid.CellEdited -= h).Attach(args =>
               from current in latest
               from touched in list.SwapIO(static state => state with { Filled = None })
               from committed in RowItem<TItem>.Of(args.Item).Traverse(node => Lists.Changed(items, held => Lists.Replaced(current.Key, current.Branches, held, node.Row))).As()
               select unit)
           from expanding in Subscriptions.Merged(
                   Subscriptions.On<TreeGridViewItemEventArgs>(h => grid.Expanded += h, h => grid.Expanded -= h),
                   Subscriptions.On<TreeGridViewItemEventArgs>(h => grid.Collapsed += h, h => grid.Collapsed -= h)).Attach(_ =>
               from current in latest
               from state in list.ValueIO
               from opened in expanded.Edited(new Edit<HashSet<TKey>>.Changed(Applies: true, Lists.Open(current, state.Nodes)))
               select unit)
           from sorting in Subscriptions.On<GridColumnEventArgs>(h => grid.ColumnHeaderClick += h, h => grid.ColumnHeaderClick -= h).Attach(args =>
               list.SwapIO(state => state with {
                   Sorted = Some((Column: grid.Columns.IndexOf(args.Column), Descending: state.Sorted.Exists(held => held.Column == grid.Columns.IndexOf(args.Column) && !held.Descending))),
               }).Bind(_ => shown))
           from gestures in Lists.Gestures(grid, latest, items, emphasis, commands, list, shown)
           from pair in first.Pair.Traverse(declared => commands.AddRemove(latest.Map(row => row.Pair.IfNone(declared)(items, chosen)))).As()
           from paired in Lists.Paired(grid, pair)
           from content in Lists.Searched(paired, first.Search, latest.Map(static row => row.Search), kept => writeIO(keep, kept).Bind(_ => shown))
           let whole =
               from listed in shown
               from searched in content.Shown
               from picked in selected.Shown
               from placed in selection(picked)
               from refreshed in commands.Refresh
               select unit
           from following in Products.Each(Seq(items.Following(whole), selected.Following(whole), expanded.Following(whole)))
           select new RowCells(content.Control, whole >> following.MapM(static step => step).Map(unit)) { Menu = Some(commands) };
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RowItem<TItem> : TreeGridItem where TItem : notnull {
    internal RowItem(TItem row, Seq<RowItem<TItem>> kids) : base(kids.Map<ITreeGridItem>(static kid => kid))
        => (Row, Kids) = (row, kids);

    public TItem Row { get; internal set; }
    public Seq<RowItem<TItem>> Kids { get; }
    public Seq<RowItem<TItem>> Preorder => toSeq(SuperEnumerable.TraverseDepthFirst(this, static node => node.Kids));
    public Seq<RowItem<TItem>> Shown => toSeq(SuperEnumerable.TraverseDepthFirst(this, static node => node.Expanded ? node.Kids : []));

    public static Option<RowItem<TItem>> Of(object? item) => item is RowItem<TItem> node ? Some(node) : None;
}

internal sealed record ListState<TItem>(Seq<ListColumn<TItem>> Columns, Seq<RowItem<TItem>> Nodes, TreeGridItemCollection Store, HashMap<IconResource, Icon> Icons, Option<(int Column, bool Descending)> Sorted)
    where TItem : notnull {

    public Option<(Seq<TItem> Items, Func<TItem, bool> Keep, Option<(int Column, bool Descending)> Sorted)> Filled { get; init; }

    public Option<Func<TItem, bool>> Available { get; init; }
    public bool Reorderable { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Lists {

    // --- [STATE]

    internal static Seq<RowItem<TItem>> Chosen<TItem>(TreeGridView grid) where TItem : notnull => toSeq(grid.SelectedItems).Choose(RowItem<TItem>.Of);

    internal static Seq<int> Indices<TItem, TKey>(ListRow<TItem, TKey> row, Seq<RowItem<TItem>> shown, HashSet<TKey> keys) where TItem : notnull where TKey : notnull
        => shown.Choose((index, node) => Conversions.Present(keys.Contains(row.Key(node.Row)), index));

    internal static HashSet<TKey> Open<TItem, TKey>(ListRow<TItem, TKey> row, Seq<RowItem<TItem>> nodes) where TItem : notnull where TKey : notnull
        => toHashSet(nodes.Bind(static node => node.Preorder).Filter(static node => node.Expanded).Map(node => row.Key(node.Row)));

    // --- [EDITS]

    internal static IO<Unit> Changed<TItem>(RowEditor<Seq<TItem>> items, Func<Seq<TItem>, Seq<TItem>> change) where TItem : notnull
        => items.Changed(new Edit<Func<Option<Seq<TItem>>, Fin<Option<Seq<TItem>>>>>.Changed(
            Applies: true, prior => from held in prior let next = change(held) where next != held select next));

    // --- [FILLS]

    internal static IO<Unit> Fill<TItem, TKey>(TreeGridView grid, Atom<ListState<TItem>> list, Atom<Func<TItem, bool>> keep, ListRow<TItem, TKey> row, Seq<TItem> items, Option<HashSet<TKey>> open)
        where TItem : notnull
        where TKey : notnull
        => from kept in keep.ValueIO
           from held in list.SwapIO(state => state with { Available = row.Available, Reorderable = row.Reorderable })
           let source = (Items: items, Keep: kept, held.Sorted)
           let pictures = toSeq(row.Columns).Choose(static column => column.Pictures).Strict()
           from filled in unless(held.Filled == Some(source) && (pictures.IsEmpty || !held.Icons.IsEmpty),
               from icons in Icons.Frames(
                   (from icon in pictures
                    from top in items
                    from item in toSeq(SuperEnumerable.TraverseDepthFirst(top, child => row.Branches.ToSeq().Bind(branches => branches.Children.Get(child))))
                    select icon(item)).Filter(icon => !held.Icons.ContainsKey(icon)), IconSlot.Small)
               let nodes = Built(row, Order(row, held.Sorted), open.IfNone(() => Open(row, held.Nodes)), kept, items)
               let before = held.Nodes.Bind(static node => node.Preorder).Strict()
               let after = nodes.Bind(static node => node.Preorder).Strict()
               let same = before.Map(node => (row.Key(node.Row), node.Kids.Count)) == after.Map(node => (row.Key(node.Row), node.Kids.Count))
               from stored in list.SwapIO(state => (same ? state : state with { Nodes = nodes, Store = [with(nodes.Map<ITreeGridItem>(static node => node))] }) with {
                   Icons = state.Icons.AddOrUpdateRange(icons.AsIterable()),
                   Filled = Some(source),
               })
               from reloaded in when(same, IO.lift(() => before.Zip(after).Filter(static pair => !EqDefault<TItem>.Equals(pair.First.Row, pair.Second.Row)).Iter(pair => {
                   pair.First.Row = pair.Second.Row;
                   grid.ReloadItem(pair.First, reloadChildren: false);
               }))).As()
               select unit).As()
           select unit;

    private static Option<System.Collections.Generic.Comparer<TItem>> Order<TItem, TKey>(ListRow<TItem, TKey> row, Option<(int Column, bool Descending)> sorted) where TItem : notnull where TKey : notnull
        => ((from held in sorted
             from column in toSeq(row.Columns).At(held.Column)
             from order in column.Order
             select held.Descending ? (left, right) => order(right, left) : order)
         | row.Ordered.Map(static name => (Comparison<TItem>)((left, right) => Localization.LogicalSort(name(left), name(right)))))
            .Map(System.Collections.Generic.Comparer<TItem>.Create);

    private static Seq<RowItem<TItem>> Built<TItem, TKey>(ListRow<TItem, TKey> row, Option<System.Collections.Generic.Comparer<TItem>> order, HashSet<TKey> open, Func<TItem, bool> keep, Seq<TItem> items)
        where TItem : notnull
        where TKey : notnull
        => order.Match(Some: comparer => toSeq(items.Order(comparer)), None: () => items)
            .Map(item => (Item: item, Kids: Built(row, order, open, keep, row.Branches.ToSeq().Bind(branches => branches.Children.Get(item)))))
            .Filter(pair => !pair.Kids.IsEmpty || keep(pair.Item))
            .Map(pair => new RowItem<TItem>(pair.Item, pair.Kids) { Expanded = open.Contains(row.Key(pair.Item)) })
            .Strict();

    internal static Seq<TItem> Replaced<TItem, TKey>(Func<TItem, TKey> key, Option<ListBranches<TItem, TKey>> branches, Seq<TItem> items, TItem edited) where TItem : notnull where TKey : notnull
        => items.Map(item => EqDefault<TKey>.Equals(key(item), key(edited))
            ? edited
            : branches.Fold(item, (held, tree) => tree.Children.Update(kids => Replaced(key, branches, kids, edited), held)));

    private static Seq<TItem> Reordered<TItem, TKey>(ListRow<TItem, TKey> row, Seq<TItem> items, HashSet<TKey> moved, TKey target, bool after) where TItem : notnull where TKey : notnull
        => (from chosen in Some(items.Filter(item => moved.Contains(row.Key(item))).Strict())
            where chosen.Count == moved.Count && items.Exists(item => EqDefault<TKey>.Equals(row.Key(item), target))
            let kept = items.Filter(item => !moved.Contains(row.Key(item))).Strict()
            let place = kept.Map(static (item, at) => (Item: item, At: at)).Find(held => EqDefault<TKey>.Equals(row.Key(held.Item), target)).Map(held => held.At + (after ? 1 : 0)).IfNone(kept.Count)
            select kept.Take(place) + chosen + kept.Skip(place))
            .IfNone(() => items.Map(item => row.Branches.Fold(item, (held, tree) => tree.Children.Update(kids => Reordered(row, kids, moved, target, after), held))));

    // --- [COLUMNS]

    internal static IO<Func<ListRow<TItem, TKey>, IO<Unit>>> Columned<TItem, TKey>(TreeGridView grid, Atom<ListState<TItem>> list) where TItem : notnull where TKey : notnull
        => from environment in IO.env
           from realized in IO.lift(static () => Ref(Option<Owned<Seq<(Type Kind, Option<string> Caption, bool Edits, bool Pictured)>>>.None))
           select fun((ListRow<TItem, TKey> row) =>
               from columns in IO.pure(toSeq(row.Columns).Strict())
               let shape = columns.Map(static column => (Kind: column.GetType(), column.Caption, column.Edits, Pictured: column.Pictures.IsSome)).Strict()
               from stored in list.SwapIO(state => state with { Columns = columns })
               from faced in IO.lift(() => { (grid.ShowHeader, grid.AllowMultipleSelection) = (columns.Exists(static column => column.Caption.IsSome), row.AllowMultipleSelection); })
               from prior in realized.ValueIO
               from placed in unless(prior.Exists(held => held.Value == shape),
                   Products.Clear(realized) >> Products.Replace(realized, Columns(columns, grid, list).Map(_ => shape)).Scoped(environment).Map(unit)).As()
               select unit);

    private static IO<Unit> Columns<TItem>(Seq<ListColumn<TItem>> columns, TreeGridView grid, Atom<ListState<TItem>> list) where TItem : notnull
        => columns.Map(static (column, index) => (Column: column, Index: index)).MapM(entry =>
            from cell in CellFor(entry.Column, entry.Index, list)
            from column in use(() => new GridColumn {
                HeaderText = Conversions.Unset(entry.Column.Caption.Map(static caption => LocalText.Of(caption).Local)),
                DataCell = cell,
                Editable = entry.Column.Edits,
                Resizable = false,
                Sortable = entry.Column.Order.IsSome,
                Expand = entry.Column.Stretches && columns.Skip(entry.Index + 1).ForAll(static later => !later.Stretches),
            })
            from placed in IO.lift(() => grid.Columns.Add(column))
            from released in Products.Released(() => grid.Columns.Remove(column))
            select unit).Map(unit);

    private static IO<Cell> CellFor<TItem>(ListColumn<TItem> column, int index, Atom<ListState<TItem>> list) where TItem : notnull
        => column.Switch(
            (Index: index, List: list),
            label: static (held, label) => use(() => label.Icon.Match<Cell>(
                Some: _ => new ImageTextCell { ImageBinding = Pictured(held.Index, held.List), TextBinding = Written(held.Index, held.List) },
                None: () => new TextBoxCell { Binding = Written(held.Index, held.List) })),
            check: static (held, _) => use<Cell>(() => new CheckBoxCell {
                Binding = Binding.Delegate<RowItem<TItem>, bool?>(
                    node => At<TItem, ListColumn<TItem>.Check>(held.Index, held.List).Value.Get(node.Row),
                    (node, value) => node.Row = At<TItem, ListColumn<TItem>.Check>(held.Index, held.List).Value.Set(value is true, node.Row)),
            }),
            glyph: static (held, _) => use<Cell>(() => new ImageViewCell { Binding = Pictured(held.Index, held.List) }),
            progress: static (held, _) => use<Cell>(() => new ProgressCell {
                Binding = Binding.Delegate<RowItem<TItem>, float?>(node => At<TItem, ListColumn<TItem>.Progress>(held.Index, held.List).Read(node.Row).ToNullable()),
            }));

    private static TColumn At<TItem, TColumn>(int index, Atom<ListState<TItem>> list) where TItem : notnull where TColumn : ListColumn<TItem> => (TColumn)list.Value.Columns[index];

    private static IndirectBinding<Image?> Pictured<TItem>(int index, Atom<ListState<TItem>> list) where TItem : notnull
        => Binding.Delegate<RowItem<TItem>, Image?>(node => list.Value.Columns[index].Pictures.Bind(icon => list.Value.Icons.Find(icon(node.Row))).ValueUnsafe());

    private static IndirectBinding<string> Written<TItem>(int index, Atom<ListState<TItem>> list) where TItem : notnull
        => Binding.Delegate<RowItem<TItem>, string>(
            node => At<TItem, ListColumn<TItem>.Label>(index, list).Read(node.Row),
            (node, value) => Session.Run(At<TItem, ListColumn<TItem>.Label>(index, list).Rename.Traverse(rename => IO.lift(() => rename(node.Row, value)).Map(item => node.Row = item)).As()));

    // --- [EXPANSION]

    internal static IO<Unit> Expand<TItem, TKey>(TreeGridView grid, Atom<ListState<TItem>> list, ListRow<TItem, TKey> row, HashSet<TKey> open) where TItem : notnull where TKey : notnull
        => list.ValueIO.Bind(state => IO.lift(() => state.Nodes.Bind(static node => node.Preorder).Filter(node => node.Expanded != open.Contains(row.Key(node.Row))).Iter(node => {
            node.Expanded = !node.Expanded;
            grid.ReloadItem(node, reloadChildren: true);
        })));

    // --- [GESTURES]

    internal static IO<Unit> Gestures<TItem, TKey>(TreeGridView grid, IO<ListRow<TItem, TKey>> latest, RowEditor<Seq<TItem>> items, Font emphasis, CommandHost commands, Atom<ListState<TItem>> list, IO<Unit> shown)
        where TItem : notnull
        where TKey : notnull
        => from dragging in atomIO(HashSet<TKey>())
           from gestures in Products.Each(Seq(
               Subscriptions.On<KeyEventArgs>(h => grid.KeyDown += h, h => grid.KeyDown -= h).Within(args => latest.Bind(current => Pressed(grid, current, list.Value.Nodes.IsEmpty, commands, args))),
               Subscriptions.On<MouseEventArgs>(h => grid.MouseDown += h, h => grid.MouseDown -= h).Within(args => when(args.Buttons is MouseButtons.Alternate, IO.lift(() => RowItem<TItem>.Of(grid.GetCellAt(args.Location).Item)
                   .Filter(node => !Chosen<TItem>(grid).Exists(held => ReferenceEquals(held, node)))
                   .Iter(node => grid.SelectedItem = node))).As()),
               ViewOps.Handled<GridCellFormatEventArgs>(h => grid.CellFormatting += h, h => grid.CellFormatting -= h, args => RowItem<TItem>.Of(args.Item).Iter(node =>
                   (args.Font, args.ForegroundColor) = (
                       node.Kids.IsEmpty ? args.Font : emphasis,
                       list.Value.Available.ForAll(available => available(node.Row)) ? args.ForegroundColor : SystemColors.DisabledText))),
               Subscriptions.On<TreeGridViewItemEventArgs>(h => grid.Activated += h, h => grid.Activated -= h).Attach(_ => latest.Bind(current => (from activate in current.Activate from node in Chosen<TItem>(grid).Head select activate(node.Row))
                   .Traverse(static activated => activated).As()).Map(unit)),
               ViewOps.Admitted<MouseEventArgs>(h => grid.MouseMove += h, h => grid.MouseMove -= h, args => args.Buttons is MouseButtons.Primary && list.Value.Reorderable && dragging.Value.IsEmpty).Attach(_ =>
                   from current in latest
                   from moved in dragging.SwapIO(_ => toHashSet(Chosen<TItem>(grid).Map(node => current.Key(node.Row))))
                   from dropped in when(!moved.IsEmpty, use(static () => new DataObject { Text = "" }).Bind(IO<Unit> (data) => IO.lift(() => grid.DoDragDrop(data, DragEffects.Move)))).As()
                   select unit),
               ViewOps.Handled<DragEventArgs>(h => grid.DragOver += h, h => grid.DragOver -= h, args => {
                   grid.GetDragInfo(args)?.RestrictToInsert();
                   args.Effects = dragging.Value.IsEmpty ? DragEffects.None : DragEffects.Move;
               }),
               Subscriptions.On<DragEventArgs>(h => grid.DragDrop += h, h => grid.DragDrop -= h).Within(args =>
                   from current in latest
                   from moved in dragging.ValueIO
                   from emptied in writeIO(dragging, HashSet<TKey>())
                   from info in IO.lift(() => Optional(grid.GetDragInfo(args)))
                   from sent in (from drop in info
                                 from node in RowItem<TItem>.Of(drop.Item)
                                 where !moved.IsEmpty
                                 select (Target: current.Key(node.Row), After: drop.Position is GridDragPosition.After))
                       .Traverse(drop => Changed(items, held => Reordered(current, held, moved, drop.Target, drop.After))).As()
                   select unit),
               Subscriptions.On<EventArgs>(h => grid.DragEnd += h, h => grid.DragEnd -= h).Within(_ => writeIO(dragging, HashSet<TKey>()).Map(unit)),
               Products.Changed(() => grid.AllowDrop, value => grid.AllowDrop = value, value: true),
               HostTheme.Applied(grid, list.SwapIO(static state => state with { Icons = [] }).Bind(_ => shown).Bind(_ => IO.lift(grid.ReloadData))))).Map(unit)
           select unit;

    private static IO<Unit> Pressed<TItem, TKey>(TreeGridView grid, ListRow<TItem, TKey> row, bool empty, CommandHost commands, KeyEventArgs args) where TItem : notnull where TKey : notnull
        => IO.lift(() => toSeq(grid.SelectedRows).Strict()).Bind(rows => args.KeyData switch {
            Keys.F2 => Handled(args,
                from at in rows.Head
                from renaming in toSeq(row.Columns).Map(static (each, index) => (Column: each, Index: index)).Find(static entry => entry.Column.Renames)
                select (Action)(() => grid.BeginEdit(at, renaming.Index))),
            Keys.Up or Keys.Down when rows.IsEmpty && !empty => Handled(args, Some(() => grid.SelectRow(0))),
            _ => commands.Keyed(args),
        });

    private static IO<Unit> Handled(KeyEventArgs args, Option<Action> action)
        => IO.lift(fun(() => {
            action.Iter(static run => run());
            args.Handled = action.IsSome;
        }));

    // --- [PLACEMENT]

    internal static IO<Control> Paired(Control content, Option<Control> pair)
        => pair.Match(Some: buttons => Containers.Stacked(RhinoLayout.SpacingType.Panel, new StackLayoutItem(content, expand: true), new StackLayoutItem(buttons, HorizontalAlignment.Left)), None: () => IO.pure(content));

    internal static IO<(Control Control, IO<Unit> Shown)> Searched<TItem>(
        Control content, Option<ListSearch<TItem>> search, IO<Option<ListSearch<TItem>>> latest, Func<Func<TItem, bool>, IO<Unit>> keep) where TItem : notnull
        => search.Match(
            Some: held =>
                from field in use(() => new SearchBox { PlaceholderText = LocalText.Of(held.Placeholder).Local })
                from typed in Subscriptions.On<EventArgs>(h => field.TextChanged += h, h => field.TextChanged -= h).Attach(_ =>
                    from query in IO.lift(() => field.Text.Trim())
                    from current in latest
                    from kept in keep(item => LocalText.Culture.CompareInfo.IndexOf(current.IfNone(held).Text(item), query, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) >= 0)
                    select unit)
                from stack in Containers.Stacked(RhinoLayout.SpacingType.Panel, new StackLayoutItem(field), new StackLayoutItem(content, expand: true))
                select (stack, latest.Bind(current => IO.lift(() => { field.Visible = current.Exists(static shown => shown.Shown); }))),
            None: () => IO.pure((content, unitIO)));
}
