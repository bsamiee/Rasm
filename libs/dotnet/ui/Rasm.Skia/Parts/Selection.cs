using NetTopologySuite.Algorithm.Locate;
using NetTopologySuite.Geometries;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Parts;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Selection {
    public static Selection Unselected { get; } = new Many([]);

    internal static Selection Of(Option<Bound<Selection>> bound) => bound.Bind(static held => held.Value).IfNone(Unselected);

    internal Seq<Key> Ordered
        => this switch {
            One one => one.Chosen.ToSeq(),
            Many many => many.Chosen,
        };

    public Option<Key> Lead
        => this switch {
            One one => one.Chosen,
            Many many => many.Focus || many.Chosen.Last,
        };

    public sealed record One(Option<Key> Chosen) : Selection;

    public sealed record Many(Seq<Key> Chosen) : Selection {
        public Option<Key> Anchor { get; init; }
        public Option<Key> Focus { get; init; }
    }

    public bool Holds(Key key)
        => this switch {
            One one => one.Chosen == Some(key),
            Many many => many.Chosen.Exists(held => held == key),
        };

    public Selection Pressed(Seq<Key> ordered, Key hit, KeyModifiers modifiers, bool clicked)
        => this switch {
            One => new One(hit),
            Many many when modifiers.HasFlag(KeyModifiers.Primary) => Included(many, [hit], modifiers),
            Many many when modifiers.HasFlag(KeyModifiers.Shift) => Spanned(many, ordered, hit),
            Many many when !clicked && many.Holds(hit) => many with { Focus = hit },
            Many => Only(hit),
        };

    public Selection Navigated(Seq<Key> ordered, Key lead, bool extend)
        => this switch {
            One => new One(lead),
            Many many => extend ? Spanned(many, ordered, lead) : Only(lead),
        };

    public Selection All(Seq<Key> ordered)
        => this switch {
            One one => one,
            Many many => new Many(toSeq(many.Chosen.Intersect(ordered).Union(ordered))) {
                Anchor = many.Anchor.Filter(key => ordered.Exists(held => held == key)),
                Focus = many.Focus.Filter(key => ordered.Exists(held => held == key)),
            },
        };

    public Selection Enclosed(Seq<Key> ordered, HashSet<Key> covered, KeyModifiers modifiers)
        => this switch {
            One => new One(ordered.Find(covered.Contains)),
            Many many => Included(many, ordered.Filter(covered.Contains).Strict(), modifiers),
        };

    internal Selection Renamed(HashMap<Key, Option<Key>> renames) {
        Option<Key> RenamedKey(Key key) => renames.Find(key).IfNone(Some(key));
        return renames.IsEmpty ? this : this switch {
            One one => new One(one.Chosen.Bind(RenamedKey)),
            Many many => new Many(many.Chosen.Choose(RenamedKey).Distinct()) {
                Anchor = many.Anchor.Bind(RenamedKey),
                Focus = many.Focus.Bind(RenamedKey),
            },
        };
    }

    private static Many Spanned(Many many, Seq<Key> ordered, Key target)
        => (from end in ordered.Position(target)
            let start = (many.Anchor || many.Lead).Bind(key => ordered.Position(key)).IfNone(end)
            select new Many(ordered.Skip(int.Min(start, end)).Take(int.Abs(start - end) + 1)) {
                Anchor = ordered.At(start),
                Focus = target,
            }).IfNone(() => Only(target));

    private static Many Included(Many many, Seq<Key> keys, KeyModifiers modifiers) {
        HashSet<Key> existing = toHashSet(many.Chosen);
        HashSet<Key> incoming = toHashSet(keys);
        Seq<Key> next = modifiers switch {
            _ when modifiers.HasFlag(KeyModifiers.Primary) => many.Chosen.Filter(key => !incoming.Contains(key)) + keys.Filter(key => !existing.Contains(key)),
            _ when modifiers.HasFlag(KeyModifiers.Shift) => many.Chosen + keys.Filter(key => !existing.Contains(key)),
            _ => keys,
        };
        return new Many(next) {
            Anchor = (keys.Head || many.Anchor).Filter(key => next.Exists(held => held == key)) || next.Head,
            Focus = (keys.Last || many.Focus).Filter(key => next.Exists(held => held == key)),
        };
    }

    private static Many Only(Key key) => new([key]) { Anchor = key, Focus = key };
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
        static (press, tiles) => press.Trail switch {
            [var first, _, _, ..] trail when new IndexedPointInAreaLocator(GeometryFactory.Default.CreatePolygon([.. trail.Map(Located), Located(first)])) is var lasso
                => Inside(tiles, frame => lasso.Locate(new Coordinate(frame.MidX, frame.MidY)) is Location.Interior),
            _ => [],
        });

    [UseDelegateFromConstructor]
    internal partial Option<Figure> Outlined(PlotFrame frame, Gesture.Press press);

    internal Selection Enclosed(Selection start, Seq<Key> ordered, Gesture.Press press, Seq<(Key Key, SKRect Frame)> tiles)
        => start.Enclosed(ordered, press.Dragged.IsNone ? [] : toHashSet(Covering(press, tiles)), press.Modifiers);

    [UseDelegateFromConstructor]
    private partial Seq<Key> Covering(Gesture.Press press, Seq<(Key Key, SKRect Frame)> tiles);

    private static Seq<Key> Inside(Seq<(Key Key, SKRect Frame)> tiles, Func<SKRect, bool> holds) => tiles.Filter(tile => holds(tile.Frame)).Map(static tile => tile.Key);

    private static Coordinate Located(StrokePoint point) => new(point.At.X, point.At.Y);
}

public closed partial record Part {
    public sealed record Choose(Seq<Key> Keys, Option<Bound<Selection>> Chosen = default) : Part {
        public Option<Func<Key, IO<Unit>>> Activated { get; init; }
        public HashSet<Key> Pinned { get; init; }
        internal bool Reveal { get; init; } = true;
        internal bool Toggles { get; init; }
        public Option<Bound<Seq<Key>>> Order { get; init; }
        public bool Ordered { get; init; } = true;
        public bool Removable { get; init; }
        public Option<Func<Seq<Key>, IO<Transfer>>> Lifted { get; init; }
        public Option<Func<Option<Key>, IO<Unit>>> Hovered { get; init; }
        public Option<Func<HashSet<Key>, IO<Unit>>> Viewed { get; init; }
        public HashSet<Key> Highlighted { get; init; }
        public Marquee Marquee { get; init; } = Marquee.Box;

        // --- [DRAWING]

        public View Drawn(Func<Func<View, Key, View>, View> content) {
            View held = content(Members(StyleRole.ListRow));
            return held with { Behavior = held.Behavior with { Part = this }, Spoken = held.Spoken.Combine(Accessible.Derived with { Role = Composite }) };
        }

        public View.List Listed(PhysicalAxis axis, Func<Key, View> element) {
            Func<View, Key, View> member = Members(None);
            return new View.List(axis, Keys, key => member(element(key), key)) {
                Behavior = Behavior.None with { Part = this },
                Spoken = Accessible.Derived with { Role = Composite },
            };
        }

        private Selection Current => Selection.Of(Chosen);

        private Option<Bound<Selection>> Binding => Chosen.Filter(static bound => bound.Settable);

        private AccessRole Composite
            => Current switch {
                Selection.One => AccessRole.RadioGroup,
                Selection.Many => AccessRole.List,
            };

        private Option<Bound<Seq<Key>>> Reordering => Order.Filter(order => Ordered && order.Settable);

        private Option<Bound<Seq<Key>>> Removing => Order.Filter(order => Removable && order.Settable);

        private Func<View, Key, View> Members(Option<StyleRole> row) {
            HashSet<Key> selected = toHashSet(Current.Ordered);
            HashSet<Key> enabled = toHashSet(Keys);
            AccessRole role = Composite.Owns.IfNone(AccessRole.Radio);
            return (node, key) => node with {
                Key = key,
                Style = node.Style with {
                    Role = node.Style.Role | row,
                    States = node.Style.States
                        .Union(selected.Contains(key) ? [StyleState.Chosen] : [])
                        .Union(Highlighted.Contains(key) ? [StyleState.Highlighted] : [])
                        .Union(enabled.Contains(key) ? [] : [StyleState.Disabled]),
                },
                Spoken = node.Spoken.Combine(Accessible.Derived with { Role = role }),
            };
        }

        // --- [GESTURES]

        private bool CanPick => Binding.IsSome || Reordering.IsSome || Lifted.IsSome;

        private bool CanEnclose => !Toggles && Binding.IsSome && Current is Selection.Many;

        private CursorShape PickCursor(Key key) => Reordering.IsSome && !Pinned.Contains(key) ? CursorShape.Grab : CursorShape.Default;

        internal Option<CursorShape> HoverCursor(HitTarget aim)
            => Under(aim.Owner.Layout, aim.Hit).Match(
                Some: hit => CanPick || Activated.IsSome ? Some(PickCursor(hit.Key)) : None,
                None: () => CanEnclose ? Some(CursorShape.Default) : None);

        internal Option<Reply> Grasped(Gesture.Press press, HitTarget aim)
            => Under(aim.Owner.Layout, aim.Hit).Match(
                Some: hit => CanPick
                    ? Picking(hit.Key, aim, Framed(aim)).Began(press)
                    : Activated.Map(run => new Press(_ => run(hit.Key)).Holding(aim.Tree.Bounds(hit.Layout.Path).IfNone(aim.Owner.Bounds))),
                None: () => CanEnclose ? Enclosing(aim, Framed(aim)).Began(press) : None);

        internal Option<Reply> Acted(Gesture.Perform perform, HitTarget aim)
            => perform.Act.SwitchPartially(
                (Choose: this, Aim: aim, perform.Modifiers),
                @default: static (held, act) => act.Toward.Bind(toward => held.Choose.Toward(held.Aim, toward, held.Modifiers)),
                press: Picked,
                confirm: static held => held.Choose.Activated.Bind(run => held.Choose.Under(held.Aim.Owner.Layout, held.Aim.Hit).Map(static tile => tile.Key)
                    .Map(key => new Reply([run(key)], None))) || Picked(held),
                showMenu: static held =>
                    from hit in held.Choose.Under(held.Aim.Owner.Layout, held.Aim.Hit)
                    where !held.Choose.Toggles
                    from reply in held.Choose.Stepping(start => start.Holds(hit.Key) ? start : start.Pressed(held.Choose.Keys, hit.Key, KeyModifiers.None, clicked: true))
                    select reply,
                reset: static held => held.Choose.Binding.Bind(static bound => bound.Default).Bind(rest => held.Choose.Stepping(_ => rest)),
                delete: static held =>
                    from removing in held.Choose.Removing
                    from key in held.Choose.Under(held.Aim.Owner.Layout, held.Aim.Hit).Map(static hit => hit.Key) || held.Choose.Current.Lead
                    select new Reply([held.Choose.Removed(removing, held.Choose.Moving(held.Choose.Current, key))], None),
                copy: static held =>
                    from lift in held.Choose.Lifted
                    let keys = held.Choose.Current.Ordered.IsEmpty
                        ? held.Choose.Under(held.Aim.Owner.Layout, held.Aim.Hit).Map(static hit => Seq(hit.Key)).IfNone([])
                        : held.Choose.Keys.Filter(held.Choose.Current.Holds)
                    where !keys.IsEmpty
                    select new Reply([], Some(new Track(static _ => new Reply([], None), static _ => [], static () => []) {
                        Lifted = Some(lift(keys)),
                    })),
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

        internal Option<Seq<Key>> Led(LayoutNode layout)
            => Current.Lead.Filter(key => Reveal && Selectable(key)).Bind(lead =>
                Tiles(layout).Find(tile => tile.Key == lead).Map(static tile => tile.Layout.Path)
                || layout.Preorder.Find(node => node.View is View.List list && list.Keys.Exists(lead.Equals)
                    && (node.Path == layout.Path || node.View.Behavior.Part.IsNone)).Map(node => node.Path.Add(lead)));

        internal Seq<(Key Key, LayoutNode Layout)> Tiles(LayoutNode layout) => Tiled(layout, toHashSet(Keys));

        private IO<Unit> Removed(Bound<Seq<Key>> order, Seq<Key> removed) {
            HashSet<Key> deleting = toHashSet(removed).Except(Pinned);
            return deleting.IsEmpty
                ? IO.fail<Unit>(Fault.Of(SkiaReason.Derived, removed))
                : order.Write(EditPhase.Commit, order.Value.IfNone(Keys).Filter(key => !deleting.Contains(key)));
        }

        private (Selection Value, Seq<Key> Order, Option<Figure> Outline) Origin => (Current, Order.Bind(static order => order.Value).IfNone(Keys), None);

        private Tracking<(Selection Value, Seq<Key> Order, Option<Figure> Outline)> Tracking(CursorShape cursor)
            => new(Origin,
                Binding.Map(static bound => Tracking<(Selection Value, Seq<Key> Order, Option<Figure> Outline)>.Observe(static held => held.Value, bound.Write)).ToSeq()
                + Reordering.Map(static order => Tracking<(Selection Value, Seq<Key> Order, Option<Figure> Outline)>.Observe(static held => held.Order, order.Write)).ToSeq(),
                cursor) {
                Preview = static held => held.Outline,
            };

        private Tracking<(Selection Value, Seq<Key> Order, Option<Figure> Outline)> Picking(Key hit, HitTarget aim, Seq<(Key Key, SKRect Frame)> tiles)
            => Tracking(PickCursor(hit)) with {
                Step = (start, next) => next is Gesture.Press moved
                    ? Some(Reordered(start with { Value = Selected(start.Value, hit, moved.Modifiers, moved.Clicked) }, moved, hit, aim, tiles))
                    : None,
                Lifted = state => Lifted.Map(lift => lift(Moving(state.Value, hit))),
            };

        private (Selection Value, Seq<Key> Order, Option<Figure> Outline) Reordered((Selection Value, Seq<Key> Order,
            Option<Figure> Outline) picked, Gesture.Press moved, Key hit, HitTarget aim, Seq<(Key Key, SKRect Frame)> tiles)
            => picked with {
                Order = Reordering.IsSome && !Pinned.Contains(hit) && moved.Dragged.IsSome && (Lifted.IsNone || aim.Owner.Bounds.Contains(moved.At))
                    ? tiles.Find(tile => tile.Frame.Contains(moved.At)).Bind(tile => Placed(Moving(picked.Value, hit), tile.Key)).IfNone(picked.Order)
                    : picked.Order,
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

        private Option<Reply> Stepping(Func<Selection, Selection> next) => Binding.Bind(_ => Tracking(CursorShape.Default).Stepped(start => Some(start with { Value = next(start.Value) })));

        private Option<Reply> Toward(HitTarget aim, Bearing toward, KeyModifiers modifiers)
            => Toggles ? None : toward.Granularity.Switch(
                    (Choose: this, Aim: aim, Tiles: Framed(aim), Toward: toward),
                    step: static held => held.Choose.Current.Lead.Match(
                        Some: lead => held.Tiles.Find(tile => tile.Key == lead)
                            .Bind(origin => FocusOrder.Toward(origin.Frame, held.Tiles.Filter(tile => tile.Key != lead), held.Toward))
                            || held.Choose.SteppedIndex(lead, held.Toward.Sign),
                        None: () => held.Toward.Sign < 0 ? held.Choose.Keys.Last : held.Choose.Keys.Head),
                    page: static held => held.Choose.Current.Lead.Match(
                        Some: lead => held.Choose.SteppedIndex(lead, held.Toward.Sign * int.Max(1, held.Tiles.Count)),
                        None: () => held.Toward.Sign < 0 ? held.Choose.Keys.Last : held.Choose.Keys.Head),
                    end: static held => held.Toward.Sign < 0 ? held.Choose.Keys.Head : held.Choose.Keys.Last)
                .Bind(key => Stepping(start => start.Navigated(Keys, key, modifiers.HasFlag(KeyModifiers.Shift))));

        private Option<Key> SteppedIndex(Key lead, int delta)
            => Keys.Position(lead).Bind(index => Keys.At(int.Clamp(index + delta, 0, Keys.Count - 1))).Filter(next => next != lead);

        private static Option<Reply> Picked((Choose Choose, HitTarget Aim, KeyModifiers Modifiers) held)
            => held.Choose.Under(held.Aim.Owner.Layout, held.Aim.Hit).Bind(hit => held.Choose.Binding.IsNone
                ? held.Choose.Activated.Map(run => new Reply([run(hit.Key)], None))
                : held.Choose.Stepping(start => held.Choose.Selected(start, hit.Key, held.Modifiers, clicked: true)));

        private Selection Selected(Selection start, Key hit, KeyModifiers modifiers, bool clicked)
            => Toggles && start is Selection.Many
                ? clicked ? start.Pressed(Keys, hit, modifiers | KeyModifiers.Primary, clicked: true) : start
                : start.Pressed(Keys, hit, modifiers, clicked);

        // --- [READS]

        private Option<(Key Key, LayoutNode Layout)> Under(LayoutNode layout, Seq<Key> over)
            => over.At(layout.Path.Count).Bind(segment => layout.Children.Find(held => held.Path.Last == Some(segment)))
                .Bind(child => child.View.Key.Filter(Selectable).Map(key => (Key: key, Layout: child)) || Under(child, over));

        private bool Selectable(Key key) => Keys.Position(key).IsSome;

        private static Seq<(Key Key, LayoutNode Layout)> Tiled(LayoutNode layout, HashSet<Key> members)
            => layout.Children.Bind(child => child.View.Key.Filter(members.Contains).Match(Some: key => Seq((key, child)), None: () => Tiled(child, members)));

        private Seq<(Key Key, SKRect Frame)> Framed(HitTarget aim) => Tiles(aim.Owner.Layout).Choose(tile => aim.Tree.Frame(tile.Layout.Path).Map(frame => (tile.Key, frame)));

        private Seq<Key> Moving(Selection chosen, Key key) => !Toggles && chosen.Holds(key) ? Keys.Filter(chosen.Holds) : [key];

        private Option<Seq<Key>> Placed(Seq<Key> moving, Key target)
            => from place in Keys.Position(target)
               where !Pinned.Contains(target)
               let lifted = toHashSet(moving).Except(Pinned)
               from first in moving.Find(lifted.Contains).Bind(key => Keys.Position(key))
               let order = Origin.Order
               let movable = toHashSet(Keys).Except(Pinned)
               let free = order.Filter(movable.Contains).Strict()
               let rest = free.Filter(key => !lifted.Contains(key)).Strict()
               from slot in rest.Position(target)
               let index = place > first ? slot + 1 : slot
               let moved = rest.Take(index) + free.Filter(lifted.Contains) + rest.Skip(index)
               let placed = toHashMap(free.Zip(moved))
               select order.Map(key => placed.Find(key).IfNone(key));

        private Option<Key> Hovering(HoverState sight) => sight.Hover.Filter(path => path.StartsWith(sight.Layout.Path)).Choose(path => Under(sight.Layout, path)).Head.Map(static tile => tile.Key);

        private HashSet<Key> Seen(HoverState sight)
            => toHashSet(Tiles(sight.Layout).Filter(tile => sight.Tree.Bounds(tile.Layout.Path).Exists(static bounds => !bounds.IsEmpty)).Map(static tile => tile.Key));
    }
}
