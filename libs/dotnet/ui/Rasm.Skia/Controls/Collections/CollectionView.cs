using System.ComponentModel;
using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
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

namespace Rasm.Skia.Controls.Collections;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Items a person selects in, orders, filters, removes from, drops into and looks through, in the arrangement given")]
public sealed record CollectionView<T>(Bound<Seq<T>> Items, Func<T, Item<T>> Face, Func<T, Key> Identity) : View.Component where T : notnull {
    private static readonly Key s_added = new Key.Named(nameof(Added));

    public Arrangement Arrangement { get; init; } = new Arrangement.List();
    [Description("Items still on their way, none, or an error, shown where the items stand")]
    public Option<Content<Seq<T>>> Arrival { get; init; }
    [Description("Height to expect of an item before it is drawn")]
    public Option<Func<T, float>> Estimate { get; init; }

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
    [Description("Where dragged rows of a list or a table go, once they land beside or inside another. Without it they take that place in the order")]
    public Option<Func<Seq<Key>, Key, Placement, Fin<IO<Unit>>>> Moved { get; init; }
    public Option<IO<Unit>> Cancelled { get; init; }
    public bool Disabled { get; init; }

    // --- [NESTING]

    public Option<Func<T, Seq<T>>> Children { get; init; }
    public Option<Func<T, Seq<T>, Fin<T>>> WithChildren { get; init; }
    public bool ScopeDescendants { get; init; }
    public Option<Bound<HashSet<Key>>> Open { get; init; }
    [Description("Items of one key stand under one heading, which folds")]
    public Option<Func<T, Key>> Grouped { get; init; }
    public Option<Func<Key, Seq<T>, View>> GroupFace { get; init; }

    // --- [TABLE]

    [Description("Columns of a table. Without them each field of an item has one")]
    public Option<Seq<Column<T>>> Columns { get; init; }
    public Option<Bound<Seq<(Key Column, ListSortDirection Direction)>>> Sort { get; init; }
    [Description("Which columns show, in which order, and which stay in place as the rest scroll")]
    public Option<Bound<Seq<ColumnLayout>>> ColumnLayouts { get; init; }
    [Description("Widths a person gave the columns. Without a value of the caller's, the session keeps them")]
    public Option<Bound<HashMap<Key, float>>> Sized { get; init; }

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

    internal bool Hierarchical => Children.IsSome && Arrangement is Arrangement.List or Arrangement.Form or Arrangement.Table;

    internal bool Receives => Moved.IsSome && Arrangement is Arrangement.List or Arrangement.Form or Arrangement.Table;

    internal HashSet<Key> Selected { get; private init; }

    internal Option<Bound<SessionLayout>> Layout { get; private init; }

    internal QuantityFormat Format { get => field ?? Items.Format; private init; }

    private Seq<T> Current => Arrival.Bind(static content => content.Current).IfNone(() => Items.Value.IfNone([]));

    public CollectionView<T> WithSelection(Option<Key> current, Func<T, IO<Unit>> pick)
        => this with {
            Chosen = Some(Bound.OnCommit<Selection>(Items.Key, Items.Name, new Selection.One(current),
                selection => selection.Lead.Bind(key => OutlineRow<T>.Flatten(Current.Filter(Holds), item => Children.Map(children => children(item)).IfNone([]), Identity,
                    static (_, _) => true, scoped: ScopeDescendants).Find(row => row.Key == key)).Map(row => pick(row.Item)).IfNone(unitIO))),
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
            Moved = None,
            Cancelled = None,
        } : this) with {
            Selected = toHashSet(Selection.Of(Chosen).Ordered),
            Layout = context.Layout.Filter(static held => held.Settable),
            Format = Items.Formatted(context.Format),
        };
        (View drawn, Option<IO<Unit>> first) = shown.Arranged(context);
        View mixed = Items.Mixed ? drawn.WithState(StyleState.Mixed) : drawn;
        return Query.Above(Disabled ? mixed.WithState(StyleState.Disabled) : mixed, first);
    }

    // --- [ARRANGEMENTS]

    private (View Drawn, Option<IO<Unit>> First) Arranged(BuildContext context) {
        CultureInfo culture = context.Format.Culture;
        bool tabled = Arrangement is Arrangement.Table;
        CollectionRows<T> rows = context.Remembered(new CollectionContents<T>(Face, Identity, Holds, Arrangement is Arrangement.Tabs ? Search.Everything : Asked, context.Format) {
            Indexed = Indexed,
            Matched = Matched,
            Children = Hierarchical ? Children : None,
            ScopeDescendants = ScopeDescendants,
            Grouped = tabled || Arrangement is Arrangement.List or Arrangement.Form or Arrangement.Gallery or Arrangement.Sheets ? Grouped : None,
            Unfolded = Unfolded,
            Columns = tabled ? Shown.Map(static held => held.Column).Strict() : [],
            Sorts = tabled ? Sorts.Choose(sort => Fields.Find(column => column.Key == sort.Column).Map(column => (Column: column, sort.Direction))).Strict() : [],
            Items = Current,
        }, static contents => contents.Rowed());
        return (tabled ? Drawn() : Arriving(rows, culture, Drawn), Keyed.First(rows.Keys, Activating(rows.Find), Chosen));

        View Drawn() => Arrangement switch {
            Arrangement.List list => new ListRows<T>(this, rows, list).Build(context),
            Arrangement.Form => new ListRows<T>(this, rows, new Arrangement.List { Height = Sizing.Fill, ScrollChosenIntoView = true }).Build(context),
            Arrangement.Frames frames => new Filmstrip<T>(this, rows, frames).Build(context),
            Arrangement.Sheets sheets => new Sheets<T>(this, rows, sheets).Build(context),
            Arrangement.Gallery gallery => new Gallery<T>(this, rows, gallery).Build(context),
            Arrangement.Icons => Segmented(rows, culture, static item => item.Face.Icon.Map<View>(static icon => new Glyph(icon)).IfNone(() => new Text(item.Face.Name))),
            Arrangement.Line or Arrangement.Sentence => Segmented(rows, culture, static item => item.Faced().Stretched(PhysicalAxis.Horizontal)),
            Arrangement.Tabs => Tabbed(rows, culture),
            Arrangement.Table => new Table<T>(this, rows, Chooser(rows) with { Highlighted = toHashSet(Hover.ToSeq()) }).Grown(),
        };
    }

    [Description("What stands where the items do: the items, why there are none, or how far they are on their way")]
    internal View Arriving(CollectionRows<T> rows, CultureInfo culture, Func<View> drawn) {
        return Arrival.Map(content => content.Drawn(_ => Found())).IfNone(Found);

        View Found() => (rows.Keys.IsEmpty ? Query.Unfound(culture) : None).IfNone(drawn);
    }

    private View Segmented(CollectionRows<T> rows, CultureInfo culture, Func<ItemViews<T>, View> faced)
        => Chooser(rows).Drawn(member => new Flex(PhysicalAxis.Horizontal, rows.Rows.Map(row => {
            ItemViews<T> item = new(this, rows, row, culture);
            return member(faced(item) with { Behavior = Behavior.None with { Menu = item.Menu } }, row.Key);
        })) { Behavior = Transfers(rows) });

    private View Tabbed(CollectionRows<T> rows, CultureInfo culture)
        => Chosen.Match<View>(
            Some: chosen => new Tabs(rows.Rows.Map(row => {
                ItemViews<T> item = new(this, rows, row, culture);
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

    // --- [COLUMNS]

    internal Seq<Column<T>> Fields
        => Columns.IfNone(static () => {
            return Group.Derived<T>().Bind(static group => group.Rows).Bind(Leaves).Map(static field => new Column<T>(field)).Strict();

            static Seq<Field<T>> Leaves(Row<T> row)
                => row switch {
                    Field<T> field => [field],
                    Group<T> group => group.Rows.Bind(Leaves),
                    Command<T> or Display<T> => [],
                };
        });

    internal Seq<(Key Column, ListSortDirection Direction)> Sorts => Sort.Bind(static sort => sort.Value).IfNone([]);

    internal Seq<(Column<T> Column, ColumnLayout Layout)> Shown {
        get {
            Seq<Column<T>> fields = Fields;
            return toSeq(Placed(ColumnLayouts.Bind(static layout => layout.Value).IfNone([]), fields).Filter(static layout => !layout.Hidden)
                .Choose(layout => fields.Find(column => column.Key == layout.Column).Map(column => (Column: column, Layout: layout)))
                .OrderByDescending(static held => held.Layout.Pinned)).Strict();
        }
    }

    internal static Seq<ColumnLayout> Placed(Seq<ColumnLayout> stated, Seq<Column<T>> fields)
        => toSeq(stated.Filter(held => fields.Exists(column => column.Key == held.Column))
            .UnionBy(fields.Map(static column => new ColumnLayout(column.Key)), static held => held.Column));

    // --- [LINES]

    internal View.List Windowed(CollectionRows<T> rows, CultureInfo culture, Func<OutlineRow<CollectionItem<T>>, bool, View> draw,
        Func<OutlineRow<CollectionItem<T>>, bool, float> estimate, float fallback) {
        HashSet<Key> ends = toHashSet(rows.Sections.Choose(static section => section.Rows.Last).Map(static row => row.Key));
        return Lined(rows.Sections.Map(static section => (section, section.Rows.Map(static row => row.Key))), culture,
            key => rows.ByKey.Find(key).Map(entry => draw(entry.Row, ends.Contains(key))),
            key => rows.ByKey.Find(key).Map(entry => Estimate.Map(read => read(entry.Row.Item.Item)).IfNone(() => estimate(entry.Row, ends.Contains(key)))), fallback);
    }

    internal View.List Lined(Seq<(CollectionSection<T> Section, Seq<Key> Lines)> sections, CultureInfo culture,
        Func<Key, Option<View>> draw, Func<Key, Option<float>> estimate, float fallback) {
        Option<View> addition = Addition(culture);
        Seq<(Option<View> Heading, Seq<Key> Lines)> headed = sections.Map(held => (Heading(held.Section, culture), held.Lines)).Strict();
        HashMap<Key, View> extras = Keyed.Index((headed.Choose(static section => section.Heading) + addition.ToSeq()).Choose(static view => view.Key.Map(key => (key, view))));
        return new View.List(PhysicalAxis.Vertical,
            (headed.Bind(static section => section.Heading.Bind(static view => view.Key).ToSeq() + section.Lines) + addition.Bind(static view => view.Key).ToSeq()).Strict(),
            key => (draw(key) || extras.Find(key)).IfNone(Empty)) {
            Estimate = Some<Func<Key, float>>(key => estimate(key).IfNone(fallback)),
            Width = Sizing.Fill,
        };
    }

    internal Option<View> Heading(CollectionSection<T> section, CultureInfo culture)
        => section.Heading.Map<View>(heading => new Flex(PhysicalAxis.Horizontal, [
            .. heading.Group.Map(key => DisclosureState.Of(section.Open).Drawn(Toggling(key).Filter(_ => Asked.Terms.IsEmpty), key, heading.Name)).ToSeq(),
            .. (from key in heading.Group from draw in GroupFace select Seq(draw(key, section.Found))).IfNone(() => [
                new Text(heading.Name) { Role = TypeRole.Label, MaxLines = 1 },
                CommandAppearance.Badge(culture.Figure(section.Found.Count, "N0")),
            ]),
        ]) {
            Key = new Key.Named(nameof(StyleRole.Section)).Under(heading.Group.IfNone(() => new Key.Named(heading.Name))),
            Align = UnitPoint.Leading,
            Style = StyleRole.Header,
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content) { Sticks = PhysicalAxis.Vertical },
            Accessibility = new() {
                Role = AccessibilityRole.Heading,
                Label = heading.Name,
                Help = Readout.Words.Write(culture, "Item.Count", ("count", section.Found.Count)),
                Expanded = heading.Group.Map(_ => section.Open),
            },
        });

    internal Option<View> Addition(CultureInfo culture)
        => Added.Map<View>(add => Buttons.Pressable([new Layers { Style = StyleRole.Add }], Some<Interaction>(new Interaction.Press(_ => add)),
            new AccessibilityProperties { Label = Readout.Words.Write(culture, "Add") }, role: StyleRole.ListRow) with { Key = s_added });

    // --- [CHOICE]

    internal Option<IO<Unit>> Removing(OutlineRow<CollectionItem<T>> row)
        => Removable && Items.Settable && (row.Depth is 0 || WithChildren.IsSome) && !row.Item.Index.Pinned
            ? Some(Items.Edited(new Edit<Seq<T>>(EditPhase.Commit, items => Rewritten(items, [row.Path], static _ => Option<T>.None)))) : None;

    internal Behavior Transfers(CollectionRows<T> rows) {
        return Behavior.None with {
            Lift = Receives || Lifted.IsSome || Carried.IsSome
                ? Some(Lift.Of(moving => Lifted.Map(lift => lift(Held(moving, static row => row.Above.Add(row.Item).Map(static held => held.Item)))).IfNone(() => Held(moving, static row => row.Path))) with {
                    Outside = Carried.Map<Func<Seq<Key>, Func<EditPhase, IO<bool>>>>(carry => moving => carry(Held(moving, static row => row.Item.Item))),
                }) : None,
            Drop = Dropped,
        };

        Seq<TPart> Held<TPart>(Seq<Key> moving, Func<OutlineRow<CollectionItem<T>>, TPart> part) => moving.Choose(key => rows.ByKey.Find(key)).Map(entry => part(entry.Row)).Strict();
    }

    [Description("Takes rows of this list dropped beside or inside one of them")]
    internal Option<Drop> Receiving(CollectionRows<T> rows, Key target)
        => Moved.Filter(_ => Receives).Map(moved => Drop.Of<Seq<Seq<Key>>>((paths, _, placement) => moved(
            paths.Filter(static path => !path.IsEmpty).Map(path => Keyed.Address(path, ScopeDescendants)).Strict(), target, placement)) with {
            Nests = Hierarchical,
            Own = Some<Func<Seq<Key>, Placement, Option<Fin<IO<Unit>>>>>((keys, placement) => Some(keys.Filter(rows.ByKey.ContainsKey).Strict())
                .Filter(static own => !own.IsEmpty).Map(own => moved(own, target, placement))),
        });

    internal AccessibilityProperties CollectionSpeech(Interaction.Choose choose, AccessibilityRole role, PhysicalAxis axis)
        => new() {
            Role = role,
            Label = Items.Name,
            Orientation = axis,
            SetSize = choose.Keys.Count, MultiSelectable = Selection.Of(choose.Chosen) is Selection.Many && choose.Chosen.IsSome,
        };

    internal Interaction.Choose Chooser(CollectionRows<T> rows) {
        bool ordered = Ordered && !Receives && !Hierarchical && !rows.Ranked;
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
        bool settable = Items.Settable && paths.ForAll(path => path.Count is 1 || WithChildren.IsSome);
        return new(targets.Map(static row => row.Item), (property, edit) => settable ? Applied(paths, edit) : IO.fail<Unit>(Fault.Of(EditingReason.ReadOnly, property.Key))) {
            Format = Format,
            Locked = settable ? [] : [new Key.Path([])],
        };
    }

    private IO<Unit> Applied(Seq<Seq<Key>> paths, Edit<T> edit)
        => Items.Edited(edit.Lifted<Seq<T>>((items, change) => Rewritten(items, paths, item => change(item).Map(Some))));

    // --- [FOLDING]

    private Option<(HashSet<Key> Keys, Option<Key> Owner)> Unfolded
        => Open.Map<(HashSet<Key> Keys, Option<Key> Owner)>(static open => (open.Value.IfNone([]), None))
            || Layout.Map<(HashSet<Key> Keys, Option<Key> Owner)>(layout => (layout.Value.Map(static held => held.Unfolded).IfNone([]), Key));

    internal bool Opened(Key key) => Unfolded.Exists(held => held.Keys.Contains(held.Owner.Map(key.Under).IfNone(key)));

    internal Option<IO<Unit>> Toggling(Key key)
        => Open.Map(open => Keyed.Toggled(open, key))
            .IfNone(() => Layout.Map(layout => layout.Unfolded(Unfolding(key))).Map(static unfolded => unfolded.Write(EditPhase.Commit, !unfolded.Value.IfNone(false))));

    internal Key Unfolding(Key key) => Key.Map(key.Under).IfNone(key);
}
