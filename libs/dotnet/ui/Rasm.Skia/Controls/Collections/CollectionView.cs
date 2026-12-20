using System.Globalization;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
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

// --- [MODELS] --------------------------------------------------------------------------

public sealed partial record CollectionView<T>(Bound<Seq<T>> Items, Func<T, Item<T>> Face, Func<T, Key> Identity) : View.Component where T : notnull {

    // --- [STATE]

    private static readonly Key s_added = new Key.Named(nameof(Added));

    public Arrangement Arrangement { get; init; } = new Arrangement.List();
    public FrameComposition Composition { get; init; } = new FrameComposition.Filmstrip();
    public Option<TrackMotion> Motion { get; init; }
    public Option<NodaTime.Duration> Clock { get; init; }
    public Option<Func<T, SKRect>> RegisteredBounds { get; init; }
    public bool Disabled { get; init; }
    public Option<IO<Unit>> Cancelled { get; init; }
    public Option<Func<T, Seq<T>>> Children { get; init; }
    public Option<Bound<HashSet<Key>>> Open { get; init; }
    public Option<Bound<Selection>> Chosen { get; init; }
    public Search Find { get; init; } = Search.Everything;
    public Func<T, bool> Holds { get; init; } = static _ => true;
    public Option<Func<T, float>> Weight { get; init; }
    public Option<Func<Seq<(T Item, float Start, float End)>, View>> Track { get; init; }
    public Option<Key> Hover { get; init; }
    public Option<Func<Option<T>, IO<Unit>>> Hovered { get; init; }
    public Option<Func<T, IO<Unit>>> Activated { get; init; }
    public Option<Func<T, Edit<string>, IO<Unit>>> Renamed { get; init; }
    public bool Ordered { get; init; } = true;
    public bool Removable { get; init; } = true;
    public Option<IO<Unit>> Added { get; init; }
    public Option<Func<Seq<Seq<T>>, Transfer>> Lifted { get; init; }
    public Option<Drop> Dropped { get; init; }
    public Factor Aspect { get; init; } = Factor.Unit;
    public bool Numbered { get; init; }
    public bool Follows { get; init; }
    public Option<Func<HashSet<Key>, IO<Unit>>> Viewed { get; init; }
    public Option<SessionLayout> Layout { get; init; }
    public Func<Func<SessionLayout, SessionLayout>, IO<Unit>> Relaid { get; init; } = static _ => IO.pure(unit);
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;

    private Seq<T> Current => Items.Value.IfNone([]);

    private Option<Bound<Selection>> Selectable => Disabled ? Chosen.Map(static bound => bound with { Settable = false }) : Chosen;

    public CollectionView<T> WithSelection(Option<Key> current, Func<T, IO<Unit>> pick)
        => this with {
            Chosen = Some(Bound.OnCommit<Selection>(Items.Key, Items.Name, new Selection.One(current),
                selection => selection.Lead.Bind(key => Current.Find(item => Identity(item) == key)).Map(pick).IfNone(unitIO))),
        };

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Projection Projected() => new(Rows(context.Format.Culture), sectioned: Children.IsNone);
        View drawn = Arrangement switch {
            Arrangement.List list => Listed(Projected(), context, list),
            Arrangement.Form or Arrangement.Outline => Listed(Projected(), context, new Arrangement.List { Height = Sizing.Fill, ScrollChosenIntoView = true }),
            Arrangement.Frames frames => Frames(Rows(context.Format.Culture), context, frames),
            Arrangement.Sheets sheets => Sheets(Projected(), context, sheets),
            Arrangement.Gallery gallery => Gallery(Projected(), context, gallery),
            Arrangement.Icons => Segmented(Projected(), static (row, _) => row.Item.Face.Icon.Map(static icon => (View)new Glyph(icon)).IfNone(() => new Text(row.Item.Face.Name))),
            Arrangement.Line or Arrangement.Sentence => Segmented(Projected(), (row, held) => Faced(context, row.Key, row.Item.Face, held, None).Stretched(PhysicalAxis.Horizontal)),
            Arrangement.Table => Tabulated(context),
            Arrangement.Tabs => Tabbed(Projected()),
        };
        View marked = Items.Mixed ? drawn.WithState(StyleState.Mixed) : drawn;
        return Disabled ? marked.WithState(StyleState.Disabled) : marked;
    }

    // --- [ROWS]

    private sealed class Projection(Seq<OutlineRow<(T Item, Item<T> Face)>> rows, bool sectioned = false) {
        internal Seq<OutlineRow<(T Item, Item<T> Face)>> Rows { get; } = rows;
        internal Seq<Key> Keys { get; } = rows.Map(static row => row.Key).Strict();
        internal HashMap<Key, (OutlineRow<(T Item, Item<T> Face)> Row, int Index)> ByKey { get; } = toHashMap(rows.Map(static (row, index) => (row.Key, (row, index))));
        internal bool Flat => !sectioned || Rows.ForAll(static row => row.Item.Face.Section.IsNone);

        internal Option<T> Find(Key key) => ByKey.Find(key).Map(static entry => entry.Row.Item.Item);

        internal Seq<View> Sectioned(Func<Seq<OutlineRow<(T Item, Item<T> Face)>>, View> draw)
            => Rows.IsEmpty ? [] : Flat ? [draw(Rows)] : toSeq(Rows.GroupAdjacent(static row => row.Item.Face.Section, (section, group) =>
                section.Map<View>(name => new Text(name) {
                    Key = new Key.Named(nameof(StyleRole.Section)).Under(group[0].Key),
                    Role = TypeRole.Label,
                    Style = new(StyleRole.Header),
                    BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Sticks = PhysicalAxis.Vertical },
                    Spoken = Accessible.Derived with { Role = AccessRole.Heading },
                }).ToSeq().Add(draw(toSeq(group))))).Flatten();
    }

    private Seq<OutlineRow<(T Item, Item<T> Face)>> Rows(CultureInfo culture) {
        (T Item, Item<T> Face) Paired(T item) => (item, Face(item).In(culture));
        Seq<(T Item, Item<T> Face)> roots = Current.Filter(Holds).Map(Paired);
        return Children.Filter(_ => Arrangement is Arrangement.Outline).Match(
            Some: children => OutlineRow<(T Item, Item<T> Face)>.Flatten(roots, held => children(held.Item).Map(Paired),
                held => Identity(held.Item), (_, key) => !Find.Terms.IsEmpty || Opened(key),
                Find.Terms.IsEmpty ? None : Some<Func<(T Item, Item<T> Face), bool>>(held => Find.Matches(held.Face, culture))),
            None: () => roots.Filter(held => Arrangement is Arrangement.Tabs || Find.Matches(held.Face, culture))
                .Map(held => new OutlineRow<(T Item, Item<T> Face)>(held, Identity(held.Item), 0, DisclosureState.Leaf))).Strict();
    }

    private View Segmented(Projection projection, Func<OutlineRow<(T Item, Item<T> Face)>, Snapshot<T>, View> faced)
        => Chooser(projection).Drawn(member => new Flex(PhysicalAxis.Horizontal, projection.Rows.Map(row => member(faced(row, Held([row.Item.Item])) with {
            Behavior = Behavior.None with { Menu = Acting(row.Item.Face.Actions, row.Item.Item) },
        }, row.Key))));

    private View Tabbed(Projection projection)
        => Selectable.Match<View>(
            Some: chosen => new Tabs(projection.Keys, key => projection.ByKey.Find(key).Map(static entry => {
                Item<T> face = entry.Row.Item.Face;
                return new Item<Key>(face.Name) {
                    Icon = face.Icon, Section = face.Section, Note = face.Note, Picture = face.Picture, Progress = face.Progress, Pinned = face.Pinned, Terms = face.Terms,
                };
            }).IfNone(() => new Item<Key>(key.Identifier)), chosen.Focused(held => held.Lead || projection.Keys.Head,
                static (_, key) => new Selection.One(Some(key)))) {
                Enabled = _ => !Disabled,
                Order = Ordering,
                Ordered = Ordered,
                Removable = Removable,
                Hovered = Hovering(projection.Find),
                Activated = Activating(projection.Find),
                Content = Some<Func<Key, View>>(key => projection.ByKey.Find(key).Map(static entry => entry.Row.Item)
                    .Bind(row => Bodied(row.Face, Held([row.Item]), key, Layout, Relaid, Pictures).Head).IfNone(static () => new Layers())),
            },
            None: () => new Flex(PhysicalAxis.Horizontal, projection.Rows.Map<View>(static row => new Text(row.Item.Face.Name))));

    private Table<T> Tabulated(Context context) {
        Seq<T> items = Current.Filter(Holds).Strict();
        HashMap<Key, T> keyed = toHashMap(items.Map(item => (Identity(item), item)));
        Seq<Column<T>> columns = Group.Derived<T>().Bind(static group => group.Rows).Bind(Fields).Map(static field => new Column<T>(field));
        return new Table<T>(new Content<Seq<T>>.Ready(items), Identity, columns) {
            Chosen = Selectable,
            Hovered = Hovering(keyed.Find),
            Activated = Activating(keyed.Find),
            Actions = item => Acting(Face(item).In(context.Format.Culture).Actions, item),
            Find = Find,
            Children = Children,
            Open = Disabled ? Open.Map(static bound => bound with { Settable = false }) : Open,
            Numbered = Numbered,
            Follows = Follows,
            Moved = !Disabled && Ordered && Items.Settable ? Some(Reordered) : None,
            Edited = !Disabled && Items.Settable ? Some<Func<Key, Edit<T>, IO<Unit>>>((key, edit) => Applied([key], edit)) : None,
            Sized = Layout.Filter(_ => !Disabled).Map(layout => Form.Sized(Unfolding(new Key.Named(nameof(SessionLayout.Sized))), layout, Relaid)),
        };
    }

    private static Seq<Field<T>> Fields(Row<T> row)
        => row switch {
            Field<T> field => [field],
            Group<T> group => group.Rows.Bind(Fields),
            Command<T> or Display<T> => [],
        };

    // --- [CHOICE]

    private Option<View> Addition
        => Added.Filter(_ => !Disabled).Map(add => (View)new Layers(new Layers { Style = new(StyleRole.Add) }) {
            Key = s_added,
            Style = new(StyleRole.ListRow),
            Behavior = Behavior.None with { Part = new Part.Press(_ => add) },
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        });

    private Option<View> Removal(OutlineRow<(T Item, Item<T> Face)> row)
        => !Disabled && Removable && Items.Settable && !row.Item.Face.Pinned
            ? Some(Form.Dismiss(Items.Edited(new Edit<Seq<T>>(EditPhase.Commit, items => items.Filter(item => Identity(item) != row.Key)))) with {
                Key = new Key.Named(nameof(Removal)).Under(row.Key),
            })
            : None;

    private Behavior Transfers(Part.Choose choose)
        => Behavior.None with {
            Lift = choose.Lifted.Map(static lift => new Lift(lift)),
            Drop = Disabled ? None : Dropped,
        };

    private Part.Choose Chooser(Projection projection)
        => new(projection.Keys, Selectable) {
            Order = Disabled ? None : Some(Ordering),
            Ordered = !Disabled && Ordered,
            Removable = !Disabled && Removable,
            Pinned = toHashSet(projection.Rows.Filter(static row => row.Item.Face.Pinned).Map(static row => row.Key)),
            Lifted = Disabled ? None : Lifted.Map<Func<Seq<Key>, IO<Transfer>>>(lift => {
                HashMap<Key, Seq<T>> chains = Chains(projection.Rows);
                return moving => IO.pure(lift(moving.Choose(chains.Find)));
            }),
            Viewed = Viewed,
            Hovered = Hovering(projection.Find),
            Activated = Activating(projection.Find),
        };

    private Option<Func<Option<Key>, IO<Unit>>> Hovering(Func<Key, Option<T>> find)
        => Hovered.Filter(_ => !Disabled).Map<Func<Option<Key>, IO<Unit>>>(hover => key => hover(key.Bind(find)));

    private Option<Func<Key, IO<Unit>>> Activating(Func<Key, Option<T>> find)
        => Activated.Filter(_ => !Disabled).Map<Func<Key, IO<Unit>>>(activate => key => IO.lift(find(key).ToFin(Fault.Of(SkiaReason.Missing, key))).Bind(activate));

    private Bound<Seq<Key>> Ordering
        => Items.Focused(items => Some(items.Map(Identity)),
            (items, keys) => {
                HashMap<Key, T> keyed = toHashMap(items.Map(item => (Identity(item), item)));
                return keys.Traverse(key => keyed.Find(key).ToFin(Fault.Of(SkiaReason.Missing, key))).As();
            }) with {
            Settable = !Disabled && Items.Settable && (Ordered || Removable),
        };

    private Fin<IO<Unit>> Reordered(Seq<Key> moving, Key target, Placement placement) {
        HashSet<Key> moved = toHashSet(moving);
        Seq<Key> rest = Current.Map(Identity).Filter(key => !moved.Contains(key)).Strict();
        return rest.Position(target)
            .Map(at => placement == Placement.After ? at + 1 : at)
            .Map(at => Ordering.Write(EditPhase.Commit, rest.Take(at) + moving + rest.Skip(at)))
            .ToFin(Fault.Of(SkiaReason.Missing, target));
    }

    // --- [ITEMS]

    private static HashMap<Key, Seq<T>> Chains(Seq<OutlineRow<(T Item, Item<T> Face)>> rows)
        => toHashMap(rows.Zip(rows.Scan(Seq<T>(), static (chain, row) => chain.Take(row.Depth).Add(row.Item.Item)).Tail, static (row, chain) => (row.Key, chain)));

    private Snapshot<T> Held(Seq<T> targets) => new(targets, (_, edit) => Applied(toHashSet(targets.Map(Identity)), edit)) { Format = Items.Format };

    private IO<Unit> Applied(HashSet<Key> keys, Edit<T> edit)
        => Items.Edited(new Edit<Seq<T>>(edit.Phase, items => items.Traverse(item => keys.Contains(Identity(item)) ? edit.Change(item) : item).As()));

    private bool Opened(Key key)
        => Arrangement is Arrangement.List { ExpandSelection: true }
            ? Chosen.Bind(static chosen => chosen.Value).Exists(selection => selection.Holds(key))
            : Open.Bind(static open => open.Value).Map(open => open.Contains(key)).IfNone(() => Layout.Exists(layout => layout.Unfolded.Contains(Unfolding(key))));

    private Option<IO<Unit>> Toggling(Key key)
        => Arrangement is Arrangement.List { ExpandSelection: true }
            ? Selectable.Filter(static chosen => chosen.Settable).Map(chosen => chosen.Edited(new Edit<Selection>(EditPhase.Commit,
                selection => selection.Pressed(Current.Map(Identity), key, KeyModifiers.Primary, clicked: true))))
            : Open.Map(open => !Disabled && open.Settable ? Some(open.Edited(new Edit<HashSet<Key>>(EditPhase.Commit, held => held.SymmetricExcept([key])))) : None)
                .IfNone(() => Layout.Filter(_ => !Disabled).Map(_ => Relaid(layout => layout with { Unfolded = layout.Unfolded.SymmetricExcept([Unfolding(key)]) })));

    private Key Unfolding(Key key) => Key.Map(key.Under).IfNone(key);

    // --- [ACTIONS]

    private Seq<Command<Unit>> Acting(Seq<Command<T>> actions, T item)
        => Disabled || actions.IsEmpty ? [] : Strip<T>.Listed(actions, Held(Chosen.Bind(static chosen => chosen.Value)
            .Filter(chosen => Arrangement is not (Arrangement.Sheets or Arrangement.List { ExpandSelection: true }) && chosen.Holds(Identity(item)))
            .Map(chosen => Current.Filter(held => chosen.Holds(Identity(held)))).IfNone([item])));
}
