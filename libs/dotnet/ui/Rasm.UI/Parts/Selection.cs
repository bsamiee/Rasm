using NetTopologySuite.Algorithm.Locate;
using NetTopologySuite.Geometries;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Parts;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Selection {
    public static Selection Unselected { get; } = new Many([]);

    internal static Selection Of(Option<Bound<Selection>> bound) => bound.Bind(static held => held.Value).IfNone(Unselected);

    public Option<Key> Lead
        => this switch {
            One one => one.Chosen,
            Many many => many.Focus,
        };

    public sealed record One(Option<Key> Chosen) : Selection;

    public sealed record Many(HashSet<Key> Chosen) : Selection {
        public Option<Key> Anchor { get; init; }
        public Option<Key> Focus { get; init; }
    }

    public bool Holds(Key key)
        => this switch {
            One one => one.Chosen == Some(key),
            Many many => many.Chosen.Contains(key),
        };

    public Selection Pressed(Seq<Key> ordered, Key hit, KeyModifiers modifiers, bool clicked)
        => this switch {
            One => new One(Some(hit)),
            Many many => (modifiers.HasFlag(KeyModifiers.Primary), modifiers.HasFlag(KeyModifiers.Shift)) switch {
                (true, _) => new Many(many.Chosen.SymmetricExcept([hit])) { Anchor = Some(hit), Focus = Some(hit) },
                (_, true) => Spanned(ordered, many.Anchor, hit),
                _ when !clicked && many.Chosen.Contains(hit) => many with { Anchor = Some(hit), Focus = Some(hit) },
                _ => Only(hit),
            },
        };

    public Selection Navigated(Seq<Key> ordered, Key lead, bool extend)
        => this switch {
            One => new One(Some(lead)),
            Many many => extend ? Spanned(ordered, many.Anchor | many.Focus, lead) : Only(lead),
        };

    public Selection All(Seq<Key> ordered)
        => this switch {
            One one => one,
            Many many => many with { Chosen = toHashSet(ordered) },
        };

    public Selection Enclosed(Seq<Key> ordered, HashSet<Key> covered, KeyModifiers modifiers)
        => this switch {
            One => new One(ordered.Find(covered.Contains)),
            Many many => Enclosing(many, ordered.Filter(covered.Contains).Strict(), modifiers),
        };

    internal Selection Renamed(HashMap<Key, Option<Key>> renames)
        => this switch {
            One one => new One(one.Chosen.Bind(key => Renamed(renames, key))),
            Many many => new Many(toHashSet(toSeq(many.Chosen).Choose(key => Renamed(renames, key)))) { Anchor = many.Anchor.Bind(key => Renamed(renames, key)), Focus = many.Focus.Bind(key => Renamed(renames, key)) },
        };

    private static Many Enclosing(Many many, Seq<Key> enclosed, KeyModifiers modifiers)
        => new((modifiers.HasFlag(KeyModifiers.Primary), modifiers.HasFlag(KeyModifiers.Shift)) switch {
            (true, _) => many.Chosen.SymmetricExcept(enclosed),
            (_, true) => many.Chosen.Union(enclosed),
            _ => toHashSet(enclosed),
        }) {
            Anchor = enclosed.Head | many.Anchor,
            Focus = enclosed.Last | many.Focus,
        };

    private static Option<Key> Renamed(HashMap<Key, Option<Key>> renames, Key key) => renames.Find(key).IfNone(Some(key));

    private static Many Only(Key key) => new([key]) { Anchor = Some(key), Focus = Some(key) };

    private static Many Spanned(Seq<Key> ordered, Option<Key> anchor, Key target)
        => (from end in ordered.Position(target)
            let found = anchor.Bind(held => ordered.Position(held))
            let start = found.IfNone(end)
            select new Many(toHashSet(ordered.Skip(int.Min(start, end)).Take(int.Abs(start - end) + 1))) { Anchor = found.IsSome ? anchor : Some(target), Focus = Some(target) })
            .IfNone(() => Only(target));
}

[SmartEnum]
public sealed partial class Marquee {
    public static readonly Marquee Box = new(
        static (frame, press) => press.Enclosed(frame).Map(static region => (Figure)region),
        static (press, tiles) => Inside(tiles, new SKRect(press.From.X, press.From.Y, press.At.X, press.At.Y).Standardized.IntersectsWith));

    public static readonly Marquee Lasso = new(
        static (frame, press) => press.Trail.Choose(point => frame.At(new SKPoint(point.At.X, point.At.Y))) switch {
            [_, _, ..] traced => Some<Figure>(new Figure.Path(traced) { Closed = true }),
            _ => None,
        },
        static (press, tiles) => press.Trail is [var first, _, _, ..] trail
            ? Inside(tiles, Encircled(new IndexedPointInAreaLocator(GeometryFactory.Default.CreatePolygon([.. trail.Map(Located), Located(first)]))))
            : []);

    [UseDelegateFromConstructor]
    internal partial Option<Figure> Outlined(PlotFrame frame, Gesture.Press press);

    internal Selection Enclosed(Selection start, Seq<Key> ordered, Gesture.Press press, Seq<(Key Key, SKRect Frame)> tiles)
        => start.Enclosed(ordered, press.Dragged.IsNone ? [] : toHashSet(Covering(press, tiles)), press.Modifiers);

    [UseDelegateFromConstructor]
    private partial Seq<Key> Covering(Gesture.Press press, Seq<(Key Key, SKRect Frame)> tiles);

    private static Seq<Key> Inside(Seq<(Key Key, SKRect Frame)> tiles, Func<SKRect, bool> holds) => tiles.Filter(tile => holds(tile.Frame)).Map(static tile => tile.Key);

    private static Coordinate Located(StrokePoint point) => new SKPoint(point.At.X, point.At.Y).Coordinate;

    private static Func<SKRect, bool> Encircled(IndexedPointInAreaLocator lasso) => frame => lasso.Locate(new SKPoint(frame.MidX, frame.MidY).Coordinate) is Location.Interior;
}

public closed partial record Part {
    public sealed record Choose(Seq<Key> Keys, Option<Bound<Selection>> Selection) : Part {
        public Option<Bound<Seq<Key>>> Order { get; init; }
        public bool Ordered { get; init; } = true;
        public bool Removable { get; init; }
        public Option<Func<Seq<Key>, IO<Transfer>>> Lifted { get; init; }
        public Option<Func<Option<Key>, IO<Unit>>> Hovered { get; init; }
        public Option<Func<HashSet<Key>, IO<Unit>>> Viewed { get; init; }
        public HashSet<Key> Highlighted { get; init; }
        public Marquee Marquee { get; init; } = Marquee.Box;

        // --- [DRAWING]

        public View Drawn(Func<Func<View, Key, View>, View> content) => Owned(content((node, key) => Member(node, key, StyleRole.ListRow)));

        public View.List Listed(PhysicalAxis axis, Func<Key, View> element)
            => new(axis, Keys, key => Member(element(key), key, None)) {
                Behavior = Behavior.None with { Part = this },
                Spoken = Accessible.Derived with { Role = Composite },
            };

        private Selection Chosen => Parts.Selection.Of(Selection);

        private AccessRole Composite
            => Chosen switch {
                Parts.Selection.One => AccessRole.RadioGroup,
                Parts.Selection.Many => AccessRole.List,
            };

        private Option<Bound<Seq<Key>>> Reordering => Order.Filter(order => Ordered && order.Settable);

        private Option<Bound<Seq<Key>>> Removing => Order.Filter(order => Removable && order.Settable);

        private View Owned(View held) => held with { Behavior = held.Behavior with { Part = this }, Spoken = held.Spoken.Combine(Accessible.Derived with { Role = Composite }) };

        private View Member(View node, Key key, Option<StyleRole> row)
            => node with {
                Key = key,
                Style = node.Style with {
                    Role = node.Style.Role | row,
                    States = node.Style.States
                        + toHashSet(Seq((Holds: Chosen.Holds(key), Mark: StyleState.Chosen), (Holds: Highlighted.Contains(key), Mark: StyleState.Highlighted), (Holds: Keys.Position(key).IsNone, Mark: StyleState.Disabled))
                            .Filter(static mark => mark.Holds).Map(static mark => mark.Mark)),
                },
                Spoken = node.Spoken.Combine(Accessible.Derived with { Role = Composite.Owns.IfNone(AccessRole.Radio) }),
            };

        // --- [GESTURES]

        internal Option<Reply> Grasped(Gesture.Press press, HitTarget aim)
            => (Under(aim.Owner.Layout, aim.Hit).Filter(_ => Selection.IsSome || Reordering.IsSome || Lifted.IsSome).Map(hit => Picking(hit.Key, aim, Framed(aim)))
                || (Selection.IsSome && Chosen is Selection.Many ? Some(Enclosing(aim, Framed(aim))) : None))
                .Bind(tracking => tracking.Began(press));

        internal Option<Reply> Acted(Gesture.Perform perform, HitTarget aim)
            => perform.Act.SwitchPartially(
                (Choose: this, Aim: aim, perform.Modifiers),
                @default: static (held, act) => act.Toward.Bind(toward => held.Choose.Toward(held.Aim, toward, held.Modifiers)),
                press: Activated,
                confirm: Activated,
                showMenu: static held => held.Choose.Under(held.Aim.Owner.Layout, held.Aim.Hit)
                    .Bind(hit => held.Choose.Stepping(start => start.Holds(hit.Key) ? start : start.Pressed(held.Choose.Keys, hit.Key, KeyModifiers.None, clicked: true))),
                reset: static held => held.Choose.Selection.Bind(static bound => bound.Default).Bind(rest => held.Choose.Stepping(_ => rest)),
                delete: static held =>
                    from removing in held.Choose.Removing
                    from key in held.Choose.Under(held.Aim.Owner.Layout, held.Aim.Hit).Map(static hit => hit.Key) || held.Choose.Chosen.Lead
                    select new Reply([held.Choose.Removed(removing, held.Choose.Moving(held.Choose.Chosen, key))], None),
                selectAll: static held => held.Choose.Stepping(start => start.All(held.Choose.Keys)));

        internal Seq<IO<Unit>> Reported(Option<HoverState> before, HoverState after)
            => (from report in Hovered
                let hovered = Hovering(after)
                where before.Bind(Hovering) != hovered
                select report(hovered)).ToSeq()
            + (from report in Viewed
               where !before.Exists(held => ReferenceEquals(held.Tree, after.Tree))
               let seen = Seen(after)
               where before.Map(Seen) != Some(seen)
               select report(seen)).ToSeq();

        internal Option<Seq<Key>> Led(LayoutNode layout) => Chosen.Lead.Filter(Selectable).Bind(lead => Paths(layout, [lead]).Head);

        internal Seq<(Key Key, LayoutNode Layout)> Tiles(LayoutNode layout) => Tiled(layout, toHashSet(Keys));

        internal IO<Unit> Removed(Bound<Seq<Key>> order, Seq<Key> removed)
            => order.Write(EditPhase.Commit, order.Value.IfNone(Keys).Filter(key => !removed.Exists(gone => gone == key)));

        private (Selection Value, Seq<Key> Order, Option<Figure> Outline) Origin => (Chosen, Keys, None);

        private Tracking<(Selection Value, Seq<Key> Order, Option<Figure> Outline)> Tracking(CursorShape cursor)
            => new(Origin,
                Selection.Map(bound => Receiver<(Selection Value, Seq<Key> Order, Option<Figure> Outline)>.Of(static held => held.Value, bound.Edited, Origin)).ToSeq()
                + Reordering.Map(order => Receiver<(Selection Value, Seq<Key> Order, Option<Figure> Outline)>.Of(static held => held.Order, order.Edited, Origin)).ToSeq(),
                cursor) {
                Preview = static held => held.Outline,
            };

        private Tracking<(Selection Value, Seq<Key> Order, Option<Figure> Outline)> Picking(Key hit, HitTarget aim, Seq<(Key Key, SKRect Frame)> tiles)
            => Tracking(Reordering.IsSome ? CursorShape.Grab : CursorShape.Default) with {
                Step = (start, next) => next is Gesture.Press moved
                    ? Some(Reordered(start with { Value = start.Value.Pressed(Keys, hit, moved.Modifiers, moved.Clicked) }, moved, hit, aim, tiles))
                    : None,
                Lifted = state => Lifted.Map(lift => lift(Moving(state.Value, hit))),
            };

        private (Selection Value, Seq<Key> Order, Option<Figure> Outline) Reordered((Selection Value, Seq<Key> Order, Option<Figure> Outline) picked, Gesture.Press moved, Key hit, HitTarget aim, Seq<(Key Key, SKRect Frame)> tiles)
            => picked with {
                Order = Reordering.IsSome && moved.Dragged.IsSome && (Lifted.IsNone || aim.Owner.Bounds.Contains(moved.At))
                    ? tiles.Find(tile => tile.Frame.Contains(moved.At)).Bind(tile => Placed(Moving(picked.Value, hit), tile.Key)).IfNone(Keys)
                    : Keys,
            };

        private Tracking<(Selection Value, Seq<Key> Order, Option<Figure> Outline)> Enclosing(HitTarget aim, Seq<(Key Key, SKRect Frame)> tiles)
            => Tracking(CursorShape.Default) with {
                Step = (start, gesture) => gesture is Gesture.Press press
                    ? Some(start with {
                        Value = Marquee.Enclosed(start.Value, Keys, press, tiles),
                        Outline = aim.Frame.Bind(frame => Marquee.Outlined(frame, press)),
                    })
                    : None,
            };

        private Option<Reply> Stepping(Func<Selection, Selection> next)
            => Selection.Bind(_ => Tracking(CursorShape.Default).Stepped(start => Some(start with { Value = next(start.Value) })));

        private Option<Reply> Toward(HitTarget aim, Bearing toward, KeyModifiers modifiers)
            => toward.Granularity.Switch(
                    (Choose: this, Tiles: Framed(aim), Toward: toward),
                    step: static held => held.Choose.Chosen.Lead.Match(
                        Some: lead => held.Tiles.Find(tile => tile.Key == lead).Bind(origin => FocusOrder.Toward(origin.Frame, held.Tiles.Filter(tile => tile.Key != lead), held.Toward)),
                        None: () => held.Choose.Keys.Head),
                    page: static _ => Option<Key>.None,
                    end: static held => held.Toward.Sign < 0 ? held.Choose.Keys.Head : held.Choose.Keys.Last)
                .Bind(key => Stepping(start => start.Navigated(Keys, key, modifiers.HasFlag(KeyModifiers.Shift))));

        private static Option<Reply> Activated((Choose Choose, HitTarget Aim, KeyModifiers Modifiers) held)
            => held.Choose.Under(held.Aim.Owner.Layout, held.Aim.Hit).Bind(hit => held.Choose.Stepping(start => start.Pressed(held.Choose.Keys, hit.Key, held.Modifiers, clicked: true)));

        // --- [READS]

        private Option<(Key Key, LayoutNode Layout)> Under(LayoutNode layout, Seq<Key> over)
            => over.At(layout.Path.Count).Bind(segment => layout.Children.Find(held => held.Path.Last == Some(segment)))
                .Bind(child => child.View.Key.Filter(Selectable).Map(key => (Key: key, Layout: child)) || Under(child, over));

        private bool Selectable(Key key) => Keys.Position(key).IsSome;

        private static Seq<(Key Key, LayoutNode Layout)> Tiled(LayoutNode layout, HashSet<Key> members)
            => layout.Children.Bind(child => child.View.Key.Filter(members.Contains).Match(Some: key => Seq((key, child)), None: () => Tiled(child, members)));

        private Seq<Seq<Key>> Paths(LayoutNode layout, Seq<Key> keys)
            => layout.View is View.List ? keys.Map(layout.Path.Add) : keys.Choose(toHashMap(Tiles(layout).Map(static tile => (tile.Key, tile.Layout.Path))).Find);

        private Seq<(Key Key, SKRect Frame)> Framed(HitTarget aim) => Tiles(aim.Owner.Layout).Choose(tile => aim.Tree.Frame(tile.Layout.Path).Map(frame => (tile.Key, frame)));

        private Seq<Key> Moving(Selection chosen, Key key) => chosen.Holds(key) ? Keys.Filter(chosen.Holds) : [key];

        private Option<Seq<Key>> Placed(Seq<Key> moving, Key target)
            => from place in Keys.Position(target)
               from first in moving.Head.Bind(key => Keys.Position(key))
               let rest = Keys.Filter(key => !moving.Exists(held => held == key)).Strict()
               from slot in rest.Position(target)
               let index = place > first ? slot + 1 : slot
               select rest.Take(index) + moving + rest.Skip(index);

        private Option<Key> Hovering(HoverState sight)
            => sight.Hover.Filter(path => path.StartsWith(sight.Layout.Path)).Choose(path => Under(sight.Layout, path)).Head.Map(static tile => tile.Key);

        private HashSet<Key> Seen(HoverState sight)
            => toHashSet(Tiles(sight.Layout).Filter(tile => sight.Tree.Bounds(tile.Layout.Path).Exists(static bounds => !bounds.IsEmpty)).Map(static tile => tile.Key));
    }
}
