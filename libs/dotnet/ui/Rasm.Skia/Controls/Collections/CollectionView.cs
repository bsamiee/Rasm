using System.Globalization;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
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
    public Option<Func<T, ImageRegistration>> Registration { get; init; }
    public Option<Func<T, (Option<string> Section, bool Pinned)>> Metadata { get; init; }
    public bool Disabled { get; init; }
    public Option<IO<Unit>> Cancelled { get; init; }
    public Option<Func<T, Seq<T>>> Children { get; init; }
    public Option<Func<T, Seq<T>, Fin<T>>> WithChildren { get; init; }
    public bool ScopeDescendants { get; init; }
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
    public bool ToggleOnPress { get; init; }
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

    private bool Hierarchical => Children.IsSome && Arrangement is Arrangement.Outline;

    private Option<Bound<Selection>> Selectable => Disabled ? Chosen.Map(static bound => bound with { Settable = false }) : Chosen;

    public CollectionView<T> WithSelection(Option<Key> current, Func<T, IO<Unit>> pick)
        => this with {
            Chosen = Some(Bound.OnCommit<Selection>(Items.Key, Items.Name, new Selection.One(current),
                selection => selection.Lead.Bind(key => Descendants(Current.Filter(Holds))
                    .Find(row => Keyed.Address(row.Path, ScopeDescendants) == key)).Map(row => pick(row.Item)).IfNone(unitIO))),
        };

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Projection Projected() => new(Rows(context.Format.Culture), toHashSet(Selection.Of(Chosen).Ordered), sectioned: !Hierarchical);
        View drawn = Arrangement switch {
            Arrangement.List list => Listed(Projected(), context, list),
            Arrangement.Form or Arrangement.Outline => Listed(Projected(), context, new Arrangement.List { Height = Sizing.Fill, ScrollChosenIntoView = true }),
            Arrangement.Frames frames => Frames(Projected(), context, frames),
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

    private sealed class CollectionItem(T item, Func<T, Item<T>> describe, Option<(Option<string> Section, bool Pinned)> metadata) {
        internal T Item => item;
        internal Item<T> Face => field ??= describe(item);
        internal bool Pinned => metadata.Map(static hints => hints.Pinned).IfNone(() => Face.Pinned);
        internal Option<string> Section => metadata.Map(static hints => hints.Section).IfNone(() => Face.Section);
    }

    private sealed class Projection(Seq<OutlineRow<CollectionItem>> rows, HashSet<Key> selected, bool sectioned = false) {
        internal Seq<OutlineRow<CollectionItem>> Rows { get; } = toSeq(rows.DistinctBy(static row => row.Key)).Strict();
        internal Seq<Key> Keys => field = field.IsEmpty ? Rows.Map(static row => row.Key).Strict() : field;
        internal HashMap<Key, (OutlineRow<CollectionItem> Row, int Index)> ByKey
            => field = field.IsEmpty ? Keyed.Index(Rows.Map(static (row, index) => (row.Key, (row, index)))) : field;
        internal bool Flat => !sectioned || Rows.ForAll(static row => row.Item.Section.IsNone);
        internal HashSet<Key> Selected { get; } = selected;

        internal Option<T> Find(Key key) => ByKey.Find(key).Map(static entry => entry.Row.Item.Item);

        private Seq<(Option<string> Name, Seq<OutlineRow<CollectionItem>> Rows)> Sections
            => Rows.IsEmpty ? [] : Flat ? [(None, Rows)] : toSeq(Rows.GroupAdjacent(static row => row.Item.Section,
                static (name, group) => (name, toSeq(group).Strict())));

        private static Text Heading(string name, Key first)
            => new(name) {
                Key = new Key.Named(nameof(StyleRole.Section)).Under(first),
                Role = TypeRole.Label,
                Style = new(StyleRole.Header),
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Sticks = PhysicalAxis.Vertical },
                Spoken = Accessible.Derived with { Role = AccessRole.Heading },
            };

        internal Seq<View> Sectioned(Func<Seq<OutlineRow<CollectionItem>>, View> draw)
            => Sections.Bind(section => section.Name.Map<View>(name => Heading(name, section.Rows[0].Key)).ToSeq().Add(draw(section.Rows)));

        internal List Window(Option<View> addition, Func<OutlineRow<CollectionItem>, int, int, View> draw,
            Func<OutlineRow<CollectionItem>, int, int, float> estimate, float fallback) {
            Seq<(Option<View> Heading, Seq<Key> Keys)> sections = Sections.Map(section => (
                section.Name.Map<View>(name => Heading(name, section.Rows[0].Key)), section.Rows.Map(static row => row.Key).Strict())).Strict();
            HashMap<Key, (int Index, int Count)> positions = Flat ? [] : Keyed.Index(sections.Bind(static section => section.Keys.Map((key, index) => (key, (index, section.Keys.Count)))));
            HashMap<Key, View> extras = Keyed.Index((sections.Choose(static section => section.Heading) + addition.ToSeq()).Choose(view => view.Key.Map(key => (key, view))));
            Seq<Key> keys = sections.Bind(section => section.Heading.Bind(static view => view.Key).ToSeq() + section.Keys) + addition.Bind(static view => view.Key).ToSeq();
            return new List(PhysicalAxis.Vertical, keys.Strict(), key => At(key, draw).IfNone(() => extras.Find(key).IfNone(Empty))) {
                Estimate = Some<Func<Key, float>>(key => At(key, estimate).IfNone(fallback)),
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            };

            Option<TValue> At<TValue>(Key key, Func<OutlineRow<CollectionItem>, int, int, TValue> select) where TValue : notnull
                => ByKey.Find(key).Map(entry => {
                    (int index, int count) = positions.Find(key).IfNone((entry.Index, Rows.Count));
                    return select(entry.Row, index, count);
                });
        }
    }

    private Seq<OutlineRow<CollectionItem>> Rows(CultureInfo culture) {
        Func<T, Item<T>> describe = item => Face(item).In(culture);
        CollectionItem Paired(T item) => new(item, describe, Metadata.Map(read => read(item)));
        Seq<CollectionItem> roots = Current.Filter(Holds).Map(Paired);
        return Children.Filter(_ => Arrangement is Arrangement.Outline).Match(
            Some: children => OutlineRow<CollectionItem>.Flatten(roots, held => children(held.Item).Map(Paired),
                held => Identity(held.Item), (_, key) => !Find.Terms.IsEmpty || Opened(key),
                Find.Terms.IsEmpty ? None : Some<Func<CollectionItem, bool>>(held => Find.Matches(held.Face, culture)),
                ScopeDescendants ? Some<Func<CollectionItem, Seq<Key>, Key>>(static (_, path) => Keyed.Address(path, scopeDescendants: true)) : None),
            None: () => OutlineRow<CollectionItem>.Listed(
                roots.Filter(held => Arrangement is Arrangement.Tabs || Find.Terms.IsEmpty || Find.Matches(held.Face, culture)), held => Identity(held.Item)));
    }

    private View Segmented(Projection projection, Func<OutlineRow<CollectionItem>, Snapshot<T>, View> faced)
        => Chooser(projection).Drawn(member => new Flex(PhysicalAxis.Horizontal, projection.Rows.Map(row => member(faced(row, Held(row)) with {
            Behavior = Behavior.None with { Menu = Acting(projection, row.Item.Face.Actions, row) },
        }, row.Key))));

    private View Tabbed(Projection projection)
        => Selectable.Match<View>(
            Some: chosen => new Tabs(projection.Keys, key => projection.ByKey.Find(key).Map(static entry => {
                Item<T> face = entry.Row.Item.Face;
                return new Item<Key>(face.Name) {
                    Icon = face.Icon, Section = entry.Row.Item.Section, Note = face.Note, Picture = face.Picture, Progress = face.Progress, Pinned = entry.Row.Item.Pinned, Terms = face.Terms,
                };
            }).IfNone(() => new Item<Key>(key.Identifier)), chosen.Focused(held => held.Lead || projection.Keys.Head,
                static (_, key) => new Selection.One(Some(key)))) {
                Enabled = _ => !Disabled,
                Order = Ordering(projection.Keys),
                Ordered = Ordered,
                Removable = Removable,
                Hovered = Hovering(projection.Find),
                Activated = Activating(projection.Find),
                Content = Some<Func<Key, View>>(key => projection.ByKey.Find(key)
                    .Bind(entry => Bodied(entry.Row.Item.Face, Held(entry.Row), key, Layout, Relaid, Pictures).Head).IfNone(static () => new Layers())),
            },
            None: () => new Flex(PhysicalAxis.Horizontal, projection.Rows.Map<View>(static row => new Text(row.Item.Face.Name))));

    private Table<T> Tabulated(Context context) {
        Seq<T> items = Current.Filter(Holds).Strict();
        Seq<Column<T>> columns = Group.Derived<T>().Bind(static group => group.Rows).Bind(Fields).Map(static field => new Column<T>(field));
        Seq<(T Item, Seq<Key> Path)> addresses = Descendants(items);
        Seq<Key> keys = items.Map(Identity).Distinct().Strict();
        HashSet<Key> roots = toHashSet(keys);
        Lazy<HashMap<Key, (T Item, Seq<Key> Path)>> indexed = new(() => Keyed.Index(addresses.Map(row => (Keyed.Address(row.Path, ScopeDescendants), row))));
        Option<(T Item, Seq<Key> Path)> Lookup(Key key) => indexed.Value.Find(key);

        return new Table<T>(new Content<Seq<T>>.Ready(items), Identity, columns) {
            Chosen = Selectable,
            Hovered = Hovering(key => Lookup(key).Map(static row => row.Item)),
            Activated = Activating(key => Lookup(key).Map(static row => row.Item)),
            RowActions = Some<Func<T, Key, Seq<Command<Unit>>>>((item, key) => {
                Item<T> face = Face(item).In(context.Format.Culture);
                Snapshot<T> Targets() {
                    Seq<(T Item, Seq<Key> Path)> targets = Chosen.Bind(static chosen => chosen.Value).Filter(chosen => chosen.Holds(key))
                        .Map(chosen => addresses.Filter(row => chosen.Holds(Keyed.Address(row.Path, ScopeDescendants))).Strict())
                        .Filter(static found => !found.IsEmpty).IfNone(() => Lookup(key).ToSeq());
                    return SnapshotOf(targets);
                }

                return Disabled || face.Actions.IsEmpty ? [] : Strip<T>.Listed(face.Actions, Targets());
            }),
            Find = Find,
            Children = Children,
            ScopeDescendants = ScopeDescendants,
            Open = Disabled ? Open.Map(static bound => bound with { Settable = false }) : Open,
            Numbered = Numbered,
            Follows = Follows,
            Moved = !Disabled && Ordered && Items.Settable && Children.IsNone
                ? Some<Func<Seq<Key>, Key, Placement, Fin<IO<Unit>>>>((moving, target, placement) => Keyed.Placed(keys, moving, target, placement)
                    .Map(placed => Ordering(keys).Write(EditPhase.Commit, placed)).ToFin(Fault.Of(SkiaReason.Unfit, target))) : None,
            Edited = !Disabled && Items.Settable ? Some<Func<Key, Edit<T>, IO<Unit>>>((key, edit) => Lookup(key)
                .Map(row => row.Path.Count is 1 || WithChildren.IsSome ? Applied([row.Path], edit) : IO.fail<Unit>(Fault.Of(SkiaReason.Derived, key)))
                .IfNone(() => IO.fail<Unit>(Fault.Of(SkiaReason.Missing, key)))) : None,
            Editable = key => WithChildren.IsSome || roots.Contains(key),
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

    private Option<View> Addition(CultureInfo culture)
        => Added.Filter(_ => !Disabled).Map(add => (View)new Layers(new Layers { Style = new(StyleRole.Add) }) {
            Key = s_added,
            Style = new(StyleRole.ListRow),
            Behavior = Behavior.None with { Part = new Part.Press(_ => add) },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Button,
                Label = Messages.Of(typeof(View).Assembly).Write(culture, "Add"),
            },
        });

    private Option<View> Removal(OutlineRow<CollectionItem> row, CultureInfo culture)
        => !Disabled && Removable && Items.Settable && !row.Item.Pinned && (row.Depth is 0 || WithChildren.IsSome)
            ? Some(Form.Dismiss(Items.Edited(new Edit<Seq<T>>(EditPhase.Commit, items => Rewritten(items, [row.Path], static _ => Option<T>.None)))) with {
                Key = new Key.Named(nameof(Removal)).Under(row.Key),
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Button,
                    Label = Messages.Of(typeof(View).Assembly).Write(culture, "Item.Remove", ("item", row.Item.Face.Name)),
                },
            })
            : None;

    private Behavior Transfers(Part.Choose choose, bool ownsChoice = false)
        => Behavior.None with {
            Part = !Disabled && ownsChoice ? Some<Part>(choose) : None,
            Lift = choose.Lifted.Map(static lift => new Lift(lift)),
            Drop = Disabled ? None : Dropped,
        };

    private Accessible CollectionSpeech(Part.Choose choose, AccessRole role, PhysicalAxis axis)
        => Accessible.Derived with {
            Role = role,
            Label = Items.Name,
            Orientation = axis,
            Collection = new AccessSet { SetSize = choose.Keys.Count, MultiSelectable = Selection.Of(choose.Chosen) is Selection.Many && choose.Chosen.IsSome },
        };

    private Part.Choose Chooser(Projection projection)
        => new(projection.Keys, Selectable) {
            Order = Disabled || Hierarchical ? None : Some(Ordering(projection.Keys)),
            Ordered = !Disabled && Ordered && !Hierarchical,
            Removable = !Disabled && Removable && (!Hierarchical || WithChildren.IsSome),
            Toggles = ToggleOnPress,
            Pinned = toHashSet(projection.Rows.Filter(static row => row.Item.Pinned).Map(static row => row.Key)),
            Lifted = Disabled ? None : Lifted.Map<Func<Seq<Key>, IO<Transfer>>>(lift => {
                HashMap<Key, Seq<T>> chains = Keyed.Index(projection.Rows.Zip(
                    projection.Rows.Scan(Seq<T>(), static (chain, row) => chain.Take(row.Depth).Add(row.Item.Item)).Tail,
                    static (row, chain) => (row.Key, chain)));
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

    private Bound<Seq<Key>> Ordering(Seq<Key> shown) {
        HashSet<Key> window = toHashSet(shown);
        return Items.Focused(items => Some(items.Map(Identity).Filter(window.Contains).Distinct().Strict()),
            (items, keys) => Keyed.Reordered(items, Identity, window, keys)) with {
            Settable = !Disabled && Items.Settable && (Ordered || Removable),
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

    private Snapshot<T> Held(OutlineRow<CollectionItem> row) => SnapshotOf([(row.Item.Item, row.Path)]);

    private Snapshot<T> SnapshotOf(Seq<(T Item, Seq<Key> Path)> targets) {
        Seq<Seq<Key>> paths = targets.Map(static row => row.Path).Strict();
        bool writable = !Disabled && Items.Settable && paths.ForAll(path => path.Count is 1 || WithChildren.IsSome);
        return new(targets.Map(static row => row.Item), (property, edit) => writable ? Applied(paths, edit) : IO.fail<Unit>(Fault.Of(SkiaReason.Derived, property.Key))) {
            Format = Items.Format,
            Locked = writable ? [] : [new Key.Path([])],
        };
    }

    private IO<Unit> Applied(Seq<Seq<Key>> paths, Edit<T> edit)
        => Items.Edited(new Edit<Seq<T>>(edit.Phase, items => Rewritten(items, paths, item => edit.Change(item).Map(Some))) {
            Border = edit.Border.Map<Func<Seq<T>, Fin<Seq<T>>>>(border => items => Rewritten(items, paths, item => border(item).Map(Some))),
            Fields = edit.Fields,
            Selection = edit.Selection,
        });

    private bool Opened(Key key)
        => Open.Bind(static open => open.Value).Map(open => open.Contains(key)).IfNone(() => Layout.Exists(layout => layout.Unfolded.Contains(Unfolding(key))));

    private Key Unfolding(Key key) => Key.Map(key.Under).IfNone(key);

    // --- [ACTIONS]

    private Seq<Command<Unit>> Acting(Projection projection, Seq<Command<T>> actions, OutlineRow<CollectionItem> row) {
        Snapshot<T> Targets() {
            Seq<OutlineRow<CollectionItem>> selected = Arrangement is not (Arrangement.Sheets or Arrangement.List { ExpandSelection: true }) && projection.Selected.Contains(row.Key)
                ? projection.Rows.Filter(held => projection.Selected.Contains(held.Key)).Strict() : [row];
            return SnapshotOf(selected.Map(static held => (held.Item.Item, held.Path)));
        }

        return Disabled || actions.IsEmpty ? [] : Strip<T>.Listed(actions, Targets());
    }
}
