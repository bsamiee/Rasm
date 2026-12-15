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
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using SuperLinq;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct OutlineRow<T>(T Item, Key Key, int Depth, Option<bool> Open) where T : notnull;

public sealed record Elements<T>(Bound<Seq<T>> Items, Func<T, Item<T>> Face, Func<T, Key> Identity) : View.Component where T : notnull {

    // --- [STATE]

    private static readonly Key s_added = new Key.Named(nameof(Added));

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
    public Option<SessionLayout> Layout { get; init; }
    public Func<Func<SessionLayout, SessionLayout>, IO<Unit>> Relaid { get; init; } = static _ => IO.pure(unit);
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;

    private Seq<T> Current => Items.Value.IfNone([]);

    private StyleSheet Framing
        => new([(StyleRole.Card, new ViewStyle { Aspect = Factor.Unit, States = [(StyleState.HoverWithin, new ViewStyle { Aspect = Factor.Clamped(((float)Aspect + 1f) / 2f) })] })]);

    // --- [DRAWING]

    public override View Drawn(Context context) {
        View drawn = Arrangement switch {
            Arrangement.List or Arrangement.Form => Listed(Rows(context, static _ => []), context),
            Arrangement.Outline => Listed(Rows(context, Children.IfNone(static () => static _ => [])), context),
            Arrangement.Frames frames => new View.Scroll(PhysicalAxis.Horizontal, Lister(Rows(context, static _ => []), PhysicalAxis.Horizontal, (rows, row) =>
                Carded(rows, row, new BoxSizing(Sizing.Content, frames.Height) { Aspect = Chosen.Bind(static chosen => chosen.Value).Exists(chosen => chosen.Holds(row.Key)) ? Some(Aspect) : None }, Framing))) {
                Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            },
            Arrangement.Gallery gallery => new View.Scroll(PhysicalAxis.Vertical, Sectioned(Rows(context, static _ => []), list => list with { Across = new Tracks(gallery.Tile) { AutoFill = true } },
                (rows, row) => Carded(rows, row, BoxSizing.Content with { Width = Sizing.Fill, Aspect = Aspect }, StyleSheet.Empty))).Grown,
            Arrangement.Icons => Segmented(Rows(context, static _ => []), static (row, _) => row.Item.Face.Icon.Map(static icon => (View)new View.Glyph(icon)).IfNone(() => new View.Text(row.Item.Face.Name))),
            Arrangement.Line => Segmented(Rows(context, static _ => []), (row, held) => Faced(context, row.Item.Face, held) with { Sizing = BoxSizing.Content with { Width = Sizing.Fill } }),
            Arrangement.Table => new Table<T>(new Content<Seq<T>>.Ready(Current), Identity, Group<T>.Derived.Bind(static group => group.Rows).Bind(Fields)
                .Map(Column<T>.Of)) {
                Chosen = Chosen,
                Find = Find,
                Children = Children,
                Open = Open,
                Numbered = Numbered,
                Follows = Follows,
                Moved = Ordered && Items.Settable ? Some<Func<Seq<Key>, Key, Placement, Fin<IO<Unit>>>>(Reordered) : None,
                Edited = Items.Settable ? Some<Func<Key, Edit<T>, IO<Unit>>>((key, edit) => Written([key], edit)) : None,
                Sized = Layout.Map(layout => Form.Sized(Unfolding(new Key.Named(nameof(SessionLayout.Sized))), layout, Relaid)),
            },
            Arrangement.Tabs => Tabbed(toHashMap(Current.Map(item => (Identity(item), item)))),
        };
        return Items.Mixed ? drawn.WithState(StyleState.Mixed) : drawn;
    }

    private Seq<OutlineRow<(T Item, Item<T> Face)>> Rows(Context context, Func<T, Seq<T>> children)
        => Outline.Flatten(
            Current.Map(Paired),
            held => children(held.Item).Map(Paired),
            held => Identity(held.Item),
            held => !Find.Terms.IsEmpty || Opened(Identity(held.Item)),
            held => Find.Terms.IsEmpty || held.Face.Note.ToSeq().Cons(held.Face.Name).Exists(text => Find.Matches(text, context.Format.Culture)));

    private (T Item, Item<T> Face) Paired(T item) => (item, Face(item));

    // --- [ROWS]

    private View Listed(Seq<OutlineRow<(T Item, Item<T> Face)>> rows, Context context)
        => Resized(new View.Scroll(PhysicalAxis.Vertical, Sectioned(rows, static list => list, (_, row) => Element(context, row, Held([row.Item.Item])))) {
            Rules = new ScrollRules { KeepsEnd = Follows },
            Spoken = Accessible.Derived with { Role = Children.IsSome ? AccessRole.Tree : AccessRole.List },
        }.Grown, rows.Count * context.Theme.Control);

    private View Resized(View list, float full)
        => (from layout in Layout
            let key = Unfolding(new Key.Named(nameof(SessionLayout.Sized)))
            from range in AxisRange.Validated(full, 0f).ToOption()
            let plane = new PlotPlane.Track(PhysicalAxis.Vertical, new Axis.Linear(range))
            let length = layout.Sized.Find(key)
            select (View)new View.Stack(PhysicalAxis.Vertical,
                length.Map(held => list with { Sizing = list.Sizing with { Height = new Sizing.Fixed(new Length.Points(held)) } }).IfNone(list),
                (Form.Resizer(Form.Sized(key, layout, Relaid), key, Items.Name, length.IfNone(full), Some(full), plane) with {
                    Face = static (_, _) => new View.Layers { Style = new(StyleRole.Grip) }.Stretched(PhysicalAxis.Horizontal),
                }).Drawn(plane) with {
                    Sizing = new BoxSizing(Sizing.Fill, Sizing.Content),
                }) {
                Sizing = list.Sizing,
            }).IfNone(list);

    private View Element(Context context, OutlineRow<(T Item, Item<T> Face)> row, Snapshot<T> held)
        => new View.Stack(PhysicalAxis.Vertical,
            Seq<View>(new View.Stack(PhysicalAxis.Horizontal,
                (Children.IsSome ? Outline.Lead(row, Toggling(row.Key)) : row.Item.Face.Body.IsEmpty ? [] : [Outline.Chevron(Opened(row.Key), Toggling(row.Key))])
                + Faced(context, row.Item.Face, held).Cons(
                    (Children.IsSome ? row.Item.Face.Section.Map(static section => (View)new View.Text(section) { Role = TypeRole.Note }).ToSeq() : [])
                    + Children.Map(children => children(row.Item.Item).Count).Filter(static count => count > 0)
                        .Map(count => (View)new View.Text(count.ToString(context.Format.Culture)) { Style = new(StyleRole.Badge) }).ToSeq()
                    + row.Item.Face.Progress.Map(static progress => (View)new ProgressIndicator(progress) { Form = ProgressStyle.Ring }).ToSeq()
                    + row.Item.Face.Value.Map(value => Form.Control<T>(value, held)).ToSeq()
                    + Actioned(row.Item.Face, held)
                    + (Removable && Items.Settable ? Some(Items.Write(EditPhase.Commit, Current.Filter(item => Identity(item) != row.Key))) : None).Map(static remove => (View)new View.Layers {
                        Style = new(StyleRole.Dismiss),
                        Behavior = Behavior.None with { Part = new Part.Press(_ => remove) { Delete = remove } },
                        Spoken = Accessible.Derived with { Role = AccessRole.Button },
                    }).ToSeq())) {
                Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            })
            + (Opened(row.Key) ? Bodied(row.Item.Face, held, row.Key, Layout, Relaid, Pictures) : [])) {
            Sizing = BoxSizing.Content with { Width = Sizing.Fill, Sticks = row.Open.Map(static _ => PhysicalAxis.Vertical) },
            Behavior = Behavior.None with { Menu = Acting(row.Item.Face.Actions, row.Item.Item) },
            Spoken = Accessible.Derived with { Role = Children.IsSome ? AccessRole.TreeItem : AccessRole.ListItem, Label = row.Item.Face.Name, Expanded = row.Open },
        };

    private View Faced(Context context, Item<T> face, Snapshot<T> held)
        => new View.Stack(PhysicalAxis.Horizontal,
            face.Icon.Map(static icon => (View)new View.Glyph(icon)).ToSeq()
            + face.Picture.Map(picture => Pictured(picture, Pictures)).ToSeq()
            + Seq<View>(new View.Text(Find.Marked(face.Name, context.Format.Culture)) { Role = TypeRole.Label, Layout = new TextLayout { MaxLines = 1 } })
            + face.Note.Map(static note => (View)new View.Text(note) { Role = TypeRole.Note, Layout = new TextLayout { MaxLines = 1 } }).ToSeq()
            + face.On.Map(on => Form.Control<T>(on, held)).ToSeq());

    internal static Seq<View> Bodied(Item<T> face, Snapshot<T> held, Key key, Option<SessionLayout> layout, Func<Func<SessionLayout, SessionLayout>, IO<Unit>> relaid,
        Func<ItemPicture.Live, Option<Fin<ImageSource>>> pictures)
        => face.Body.IsEmpty ? [] : [new Form<T>(held, face.Body) { Layout = layout.IfNone(() => new SessionLayout(key)), Relaid = relaid, Pictures = pictures }];

    private static Seq<View> Actioned(Item<T> face, Snapshot<T> held)
        => face.Actions.IsEmpty
            ? []
            : [new View.Layers(new Strip<T>(face.Actions.Map(static action => (Row<T>)action), held) { Axis = PhysicalAxis.Horizontal }) { Style = new(StyleRole.Actions) }];

    // --- [TILES]

    private View Carded(Seq<OutlineRow<(T Item, Item<T> Face)>> rows, OutlineRow<(T Item, Item<T> Face)> row, BoxSizing sizing, StyleSheet rules) {
        Snapshot<T> held = Held([row.Item.Item]);
        Option<Shortcut> shortcut = Numbered
            ? rows.Take(9).Map(static shown => shown.Key).Position(row.Key).Map(static at => (Shortcut)new Shortcut.Pressed(ConsoleKey.D1 + at) { Modifiers = KeyModifiers.None })
            : None;
        View card = Card(row.Item.Face, held, Bodied(row.Item.Face, held, row.Key, Layout, Relaid, Pictures), shortcut, Pictures);
        return card with {
            Sizing = sizing,
            Style = card.Style with { Rules = rules },
            Behavior = Behavior.None with { Menu = Acting(row.Item.Face.Actions, row.Item.Item) },
        };
    }

    private View Segmented(Seq<OutlineRow<(T Item, Item<T> Face)>> rows, Func<OutlineRow<(T Item, Item<T> Face)>, Snapshot<T>, View> faced)
        => Chooser(rows.Map(static row => row.Key), Chains(rows)).Drawn(member => new View.Stack(PhysicalAxis.Horizontal, rows.Map(row => member(faced(row, Held([row.Item.Item])) with {
            Behavior = Behavior.None with { Menu = Acting(row.Item.Face.Actions, row.Item.Item) },
        }, row.Key))));

    private View Tabbed(HashMap<Key, T> keyed)
        => Chosen.Map(chosen => (View)new Tabs(Current.Map(Identity), key => keyed.Find(key).Map(item => Face(item)).Map(static face => new Item<Key>(face.Name) {
            Icon = face.Icon, Note = face.Note, Picture = face.Picture, Progress = face.Progress,
        }).IfNone(() => new Item<Key>(key.Identifier)), Form.Focused(chosen, chosen.Key, chosen.Name, held => held.Lead || Current.Head.Map(Identity),
                static (_, key) => FinSucc<Selection>(new Selection.One(Some(key))))) {
            Order = Ordering,
            Content = Some<Func<Key, View>>(key => keyed.Find(key).Bind(item => Bodied(Face(item), Held([item]), key, Layout, Relaid, Pictures).Head).IfNone(() => new View.Layers())),
        })
            .IfNone(() => new View.Stack(PhysicalAxis.Horizontal, Current.Map(item => (View)new View.Text(Face(item).Name))));

    private static Seq<Field<T>> Fields(Row<T> row)
        => row switch {
            Field<T> field => [field],
            Group<T> group => group.Rows.Bind(Fields),
            Command<T> or Display<T> => [],
        };

    // --- [CARDS]

    internal static View Card(Item<T> face, Snapshot<T> held, Seq<View> body, Option<Shortcut> shortcut, Func<ItemPicture.Live, Option<Fin<ImageSource>>> pictures)
        => new View.Layers(
            face.Picture.Map(picture => Pictured(picture, pictures)).IfNone(() => new View.Layers { Style = new(StyleRole.Well) }).Grown,
            new View.Stack(PhysicalAxis.Vertical,
                Seq<View>(new View.Stack(PhysicalAxis.Horizontal,
                    shortcut.Map(static key => (View)new View.Text(key.Spelled) { Style = new(StyleRole.Badge) }).ToSeq()
                    + face.Icon.Map(static icon => (View)new View.Glyph(icon)).ToSeq()
                    + Seq<View>(new View.Text(face.Name) { Role = TypeRole.Label, Layout = new TextLayout { MaxLines = 1 } })
                    + face.Progress.Map(static progress => (View)new ProgressIndicator(progress) { Form = ProgressStyle.Ring }).ToSeq()
                    + face.On.Map(on => Form.Control<T>(on, held)).ToSeq()))
                + face.Note.Map(static note => (View)new View.Text(note) { Role = TypeRole.Note }).ToSeq()
                + face.Value.Map(value => Form.Control<T>(value, held)).ToSeq()
                + body
                + Actioned(face, held)) {
                Style = new(StyleRole.OverlayCaption),
                Align = UnitPoint.Bottom,
            }.Grown) {
            Style = new(StyleRole.Card),
            Spoken = Accessible.Derived with { Label = face.Name, Help = face.Note, Shortcut = shortcut },
        };

    internal static View Pictured(ItemPicture picture, Func<ItemPicture.Live, Option<Fin<ImageSource>>> pictures)
        => picture switch {
            ItemPicture.Still still => Covered(still.Source),
            ItemPicture.Drawn drawn => drawn.View,
            ItemPicture.Live live => new LivePicture(live, pictures(live)),
        };

    private static View Covered(ImageSource source) => new View.Image(source) { Rules = new ImageRules { Fit = ImageFit.Cover } };

    // --- [CHOICE]

    private View.List Lister(Seq<OutlineRow<(T Item, Item<T> Face)>> rows, PhysicalAxis axis, Func<Seq<OutlineRow<(T Item, Item<T> Face)>>, OutlineRow<(T Item, Item<T> Face)>, View> element) {
        HashMap<Key, OutlineRow<(T Item, Item<T> Face)>> keyed = toHashMap(rows.Map(static row => (row.Key, row)));
        HashMap<Key, Seq<T>> chains = Chains(rows);
        View.List list = Chooser(rows.Map(static row => row.Key), chains).Listed(axis, key => element(rows, keyed[key]));
        return list with {
            Keys = Added.IsSome ? list.Keys.Add(s_added) : list.Keys,
            Element = key => key == s_added
                ? Added.Map(add => (View)new View.Layers(new View.Layers { Style = new(StyleRole.Add) }) {
                    Style = new(list.Rows),
                    Behavior = Behavior.None with { Part = new Part.Press(_ => add) },
                    Spoken = Accessible.Derived with { Role = AccessRole.Button },
                }).IfNone(() => new View.Layers())
                : list.Element(key),
            Behavior = list.Behavior with {
                Lift = Lifted.Map(lift => Lift.Of(moving => lift(moving.Choose(key => chains.Find(key))))),
                Drop = Dropped,
            },
        };
    }

    private View Sectioned(Seq<OutlineRow<(T Item, Item<T> Face)>> rows, Func<View.List, View.List> shaped,
        Func<Seq<OutlineRow<(T Item, Item<T> Face)>>, OutlineRow<(T Item, Item<T> Face)>, View> element)
        => (List: shaped(Lister(rows, PhysicalAxis.Vertical, element)), Sections: toSeq(rows.GroupAdjacent(row => Children.IsSome ? None : row.Item.Face.Section)).Strict()) switch {
            (var list, [] or [{ Key.IsNone: true }]) => list,
            (var list, var sections) => new View.Stack(list.Axis, sections.Map((section, index) => section.Key.Map(static name => (View)new View.Text(name) {
                Role = TypeRole.Label,
                Style = new(StyleRole.Header),
                Sizing = BoxSizing.Content with { Width = Sizing.Fill, Sticks = PhysicalAxis.Vertical },
                Spoken = Accessible.Derived with { Role = AccessRole.Heading },
            }).ToSeq().Add(list with {
                Keys = toSeq(section).Map(static row => row.Key) + (index == sections.Count - 1 ? list.Keys.Filter(static key => key == s_added) : []),
            })).Flatten()) {
                Gap = Gap.Group,
                Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            },
        };

    private Part.Choose Chooser(Seq<Key> keys, HashMap<Key, Seq<T>> chains)
        => new(keys, Chosen) {
            Order = Ordering,
            Ordered = Ordered,
            Removable = Removable,
            Lifted = Lifted.Map<Func<Seq<Key>, IO<Transfer>>>(lift => moving => IO.pure(lift(moving.Choose(key => chains.Find(key))))),
            Viewed = Viewed,
        };

    private Bound<Seq<Key>> Ordering
        => Form.Focused(Items, Items.Key, Items.Name, items => Some(items.Map(Identity)),
            (items, keys) => keys.Traverse(key => items.Find(item => Identity(item) == key).ToFin(Fault.Of(UIReason.Missing, key))).As()) with {
            Settable = Items.Settable && (Ordered || Removable),
        };

    private Fin<IO<Unit>> Reordered(Seq<Key> moving, Key target, Placement placement) {
        Seq<Key> rest = Current.Map(Identity).Filter(key => !moving.Exists(held => held == key)).Strict();
        return rest.Position(target)
            .Map(at => placement == Placement.After ? at + 1 : at)
            .Map(at => Ordering.Write(EditPhase.Commit, rest.Take(at) + moving + rest.Skip(at)))
            .ToFin(Fault.Of(UIReason.Missing, target));
    }

    // --- [ITEMS]

    private static HashMap<Key, Seq<T>> Chains(Seq<OutlineRow<(T Item, Item<T> Face)>> rows)
        => toHashMap(rows.Zip(rows.Scan(Seq<T>(), static (chain, row) => chain.Take(row.Depth).Add(row.Item.Item)).Tail, static (row, chain) => (row.Key, chain)));

    private Snapshot<T> Held(Seq<T> targets) => new(targets, (_, edit) => Written(targets.Map(Identity), edit)) { Format = Items.Format };

    private IO<Unit> Written(Seq<Key> keys, Edit<T> edit)
        => Items.Edited(new Edit<Seq<T>>(edit.Phase, items => items.Traverse(item => keys.Exists(key => key == Identity(item)) ? edit.Change(item) : FinSucc(item)).As()));

    private bool Opened(Key key) => Open.Bind(static open => open.Value).Map(open => open.Contains(key)).IfNone(() => Layout.Exists(layout => layout.Unfolded.Contains(Unfolding(key))));

    private Option<IO<Unit>> Toggling(Key key)
        => Open.Map(open => open.Settable ? Some(open.Write(EditPhase.Commit, open.Value.IfNone([]).SymmetricExcept([key]))) : None)
            .IfNone(() => Layout.Map(_ => Relaid(layout => layout with { Unfolded = layout.Unfolded.SymmetricExcept([Unfolding(key)]) })));

    private Key Unfolding(Key key) => Key.Map(key.Under).IfNone(key);

    // --- [ACTIONS]

    private Seq<Command<Unit>> Acting(Seq<Command<T>> actions, T item) {
        Snapshot<T> targets = Held(Chosen.Bind(static chosen => chosen.Value).Filter(chosen => chosen.Holds(Identity(item))).Map(chosen => Current.Filter(held => chosen.Holds(Identity(held)))).IfNone([item]));
        return actions
            .Bind(action => Strip<T>.Offering(action, targets).IfNone([action]).Choose(static row => row switch {
                Command<T> command => Some(command),
                Field<T> or Display<T> or Group<T> => None,
            }))
            .Map(command => (Command<Unit>)new Effect<Unit>(_ => Strip<T>.Ran(command, targets).Bind(run => run.ToFin(Fault.Of(UIReason.Missing, command.Key)))) {
                Name = command.Name,
                Help = command.Help,
                Icon = command.Icon,
                Keys = command.Keys,
                Emphasis = command.Emphasis,
            });
    }
}

public sealed record Board<T>(Seq<T> Items, Func<T, Item<T>> Face, Func<T, Key> Identity, Length Tile) : View.Component where T : notnull {
    public Func<T, CellSpan> Span { get; init; } = static _ => new(1, 1);
    public Factor Cell { get; init; } = Factor.Unit;
    public Option<Bound<Selection>> Chosen { get; init; }
    public Option<SessionLayout> Layout { get; init; }
    public Func<Func<SessionLayout, SessionLayout>, IO<Unit>> Relaid { get; init; } = static _ => IO.pure(unit);
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;

    public override View Drawn(Context context) {
        int columns = int.Max(1, (int)(context.Width / context.Theme[Tile]));
        return new Part.Choose(Items.Map(Identity), Chosen).Drawn(member => new View.Grid(new Tracks(toSeq(Enumerable.Repeat(Sizing.Fill, columns))), [Items.Map(item => member(Placed(item, columns), Identity(item)))]) {
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
        });
    }

    private View Placed(T item, int columns) {
        Item<T> face = Face(item);
        Key key = Identity(item);
        Snapshot<T> held = new([item], (_, _) => IO.fail<Unit>(Fault.Of(UIReason.Derived, key)));
        CellSpan wanted = Span(item);
        CellSpan span = new(int.Clamp(wanted.Columns, 1, columns), int.Max(1, wanted.Rows));
        return Elements<T>.Card(face, held, Elements<T>.Bodied(face, held, key, Layout, Relaid, Pictures), None, Pictures) with {
            Key = key,
            Sizing = BoxSizing.Content with { Width = Sizing.Fill, Span = span, Aspect = Factor.Validated(span.Columns * (float)Cell / span.Rows).ToOption() },
        };
    }

}

internal sealed record LivePicture(ItemPicture.Live Picture, Option<Fin<ImageSource>> Shown) : View.Component {
    public override View Drawn(Context context)
        => Shown.Match<View>(
            Some: static shown => shown.Match<View>(
                Succ: static source => new View.Layers(Well([]), new View.Image(source) { Rules = new ImageRules { Fit = ImageFit.Cover } }.Grown),
                Fail: static reason => Well([StyleState.Refused]) with { Behavior = Behavior.None with { Help = Some<View>(new View.Text(reason.Message) { Role = TypeRole.Note }) } }),
            None: static () => Well([StyleState.Busy]));

    private static View Well(HashSet<StyleState> states) => new View.Layers { Style = new(StyleRole.Well) { States = states } }.Grown;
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
