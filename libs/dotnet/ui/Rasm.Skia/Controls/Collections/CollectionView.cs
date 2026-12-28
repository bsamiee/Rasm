using System.ComponentModel;
using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Controls.Navigation;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Motion;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using SuperLinq;

namespace Rasm.Skia.Controls.Collections;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Items a person selects in, orders, filters, removes from, drops into and looks through, in the arrangement given")]
public sealed record CollectionView<T>(Bound<Seq<T>> Items, Func<T, Item<T>> Face, Func<T, Key> Identity) : View.Component where T : notnull {
    private static readonly Key s_added = new Key.Named(nameof(Added));

    public Arrangement Arrangement { get; init; } = new Arrangement.List();
    [Description("Items still on their way, none, or an error, shown where the items stand")]
    public Option<Content<Seq<T>>> Arrival { get; init; }

    // --- [FINDING]

    public Search Find { get; init; } = Search.Everything;
    [Description("Words typed into a search field above the items, asked together with Find")]
    public Option<Bound<string>> Query { get; init; }
    public Func<T, bool> Holds { get; init; } = static _ => true;
    [Description("States what a list reads of every item, in place of making each face to read it there")]
    public Option<Func<T, IndexEntry>> Indexed { get; init; }
    [Description("How well each item answers a search made elsewhere. Matched items come first, best first, whatever words were typed")]
    public Option<Func<T, Option<SearchMatch>>> Matched { get; init; }
    [Description("Opens what a fact speaks of, once a person presses it")]
    public Option<Func<T, SearchFact, IO<Unit>>> Followed { get; init; }

    // --- [CHOOSING]

    public Option<Bound<Selection>> Chosen { get; init; }
    public bool ToggleOnPress { get; init; }
    public Option<Key> Hover { get; init; }
    public Option<Func<Option<T>, IO<Unit>>> Hovered { get; init; }
    public Option<Func<T, IO<Unit>>> Activated { get; init; }
    public Option<Func<HashSet<Key>, IO<Unit>>> Viewed { get; init; }

    // --- [EDITING]

    public bool Ordered { get; init; } = true;
    public bool Removable { get; init; } = true;
    public Option<IO<Unit>> Added { get; init; }
    public Option<Func<T, Edit<string>, IO<Unit>>> Renamed { get; init; }
    public Option<Func<Seq<Seq<T>>, DataTransfer>> Lifted { get; init; }
    [Description("Follows items carried beyond the panes, as Lift does")]
    public Option<Func<Seq<T>, Func<EditPhase, IO<bool>>>> Carried { get; init; }
    public Option<Drop> Dropped { get; init; }
    public Option<IO<Unit>> Cancelled { get; init; }
    public bool Disabled { get; init; }

    // --- [NESTING]

    public Option<Func<T, Seq<T>>> Children { get; init; }
    public Option<Func<T, Seq<T>, Fin<T>>> WithChildren { get; init; }
    public bool ScopeDescendants { get; init; }
    public Option<Bound<HashSet<Key>>> Open { get; init; }

    // --- [COLUMNS]

    [Description("Columns of a table. Without them each field of an item has one")]
    public Option<Seq<Column<T>>> Columns { get; init; }
    public Option<Bound<Seq<(Key Column, ListSortDirection Direction)>>> Sort { get; init; }
    [Description("Which columns show, in which order, and which stay in place as the rest scroll")]
    public Option<Bound<Seq<ColumnLayout>>> ColumnLayouts { get; init; }
    [Description("Widths a person gave the columns. Without a value of the caller's, the session keeps them")]
    public Option<Bound<HashMap<Key, float>>> Sized { get; init; }
    [Description("Rows of one key stand under one heading, which folds")]
    public Option<Func<T, Key>> Grouped { get; init; }
    public Option<Func<Key, Seq<T>, View>> GroupFace { get; init; }
    [Description("Where dragged rows go, once they land beside or inside another. Without it they take that place in the order")]
    public Option<Func<Seq<Key>, Key, Placement, Fin<IO<Unit>>>> Moved { get; init; }
    public Option<Func<Key, float>> Estimate { get; init; }

    // --- [PICTURES]

    public Factor Aspect { get; init; } = Factor.Unit;
    [Description("Columns and rows a tile of a gallery covers. Tiles fill the gaps beside a larger one in the order of the items")]
    public Option<Func<T, TrackSpan>> Span { get; init; }
    [Description("Width over height of an item's picture. Rows of a gallery then run edge to edge, with whole pictures at one height")]
    public Option<Func<T, Factor>> Proportion { get; init; }
    public Option<ImageComparison> Compared { get; init; }
    [Description("Which part of an item's picture is compared with the others, and how it lies on them")]
    public Option<Func<T, ImageRegistration>> Registration { get; init; }
    public Option<Func<T, float>> Weight { get; init; }
    public Option<Func<Seq<(T Item, float Start, float End)>, View>> Track { get; init; }
    public Option<TrackMotion> Motion { get; init; }
    public Option<NodaTime.Duration> Clock { get; init; }
    public bool Numbered { get; init; }
    public bool Follows { get; init; }

    // --- [DRAWING]

    internal Search Asked => Find.With(Query);

    internal bool Hierarchical => Children.IsSome && Arrangement is Arrangement.Outline;

    internal HashSet<Key> Selected { get; private init; }

    internal Option<Bound<SessionLayout>> Layout { get; private init; }

    private Seq<T> Current => Items.Value.IfNone([]);

    public CollectionView<T> WithSelection(Option<Key> current, Func<T, IO<Unit>> pick)
        => this with {
            Chosen = Some(Bound.OnCommit<Selection>(Items.Key, Items.Name, new Selection.One(current),
                selection => selection.Lead.Bind(key => Descendants(Current.Filter(Holds))
                    .Find(row => Keyed.Address(row.Path, ScopeDescendants) == key)).Map(row => pick(row.Item)).IfNone(unitIO))),
        };

    public override View Build(BuildContext context) {
        CollectionView<T> shown = (Disabled ? this with {
            Items = Items with { Settable = false },
            Chosen = Chosen.Map(static bound => bound with { Settable = false }),
            Open = Open.Map(static bound => bound with { Settable = false }),
            Hovered = None,
            Activated = None,
            Renamed = None,
            Followed = None,
            Added = None,
            Lifted = None,
            Carried = None,
            Dropped = None,
            Cancelled = None,
        } : this) with {
            Selected = toHashSet(Selection.Of(Chosen).Ordered),
            Layout = context.Layout.Filter(static held => held.Settable),
        };
        (View drawn, Option<IO<Unit>> first) = shown.Arranged(context);
        View mixed = Items.Mixed ? drawn.WithState(StyleState.Mixed) : drawn;
        View marked = Disabled ? mixed.WithState(StyleState.Disabled) : mixed;
        return Arrangement is Arrangement.Table ? marked : Query.Above(Arrival.Map(content => content.Drawn(_ => marked)).IfNone(marked), first);
    }

    // --- [ARRANGEMENTS]

    private (View Drawn, Option<IO<Unit>> First) Arranged(BuildContext context) {
        (HashSet<Key> unfolded, Option<Key> owner) = Unfolded;
        return Arrangement is Arrangement.Table ? (Tabulated(context), None) : Listed(context.Remembered(
            new CollectionContents<T>(Face, Identity, Holds, Arrangement is Arrangement.Tabs ? Search.Everything : Asked, context.Format.Culture) {
                Indexed = Indexed,
                Matched = Matched,
                Children = Hierarchical ? Children : None,
                ScopeDescendants = ScopeDescendants,
                Sectioned = !Hierarchical,
                Unfolded = unfolded,
                Owner = owner,
                Items = Current,
            }, static contents => contents.Rowed()));

        (View Drawn, Option<IO<Unit>> First) Listed(CollectionRows<T> rows)
            => ((rows.Keys.IsEmpty ? Query.Unfound(context.Format.Culture) : None).IfNone(() => Arrangement switch {
                Arrangement.List list => new ListRows<T>(this, rows, list).Build(context),
                Arrangement.Form or Arrangement.Outline
                    => new ListRows<T>(this, rows, new Arrangement.List { Height = Sizing.Fill, ScrollChosenIntoView = true }).Build(context),
                Arrangement.Frames frames => new Filmstrip<T>(this, rows, frames).Build(context),
                Arrangement.Sheets sheets => new Sheets<T>(this, rows, sheets).Build(context),
                Arrangement.Gallery gallery => new Gallery<T>(this, rows, gallery).Build(context),
                Arrangement.Icons => Segmented(rows, context, static item => item.Face.Icon.Map<View>(static icon => new Glyph(icon)).IfNone(() => new Text(item.Face.Name))),
                Arrangement.Line or Arrangement.Sentence => Segmented(rows, context, static item => ListRows<T>.Faced(item).Stretched(PhysicalAxis.Horizontal)),
                Arrangement.Tabs => Tabbed(rows, context),
                Arrangement.Table => Tabulated(context),
            }), Keyed.First(rows.Keys, Activating(rows.Find), Chosen));
    }

    private View Segmented(CollectionRows<T> rows, BuildContext context, Func<ItemViews<T>, View> faced)
        => Chooser(rows).Drawn(member => new Flex(PhysicalAxis.Horizontal, rows.Rows.Map(row => {
            ItemViews<T> item = new(this, rows, row, context.Format.Culture);
            return member(faced(item) with { Behavior = Behavior.None with { Menu = item.Menu } }, row.Key);
        })) { Behavior = Transfers(rows) });

    private View Tabbed(CollectionRows<T> rows, BuildContext context)
        => Chosen.Match<View>(
            Some: chosen => new Tabs(rows.Rows.Map(row => {
                ItemViews<T> item = new(this, rows, row, context.Format.Culture);
                return new Destination(row.Key, new Item<Key>(item.Face.Name) {
                    Section = item.Face.Section,
                    Note = item.Face.Note,
                    Appearance = new ItemAppearance { Icon = Some(item.Face.Icon), Picture = item.Face.Picture },
                    Progress = item.Face.Progress,
                    Pinned = item.Face.Pinned,
                    Terms = item.Face.Terms,
                }, () => item.Body.IfNone(Empty));
            }), chosen.Focused(held => held.Lead || rows.Keys.Head, static (_, key) => new Selection.One(Some(key)))) {
                Order = Ordering(rows.Keys),
                Ordered = Ordered,
                Removable = Removable,
                Hovered = Hovering(rows.Find),
                Activated = Activating(rows.Find),
            },
            None: () => new Flex(PhysicalAxis.Horizontal, rows.Rows.Map<View>(static row => new Text(row.Item.Face.Name))));

    private Table<T> Tabulated(BuildContext context) {
        Seq<T> items = Current.Filter(Holds).Strict();
        Seq<(T Item, Seq<Key> Path)> addresses = Descendants(items);
        Lazy<Seq<Key>> keys = new(() => items.Map(Identity).Distinct().Strict());
        Lazy<HashSet<Key>> roots = new(() => toHashSet(keys.Value));
        Lazy<HashMap<Key, (T Item, Seq<Key> Path)>> indexed = new(() => Keyed.Index(addresses.Map(row => (Keyed.Address(row.Path, ScopeDescendants), row))));
        Option<(T Item, Seq<Key> Path)> Lookup(Key key) => indexed.Value.Find(key);

        return new Table<T>(this, Arrival.IfNone(() => new Content<Seq<T>>.Ready(items)),
            Columns.IfNone(static () => Group.Derived<T>().Bind(static group => group.Rows).Bind(Fields).Map(static field => new Column<T>(field)))) {
            Hovered = Hovering(key => Lookup(key).Map(static row => row.Item)),
            Activated = Activating(key => Lookup(key).Map(static row => row.Item)),
            Actions = (item, key) => Face(item).In(context.Format.Culture).Actions switch {
                { IsEmpty: true } => [],
                var actions => Toolbar<T>.Listed(actions, SnapshotOf(Selected.Contains(key)
                    ? addresses.Filter(row => Selected.Contains(Keyed.Address(row.Path, ScopeDescendants))).Strict() : Lookup(key).ToSeq())),
            },
            Moved = Moved || (Ordered && Items.Settable && Children.IsNone
                ? Some<Func<Seq<Key>, Key, Placement, Fin<IO<Unit>>>>((moving, target, placement) => Keyed.Placed(keys.Value, moving, target, placement)
                    .Map(placed => Ordering(keys.Value).Write(EditPhase.Commit, placed)).ToFin(Fault.Of(SkiaReason.Unfit, target))) : None),
            Edited = Items.Settable ? Some<Func<Key, Edit<T>, IO<Unit>>>((key, edit) => Lookup(key)
                .Map(row => row.Path.Count is 1 || WithChildren.IsSome ? Applied([row.Path], edit) : IO.fail<Unit>(Fault.Of(EditingReason.ReadOnly, key)))
                .IfNone(() => IO.fail<Unit>(Fault.Of(SkiaReason.Missing, key)))) : None,
            Editable = key => WithChildren.IsSome || roots.Value.Contains(key),
            Sized = Sized || Layout.Map(layout => layout.Sized(Unfolding(new Key.Named(nameof(SessionLayout.Sized))))),
        };
    }

    private static Seq<Field<T>> Fields(Row<T> row)
        => row switch {
            Field<T> field => [field],
            Group<T> group => group.Rows.Bind(Fields),
            Command<T> or Display<T> => [],
        };

    // --- [CHOICE]

    internal Option<View> Addition(CultureInfo culture)
        => Added.Map<View>(add => Buttons.Pressable([new Layers { Style = StyleRole.Add }], Some<Interaction>(new Interaction.Press(_ => add)),
            Accessible.Derived with { Label = Readout.Words.Write(culture, "Add") }, role: StyleRole.ListRow) with { Key = s_added });

    internal Option<IO<Unit>> Removing(OutlineRow<CollectionItem<T>> row)
        => Removable && Items.Settable && (row.Depth is 0 || WithChildren.IsSome) && !row.Item.Index.Pinned
            ? Some(Items.Edited(new Edit<Seq<T>>(EditPhase.Commit, items => Rewritten(items, [row.Path], static _ => Option<T>.None)))) : None;

    internal Behavior Transfers(CollectionRows<T> rows, Option<Interaction> choice = default)
        => Transfers(key => rows.ByKey.Find(key).Map(static entry => (entry.Row.Path, entry.Row.Above.Add(entry.Row.Item).Map(static held => held.Item)))) with { Interaction = choice };

    internal Behavior Transfers(Func<Key, Option<(Seq<Key> Path, Seq<T> Items)>> find, bool moves = false) {
        return Behavior.None with {
            Lift = moves || Lifted.IsSome || Carried.IsSome
                ? Some(Lift.Of(moving => Lifted.Map(lift => lift(Held(moving, static row => row.Items))).IfNone(() => new DataTransfer.Keys(Held(moving, static row => row.Path)))) with {
                    Outside = Carried.Map<Func<Seq<Key>, Func<EditPhase, IO<bool>>>>(carry => moving => carry(Held(moving, static row => row.Items).Choose(static items => items.Last))),
                }) : None,
            Drop = Dropped,
        };

        Seq<TPart> Held<TPart>(Seq<Key> moving, Func<(Seq<Key> Path, Seq<T> Items), TPart> part) => moving.Choose(find).Map(part).Strict();
    }

    internal Accessible CollectionSpeech(Interaction.Choose choose, AccessRole role, PhysicalAxis axis)
        => Accessible.Derived with {
            Role = role,
            Label = Items.Name,
            Orientation = axis,
            Collection = new AccessSet { SetSize = choose.Keys.Count, MultiSelectable = Selection.Of(choose.Chosen) is Selection.Many && choose.Chosen.IsSome },
        };

    internal Interaction.Choose Chooser(CollectionRows<T> rows) {
        bool ordered = Ordered && !Hierarchical && !rows.Ranked;
        bool removable = Removable && (!Hierarchical || WithChildren.IsSome);
        bool rearranges = Items.Settable && !Hierarchical && (ordered || removable);
        return new(rows.Keys, Chosen) {
            Order = rearranges ? Some(Ordering(rows.Keys)) : None,
            Ordered = ordered,
            Removable = removable,
            Toggles = ToggleOnPress,
            Pinned = rearranges ? toHashSet(rows.Rows.Filter(static row => row.Item.Index.Pinned).Map(static row => row.Key)) : [],
            Viewed = Viewed,
            Hovered = Hovering(rows.Find),
            Activated = Activating(rows.Find),
        };
    }

    private Option<Func<Option<Key>, IO<Unit>>> Hovering(Func<Key, Option<T>> find)
        => Hovered.Map<Func<Option<Key>, IO<Unit>>>(hover => key => hover(key.Bind(find)));

    private Option<Func<Key, IO<Unit>>> Activating(Func<Key, Option<T>> find)
        => Activated.Map<Func<Key, IO<Unit>>>(activate => key => IO.lift(find(key).ToFin(Fault.Of(SkiaReason.Missing, key))).Bind(activate));

    private Bound<Seq<Key>> Ordering(Seq<Key> shown) {
        HashSet<Key> window = toHashSet(shown);
        return Items.Focused(items => Some(items.Map(Identity).Filter(window.Contains).Distinct().Strict()),
            (items, keys) => Keyed.Reordered(items, Identity, window, keys)) with {
            Settable = Items.Settable && (Ordered || Removable),
        };
    }

    // --- [ITEMS]

    private Seq<(T Item, Seq<Key> Path)> Descendants(Seq<T> items)
        => items.Map(item => (Item: item, Path: Seq(Identity(item)))).Bind(root => Children.Map(children =>
            toSeq(SuperEnumerable.TraverseDepthFirst(root, row => children(row.Item).Choose(child => {
                Key key = Identity(child);
                return row.Path.Exists(at => at == key) ? Option<(T Item, Seq<Key> Path)>.None : Some((Item: child, Path: row.Path.Add(key)));
            })))).IfNone([root]));

    private Fin<Seq<T>> Rewritten(Seq<T> items, Seq<Seq<Key>> paths, Func<T, Fin<Option<T>>> change) {
        ILookup<Key, Seq<Key>> branches = paths.Choose(static path => path.Head.Map(head => (head, path.Tail)))
            .ToLookup(static branch => branch.head, static branch => branch.Tail);
        return items.Traverse(item => {
            Seq<Seq<Key>> tails = toSeq(branches[Identity(item)]).Strict();
            Fin<Option<T>> next = tails.Exists(static path => path.IsEmpty) ? change(item) : Some(item);
            return next.Bind(held =>
                (from value in held
                 from children in Children
                 from replace in WithChildren
                 where tails.Exists(static path => !path.IsEmpty)
                 let old = children(value).Strict()
                 select Rewritten(old, tails, change).Bind(updated => updated == old ? value : replace(value, updated)).Map(Some)).IfNone(held));
        }).As().Map(static rewritten => rewritten.Somes().Strict());
    }

    internal Snapshot<T> Targets(CollectionRows<T> rows, OutlineRow<CollectionItem<T>> row)
        => SnapshotOf((Arrangement is not (Arrangement.Sheets or Arrangement.List { ExpandSelection: true }) && Selected.Contains(row.Key)
            ? rows.Rows.Filter(held => Selected.Contains(held.Key)).Strict() : [row]).Map(static held => (held.Item.Item, held.Path)));

    internal Snapshot<T> SnapshotOf(Seq<(T Item, Seq<Key> Path)> targets) {
        Seq<Seq<Key>> paths = targets.Map(static row => row.Path).Strict();
        return Keyed.Held(targets.Map(static row => row.Item), Items.Format, Items.Settable && paths.ForAll(path => path.Count is 1 || WithChildren.IsSome)
            ? Some<Func<Edit<T>, IO<Unit>>>(edit => Applied(paths, edit)) : None);
    }

    private IO<Unit> Applied(Seq<Seq<Key>> paths, Edit<T> edit)
        => Items.Edited(edit.Lifted<Seq<T>>((items, change) => Rewritten(items, paths, item => change(item).Map(Some))));

    // --- [FOLDING]

    private (HashSet<Key> Keys, Option<Key> Owner) Unfolded
        => Open.Bind(static open => open.Value).Map(static open => (open, Option<Key>.None))
            .IfNone(() => (Layout.Bind(static layout => layout.Value).Map(static layout => layout.Unfolded).IfNone([]), Key));

    internal bool Opened(Key key) => Unfolded is var (keys, owner) && keys.Contains(owner.Map(key.Under).IfNone(key));

    internal Option<IO<Unit>> Toggling(Key key)
        => Open.Map(open => Keyed.Toggled(open, key))
            .IfNone(() => Layout.Map(layout => layout.Unfolded(Unfolding(key))).Map(static unfolded => unfolded.Write(EditPhase.Commit, !unfolded.Value.IfNone(false))));

    internal Key Unfolding(Key key) => Key.Map(key.Under).IfNone(key);
}
