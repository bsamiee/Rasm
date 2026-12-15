using System.Globalization;
using Rasm.Traversals;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Mounting;
using Rasm.UI.Parts;
using Rasm.UI.Styling;
using SuperLinq;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct OutlineRow<T>(T Item, Key Key, int Depth, Option<bool> Open) where T : notnull;

public sealed record Elements<T>(Bound<Seq<T>> Items, Func<T, Item<T>> Face, Func<T, Key> Identity) : View.Component where T : notnull {

    // --- [STATE]

    private static readonly Key s_added = new Key.Named("added");

    public Arrangement Arrangement { get; init; } = new Arrangement.List();
    public Option<Func<T, Seq<T>>> Children { get; init; }
    public Option<Bound<HashSet<Key>>> Open { get; init; }
    public Option<Bound<Selection>> Chosen { get; init; }
    public Search Find { get; init; } = Search.Everything;
    public bool Ordered { get; init; } = true;
    public bool Removable { get; init; } = true;
    public Option<IO<Unit>> Added { get; init; }
    public Option<Func<Seq<Seq<T>>, Transfer>> Lifted { get; init; }
    public Option<Drop> Dropped { get; init; }
    public Factor Aspect { get; init; } = Factor.Unit;
    public bool Numbered { get; init; }
    public bool Follows { get; init; }
    public Option<Func<HashSet<Key>, IO<Unit>>> Viewed { get; init; }

    private Seq<T> Current => Items.Value.IfNone([]);

    private HashSet<Key> Opened => Open.Bind(static open => open.Value).IfNone([]);

    // --- [DRAWING]

    public override View Drawn(Context context)
        => Marked(Arrangement switch {
            Arrangement.List or Arrangement.Form => Listed(context, Rows(context, children: static _ => [])),
            Arrangement.Outline => Listed(context, Rows(context, Children.IfNone(static _ => []))),
            Arrangement.Frames frames => Framed(context, frames),
            Arrangement.Gallery gallery => Tiled(context, gallery),
            Arrangement.Icons => Segmented(context, static (face, _) => face.Icon.Map(static icon => (View)new View.Glyph(icon)).IfNone(() => new View.Text(face.Name))),
            Arrangement.Line => Segmented(context, (face, held) => Faced(context, face, held) with { Sizing = BoxSizing.Content with { Width = Sizing.Fill } }),
            Arrangement.Table => Tabled,
            Arrangement.Tabs => Tabbed,
        });

    private View Marked(View drawn) => Items.Mixed ? drawn.WithState(StyleState.Mixed) : drawn;

    private Seq<OutlineRow<T>> Rows(Context context, Func<T, Seq<T>> children)
        => Outline.Flatten(Current, children, Identity, item => !Find.Terms.IsEmpty || Opened.Contains(Identity(item)), item => Kept(context, item));

    private bool Kept(Context context, T item) => Find.Terms.IsEmpty || Matched(context, Face(item));

    private bool Matched(Context context, Item<T> face) => Find.Matches(face.Name, context.Format.Culture) || face.Note.Exists(note => Find.Matches(note, context.Format.Culture));

    private View Listed(Context context, Seq<OutlineRow<T>> rows) => Listing(context, rows, toHashMap(rows.Map(static row => (row.Key, row))), Chains(rows));

    private View Listing(Context context, Seq<OutlineRow<T>> rows, HashMap<Key, OutlineRow<T>> keyed, HashMap<Key, Seq<T>> chains)
        => new View.Stack(PhysicalAxis.Vertical,
            Seq<View>(new View.Scroll(PhysicalAxis.Vertical, Lister(rows.Map(static row => row.Key), chains, PhysicalAxis.Vertical, key => Element(context, keyed[key]))) {
                Rules = new ScrollRules { KeepsEnd = Follows },
            }.Grown)
            + AddedRow) {
            Spoken = Accessible.Derived with { Role = Children.IsSome ? AccessRole.Tree : AccessRole.List },
        }.Grown;

    private Seq<View> AddedRow
        => Added.Map(add => (View)new View.Layers(new View.Layers { Style = new(StyleRole.Add) }) {
            Key = s_added,
            Style = new(StyleRole.ListRow),
            Behavior = Behavior.None with { Part = new Part.Press(_ => add) },
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        }).ToSeq();

    private View Element(Context context, OutlineRow<T> row)
        => Rowed(context, row, Face(row.Item), Held(row.Item, row.Key)) with {
            Sizing = BoxSizing.Content with { Width = Sizing.Fill, Sticks = row.Open.Map(static _ => PhysicalAxis.Vertical) },
            Behavior = Behavior.None with { Menu = Acting(Face(row.Item).Actions, row.Key) },
            Spoken = Accessible.Derived with { Role = Children.IsSome ? AccessRole.TreeItem : AccessRole.ListItem, Label = Face(row.Item).Name, Expanded = row.Open },
        };

    private View Rowed(Context context, OutlineRow<T> row, Item<T> face, Snapshot<T> held)
        => new View.Stack(PhysicalAxis.Vertical,
            Seq<View>(new View.Stack(PhysicalAxis.Horizontal,
                (Children.IsSome ? Outline.Lead(row, Toggling(row.Key)) : face.Body.IsEmpty ? [] : [Outline.Chevron(Opened.Contains(row.Key), Toggling(row.Key))])
                + Faced(context, face, held).Cons(Trailing(context, row, face, held))) {
                Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            })
            + (Opened.Contains(row.Key) && !face.Body.IsEmpty ? Seq<View>(new Form<T>(held, face.Body) { Layout = new SessionLayout(row.Key) }) : []));

    private View Faced(Context context, Item<T> face, Snapshot<T> held)
        => new View.Stack(PhysicalAxis.Horizontal,
            face.Icon.Map(static icon => (View)new View.Glyph(icon)).ToSeq()
            + face.Picture.Map(static picture => Pictured(picture)).ToSeq()
            + Seq<View>(new View.Text(Find.Marked(face.Name, context.Format.Culture)) { Role = TypeRole.Label, Layout = new TextLayout { MaxLines = 1 } })
            + face.Note.Map(static note => (View)new View.Text(note) { Role = TypeRole.Note, Layout = new TextLayout { MaxLines = 1 } }).ToSeq()
            + face.On.Map(on => Form.Control<T>(on, held)).ToSeq());

    private Seq<View> Trailing(Context context, OutlineRow<T> row, Item<T> face, Snapshot<T> held)
        => (Children.IsSome ? face.Section.Map(static section => (View)new View.Text(section) { Role = TypeRole.Note }).ToSeq() : [])
            + Children.Map(children => children(row.Item).Count).Filter(static count => count > 0).Map(count => (View)new View.Text(count.ToString(context.Format.Culture)) { Style = new(StyleRole.Badge) }).ToSeq()
            + face.Progress.Map(static progress => (View)new ProgressIndicator(progress) { Form = ProgressStyle.Ring }).ToSeq()
            + face.Value.Map(value => Form.Control<T>(value, held)).ToSeq()
            + (face.Actions.IsEmpty ? [] : Seq<View>(new Strip<T>(face.Actions.Map(static action => (Row<T>)action), held) { Axis = PhysicalAxis.Horizontal }))
            + Removing(row.Key).Map(static remove => (View)new View.Layers { Style = new(StyleRole.Dismiss), Behavior = Behavior.None with { Part = new Part.Press(_ => remove) { Delete = remove } } }).ToSeq();

    private View Framed(Context context, Arrangement.Frames frames)
        => new View.Scroll(PhysicalAxis.Horizontal, Lister(Kept(context).Map(Identity), Flat, PhysicalAxis.Horizontal, key => Frame(context, frames, key))) {
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
        };

    private View Frame(Context context, Arrangement.Frames frames, Key key)
        => Keyed.Find(key).Map(item => Card(context, Face(item), Held(item, key), Numbering(key)) with {
            Sizing = new BoxSizing(Sizing.Content, frames.Height) { Aspect = Chosen.Bind(static chosen => chosen.Value).Exists(chosen => chosen.Holds(key)) ? Aspect : Factor.Unit },
            Behavior = Behavior.None with { Menu = Acting(Face(item).Actions, key) },
        }).IfNone(() => new View.Layers());

    private View Tiled(Context context, Arrangement.Gallery gallery)
        => new View.Stack(PhysicalAxis.Vertical,
            Seq<View>(new View.Scroll(PhysicalAxis.Vertical, Lister(Kept(context).Map(Identity), Flat, PhysicalAxis.Vertical, key => Tile(context, key)) with { Across = new Tracks(gallery.Tile) { AutoFill = true } }).Grown)
            + AddedRow).Grown;

    private View Tile(Context context, Key key)
        => Keyed.Find(key).Map(item => Card(context, Face(item), Held(item, key), Numbering(key)) with {
            Sizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Aspect },
            Behavior = Behavior.None with { Menu = Acting(Face(item).Actions, key) },
        }).IfNone(() => new View.Layers());

    private View Segmented(Context context, Func<Item<T>, Snapshot<T>, View> faced)
        => Chooser(Kept(context).Map(Identity), Flat).Map(choose => choose.Drawn(member => new View.Stack(PhysicalAxis.Horizontal,
                Kept(context).Map(item => member(faced(Face(item), Held(item, Identity(item))) with { Behavior = Behavior.None with { Menu = Acting(Face(item).Actions, Identity(item)) } }, Identity(item))))))
            .IfNone(() => new View.Stack(PhysicalAxis.Horizontal, Kept(context).Map(item => faced(Face(item), Held(item, Identity(item))))));

    private View Tabled
        => new Table<T>(new Content<Seq<T>>.Ready(Current), Identity, Group<T>.Derived.Bind(static group => group.Rows).Choose(row => row is Field<T> field ? Some(Column<T>.Of(field) with { Cell = Some<Func<T, View>>(held => Form.Control<T>(field, Held(held, Identity(held)))) }) : None)) {
            Chosen = Chosen,
            Find = Find,
            Children = Children,
            Open = Open,
            Numbered = Numbered,
            Follows = Follows,
            Moved = Ordered && Items.Settable ? Some<Func<Seq<Key>, Key, Placement, Fin<IO<Unit>>>>(Reordered) : None,
        };

    private View Tabbed
        => Chosen.Map(chosen => (View)new Tabs(Current.Map(Identity), key => Keyed.Find(key).Map(item => Tab(Face(item))).IfNone(() => new Item<Key>(key.Identifier)), Led(chosen)) {
            Order = Ordering,
            Content = Some<Func<Key, View>>(key => Keyed.Find(key).Map(item => (View)new Form<T>(Held(item, key), Face(item).Body) { Layout = new SessionLayout(key) }).IfNone(() => new View.Layers())),
        })
            .IfNone(() => new View.Stack(PhysicalAxis.Horizontal, Current.Map(item => (View)new View.Text(Face(item).Name))));

    private static Item<Key> Tab(Item<T> face) => new(face.Name) { Icon = face.Icon, Note = face.Note, Picture = face.Picture, Progress = face.Progress };

    // --- [CARDS]

    internal static View Card(Context context, Item<T> face, Snapshot<T> held, Option<Shortcut> shortcut)
        => new View.Layers(
            face.Picture.Map(static picture => Pictured(picture)).IfNone(() => new View.Layers { Style = new(StyleRole.Well) }).Grown,
            new View.Stack(PhysicalAxis.Vertical,
                Seq<View>(new View.Stack(PhysicalAxis.Horizontal,
                    face.Icon.Map(static icon => (View)new View.Glyph(icon)).ToSeq()
                    + Seq<View>(new View.Text(face.Name) { Role = TypeRole.Label, Layout = new TextLayout { MaxLines = 1 } })
                    + face.Progress.Map(static progress => (View)new ProgressIndicator(progress) { Form = ProgressStyle.Ring }).ToSeq()
                    + face.On.Map(on => Form.Control<T>(on, held)).ToSeq()))
                + face.Note.Map(static note => (View)new View.Text(note) { Role = TypeRole.Note }).ToSeq()
                + face.Value.Map(value => Form.Control<T>(value, held)).ToSeq()
                + (face.Body.IsEmpty ? [] : Seq<View>(new Form<T>(held, face.Body) { Layout = new SessionLayout(new Key.Named(face.Name)) }))
                + (face.Actions.IsEmpty ? [] : Seq<View>(new Strip<T>(face.Actions.Map(static action => (Row<T>)action), held) { Axis = PhysicalAxis.Horizontal }))) {
                Style = new(StyleRole.OverlayCaption),
                Align = UnitPoint.Bottom,
            }.Grown) {
            Style = new(StyleRole.Card),
            Spoken = Accessible.Derived with { Label = face.Name, Help = face.Note, Shortcut = shortcut },
        };

    internal static View Pictured(ItemPicture picture)
        => picture switch {
            ItemPicture.Still still => new View.Image(still.Source) { Rules = new ImageRules { Fit = ImageFit.Cover } },
            ItemPicture.Drawn drawn => drawn.View,
            ItemPicture.Live => new View.Layers { Style = new(StyleRole.Well) { States = [StyleState.Busy] } },
        };

    // --- [CHOICE]

    private Option<Part.Choose> Chooser(Seq<Key> keys, HashMap<Key, Seq<T>> chains)
        => Chosen.Map(chosen => new Part.Choose(keys, chosen) {
            Order = Ordering,
            Ordered = Ordered,
            Removable = Removable,
            Lifted = Lifted.Map<Func<Seq<Key>, IO<Transfer>>>(lift => moving => IO.pure(lift(moving.Choose(chains.Find)))),
            Viewed = Viewed,
        });

    private View.List Lister(Seq<Key> keys, HashMap<Key, Seq<T>> chains, PhysicalAxis axis, Func<Key, View> element)
        => Behaved(Chooser(keys, chains).Map(choose => choose.Listed(axis, element)).IfNone(() => new View.List(axis, keys, element)), chains);

    private View.List Behaved(View.List list, HashMap<Key, Seq<T>> chains)
        => list with {
            Behavior = list.Behavior with {
                Lift = Lifted.Map(lift => Lift.Of(moving => lift(moving.Choose(chains.Find)))),
                Drop = Dropped,
            },
        };

    private Bound<Seq<Key>> Ordering
        => new(Items.Key, Items.Name, Items.Value.Map(items => items.Map(Identity)), edit => Items.Edited(edit.In<Seq<T>>(
            items => Some(items.Map(Identity)),
            (items, keys) => keys.Traverse(key => items.Find(item => Identity(item) == key).ToFin(Fault.Of(UIReason.Missing, key))).As()))) {
            Settable = Items.Settable && (Ordered || Removable),
        };

    private Fin<IO<Unit>> Reordered(Seq<Key> moving, Key target, Placement placement) => Inserted(Current.Map(Identity).Filter(key => !moving.Exists(held => held == key)), moving, target, placement);

    private Fin<IO<Unit>> Inserted(Seq<Key> rest, Seq<Key> moving, Key target, Placement placement)
        => rest.Position(target).Map(at => Ordering.Write(EditPhase.Commit, Spliced(rest, moving, placement == Placement.After ? at + 1 : at))).ToFin(Fault.Of(UIReason.Missing, target));

    private static Seq<Key> Spliced(Seq<Key> rest, Seq<Key> moving, int at) => rest.Take(at) + moving + rest.Skip(at);

    private Bound<Key> Led(Bound<Selection> chosen)
        => new(chosen.Key, chosen.Name, chosen.Value.Bind(static held => held.Lead), edit => chosen.Edited(edit.In<Selection>(
            held => held.Lead || Current.Head.Map(Identity),
            static (_, key) => new Selection.One(Some(key))))) {
            Settable = chosen.Settable,
        };

    // --- [ITEMS]

    private HashMap<Key, T> Keyed => toHashMap(Current.Map(item => (Identity(item), item)));

    private HashMap<Key, Seq<T>> Flat => toHashMap(Current.Map(item => (Identity(item), Seq(item))));

    private Seq<T> Kept(Context context) => Current.Filter(item => Kept(context, item));

    private HashMap<Key, Seq<T>> Chains(Seq<OutlineRow<T>> rows)
        => toHashMap(rows.Zip(rows.Scan(Seq<T>(), static (chain, row) => chain.Take(row.Depth).Add(row.Item)).Tail, static (row, chain) => (row.Key, chain)));

    private Snapshot<T> Held(T item, Key key)
        => new([item], (_, edit) => Items.Edited(edit.In<Seq<T>>(
            items => items.Find(held => Identity(held) == key),
            (items, next) => items.Map(held => Identity(held) == key ? next : held))));

    private Option<IO<Unit>> Toggling(Key key) => Open.Filter(static open => open.Settable).Map(open => open.Write(EditPhase.Commit, Opened.SymmetricExcept([key])));

    private Option<IO<Unit>> Removing(Key key)
        => Removable && Items.Settable ? Some(Items.Write(EditPhase.Commit, Current.Filter(item => Identity(item) != key))) : None;

    private Option<Shortcut> Numbering(Key key)
        => Numbered
            ? Current.Map(Identity).Position(key).Filter(static at => at < 9).Map(static at => (Shortcut)new Shortcut.Pressed(ConsoleKey.D1 + at) { Modifiers = KeyModifiers.None })
            : None;

    private Seq<Command<Unit>> Acting(Seq<Command<T>> actions, Key key)
        => actions.Choose(action => Lowered(action, Targets(key)));

    private Seq<Key> Targets(Key key)
        => Chosen.Bind(static chosen => chosen.Value).Filter(chosen => chosen.Holds(key)).Map(chosen => Current.Map(Identity).Filter(chosen.Holds)).IfNone([key]);

    private Option<Command<Unit>> Lowered(Command<T> action, Seq<Key> targets)
        => action switch {
            Change<T> change => Some<Command<Unit>>(new Effect<Unit>(_ => Current.Traverse(item => targets.Exists(key => key == Identity(item)) ? change.Apply(item) : item).As()
                .Map(next => Items.Write(EditPhase.Commit, next))) {
                Name = action.Name, Help = action.Help, Icon = action.Icon, Keys = action.Keys, Emphasis = action.Emphasis,
            }),
            Effect<T> effect => Some<Command<Unit>>(new Effect<Unit>(_ => Current.Filter(item => targets.Exists(key => key == Identity(item))).Traverse(effect.Run).As()
                .Map(static runs => runs.MapM(static run => run).Map(static _ => unit))) {
                Name = action.Name, Help = action.Help, Icon = action.Icon, Keys = action.Keys, Emphasis = action.Emphasis,
            }),
            _ => None,
        };
}

public sealed record Board<T>(Seq<T> Items, Func<T, Item<T>> Face, Func<T, Key> Identity, Length Tile) : View.Component where T : notnull {
    public Func<T, CellSpan> Span { get; init; } = static _ => new(1, 1);
    public Factor Cell { get; init; } = Factor.Unit;
    public Option<Bound<Selection>> Chosen { get; init; }

    public override View Drawn(Context context) => Gridded(context, int.Max(1, (int)(context.Width / context.Theme[Tile])));

    private View Gridded(Context context, int columns)
        => Chosen.Map(chosen => new Part.Choose(Items.Map(Identity), chosen).Drawn(member => Grid(columns, Items.Map(item => member(Placed(context, item, columns), Identity(item))))))
            .IfNone(() => Grid(columns, Items.Map(item => Placed(context, item, columns))));

    private View Placed(Context context, T item, int columns)
        => Spanned(Elements<T>.Card(context, Face(item), new Snapshot<T>([item], static (_, _) => unitIO), None) with { Key = Identity(item) }, Span(item), columns);

    private View Spanned(View card, CellSpan span, int columns) => Spanned(card, int.Clamp(span.Columns, 1, columns), int.Max(1, span.Rows));

    private View Spanned(View card, int across, int down)
        => card with { Sizing = BoxSizing.Content with { Width = Sizing.Fill, Span = new CellSpan(across, down), Aspect = Factor.Validated(across * (float)Cell / down).ToOption() } };

    private static View Grid(int columns, Seq<View> tiles)
        => new View.Grid(new Tracks(toSeq(Enumerable.Repeat(Sizing.Fill, columns))), [tiles]) {
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Outline {
    private static readonly View s_blank = Faced(open: false) with { Style = new(StyleRole.Chevron) { Opacity = Fraction.MinValue } };

    public static Seq<OutlineRow<T>> Flatten<T>(Seq<T> roots, Func<T, Seq<T>> children, Func<T, Key> key, Func<T, bool> open, Func<T, bool> kept) where T : notnull
        => roots.Bind(root => toSeq(SuperEnumerable.TraverseDepthFirst((Item: root, Depth: 0, Opened: open(root)), node => node.Opened ? children(node.Item).Map(item => (Item: item, Depth: node.Depth + 1, Opened: open(item))) : [])))
            .Strict().Rev()
            .Fold(Seq<OutlineRow<T>>(), (below, node) => Gathered(below, node, children, key, kept));

    public static Seq<View> Lead<T>(OutlineRow<T> row, Option<IO<Unit>> toggle) where T : notnull
        => toSeq(Enumerable.Repeat(Chevron(None, None), row.Depth)).Add(Chevron(row.Open, toggle));

    public static View Chevron(Option<bool> open, Option<IO<Unit>> toggle)
        => open.Map(shown => Toggled(Faced(shown) with { Spoken = Accessible.Derived with { Role = AccessRole.Disclosure, Expanded = shown } }, toggle)).IfNone(s_blank);

    private static View Toggled(View chevron, Option<IO<Unit>> toggle) => toggle.Map(run => chevron with { Behavior = Behavior.None with { Part = new Part.Press(_ => run) } }).IfNone(chevron);

    private static View Faced(bool open) => new View.Layers { Style = new(StyleRole.Chevron) { States = open ? [StyleState.Chosen] : [] } };

    private static Seq<OutlineRow<T>> Gathered<T>(Seq<OutlineRow<T>> below, (T Item, int Depth, bool Opened) node, Func<T, Seq<T>> children, Func<T, Key> key, Func<T, bool> kept) where T : notnull
        => (Holding: node.Opened ? below.Head.Exists(next => next.Depth > node.Depth) : SuperEnumerable.TraverseDepthFirst(node.Item, item => children(item)).Skip(1).Any(kept), Kept: kept(node.Item)) switch {
            (true, _) => new OutlineRow<T>(node.Item, key(node.Item), node.Depth, Some(node.Opened)).Cons(below),
            (false, true) => new OutlineRow<T>(node.Item, key(node.Item), node.Depth, None).Cons(below),
            (false, false) => below,
        };
}
