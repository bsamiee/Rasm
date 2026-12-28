using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Interactions;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class SelectionChange {
    public static readonly SelectionChange Replace = new(static (_, keys) => keys);
    public static readonly SelectionChange Include = new(static (held, keys) => held + Without(keys, held));
    public static readonly SelectionChange Exclude = new(Without);
    public static readonly SelectionChange Toggle = new(static (held, keys) => Without(held, keys) + Without(keys, held));

    internal static SelectionChange Of(KeyModifiers modifiers)
        => modifiers.HasFlag(KeyModifiers.Primary) ? Toggle : modifiers.HasFlag(KeyModifiers.Shift) ? Include : Replace;

    [UseDelegateFromConstructor]
    internal partial Seq<Key> Applied(Seq<Key> held, Seq<Key> keys);

    private static Seq<Key> Without(Seq<Key> keys, Seq<Key> removed) {
        HashSet<Key> gone = toHashSet(removed);
        return keys.Filter(key => !gone.Contains(key));
    }
}

public closed record Selection {
    public sealed record One(Option<Key> Chosen) : Selection;

    public sealed record Many(Seq<Key> Chosen) : Selection {
        public Option<Key> Anchor { get; init; }
        public Option<Key> Focus { get; init; }
    }

    public static Selection Unselected { get; } = new Many([]);

    public Seq<Key> Ordered
        => this switch {
            One one => one.Chosen.ToSeq(),
            Many many => many.Chosen,
        };

    public Option<Key> Lead
        => this switch {
            One one => one.Chosen,
            Many many => many.Focus || many.Chosen.Last,
        };

    public static Selection Of(Option<Bound<Selection>> bound) => bound.Bind(static held => held.Value).IfNone(Unselected);

    public bool Holds(Key key)
        => this switch {
            One one => one.Chosen == Some(key),
            Many many => many.Chosen.Exists(held => held == key),
        };

    public Selection Changed(SelectionChange change, params Seq<Key> keys) {
        Seq<Key> next = change.Applied(Ordered, keys).Strict();
        HashSet<Key> kept = toHashSet(next);
        return this switch {
            One { Chosen.IsSome: true } one when change == SelectionChange.Include => one,
            One => new One(next.Last),
            Many many => new Many(next) {
                Anchor = keys.Head.Filter(kept.Contains) || many.Anchor.Filter(kept.Contains) || next.Head,
                Focus = keys.Last.Filter(kept.Contains) || many.Focus.Filter(kept.Contains),
            },
        };
    }

    public Selection Pressed(Seq<Key> ordered, Key hit, KeyModifiers modifiers, bool clicked)
        => this switch {
            One => new One(hit),
            Many when modifiers.HasFlag(KeyModifiers.Primary) => Changed(SelectionChange.Toggle, hit),
            Many many when modifiers.HasFlag(KeyModifiers.Shift) => Spanned(many, ordered, hit),
            Many many when !clicked && many.Holds(hit) => many with { Focus = hit },
            Many => Only(hit),
        };

    public Selection Navigated(Seq<Key> ordered, Key lead, bool extend)
        => this switch {
            One => new One(lead),
            Many many => extend ? Spanned(many, ordered, lead) : Only(lead),
        };

    public Selection All(Seq<Key> ordered) {
        HashSet<Key> present = this is Many ? toHashSet(ordered) : [];
        return this switch {
            One one => one,
            Many many => new Many(toSeq(many.Chosen.Filter(present.Contains).Union(ordered))) {
                Anchor = many.Anchor.Filter(present.Contains),
                Focus = many.Focus.Filter(present.Contains),
            },
        };
    }

    public Selection Enclosed(Seq<Key> ordered, HashSet<Key> covered, KeyModifiers modifiers)
        => this switch {
            One => new One(ordered.Find(covered.Contains)),
            Many => Changed(SelectionChange.Of(modifiers), ordered.Filter(covered.Contains).Strict()),
        };

    internal Selection Renamed(HashMap<Key, Option<Key>> renames) {
        Option<Key> RenamedKey(Key key) => renames.Find(key).IfNone(Some(key));
        return renames.IsEmpty ? this : this switch {
            One one => new One(one.Chosen.Bind(RenamedKey)),
            Many many => new Many(many.Chosen.Choose(RenamedKey).Distinct().Strict()) {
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

    private static Many Only(Key key) => new([key]) { Anchor = key, Focus = key };
}

[SmartEnum]
public sealed partial class Marquee {
    public static readonly Marquee Box = new(
        static (frame, press, tiles) => (
            Inside(tiles, new SKRect(press.From.X, press.From.Y, press.At.X, press.At.Y).Standardized.IntersectsWithInclusive),
            frame.Bind(press.Enclosed).Map(static region => (Figure)region)));

    public static readonly Marquee Lasso = new(static (frame, press, tiles) => {
        Seq<Vector2> points = press.Trail.Map(static point => point.At).Filter(Figure.Placeable).Strict();
        return (points.Count >= 3 && !tiles.IsEmpty ? EnclosedByLasso(points, tiles) : [],
            points.Count >= 2 ? frame.Bind(held => held.Valued(new Figure.Path(points) { Closed = true })).Map(static path => (Figure)path) : None);
    });

    internal (Selection Selection, Option<Figure> Outline) Enclosed(Selection start, Seq<Key> ordered, Gesture.Press press, Seq<(Key Key, SKRect Frame)> tiles, Option<PlotFrame> frame) {
        (Seq<Key> covered, Option<Figure> outline) = press.Dragged.IsNone ? ([], None) : Covering(frame, press, tiles);
        return (start.Enclosed(ordered, toHashSet(covered), press.Convention.Normalize(press.Modifiers)), outline);
    }

    [UseDelegateFromConstructor]
    private partial (Seq<Key> Covered, Option<Figure> Outline) Covering(Option<PlotFrame> frame, Gesture.Press press, Seq<(Key Key, SKRect Frame)> tiles);

    private static Seq<Key> Inside(Seq<(Key Key, SKRect Frame)> tiles, Func<SKRect, bool> holds) => tiles.Filter(tile => holds(tile.Frame)).Map(static tile => tile.Key);

    private static Seq<Key> EnclosedByLasso(Seq<Vector2> vertices, Seq<(Key Key, SKRect Frame)> tiles) {
        using SKPathBuilder builder = new();
        builder.AddPoly(MemoryMarshal.Cast<Vector2, SKPoint>(vertices.AsSpan()), close: true);
        using SKPath path = builder.Detach();
        SKRect bounds = path.Bounds;
        return Inside(tiles, frame => bounds.Contains(frame.MidX, frame.MidY) && path.Contains(frame.MidX, frame.MidY)).Strict();
    }
}

public closed partial record Interaction {
    public sealed record Choose(Seq<Key> Keys, Option<Bound<Selection>> Chosen = default) : Interaction {
        private readonly record struct Pick(Selection Value, Seq<Key> Order, Option<Figure> Outline = default);

        public Option<Func<Key, IO<Unit>>> Activated { get; init; }
        public Option<Key> Anchor { get; init; }
        public HashSet<Key> Pinned { get; init; }
        public Func<Key, Key> Entry { get; init; } = static key => key;
        internal bool Reveal { get; init; } = true;
        public bool Toggles { get; init; }
        public bool Picks { get => field || (Activated.IsSome && Binding.IsNone); init; }
        public Option<Bound<Seq<Key>>> Order { get; init; }
        public bool Ordered { get; init; } = true;
        public bool Removable { get; init; }
        public Option<Func<Seq<Key>, IO<DataTransfer>>> Lifted { get; init; }
        public Option<Func<Option<Key>, IO<Unit>>> Hovered { get; init; }
        public Option<Func<HashSet<Key>, IO<Unit>>> Viewed { get; init; }
        public HashSet<Key> Highlighted { get; init; }
        public Marquee Marquee { get; init; } = Marquee.Box;

        private Selection Current => Selection.Of(Chosen);

        private Option<Bound<Selection>> Binding => Chosen.Filter(static bound => bound.Settable);

        private Option<Bound<Seq<Key>>> Reordering => Order.Filter(order => Ordered && order.Settable);

        private Option<Bound<Seq<Key>>> Removing => Order.Filter(order => Removable && order.Settable);

        // --- [DRAWING]

        public View Drawn(Func<Func<View, Key, View>, View> content) {
            View held = content(Members(StyleRole.ListRow));
            return held with { Behavior = held.Behavior with { Interaction = this }, Spoken = held.Spoken.Combine(Accessible.Derived with { Role = Composite }) };
        }

        public View.List Listed(PhysicalAxis axis, Func<Key, View> element) {
            Func<View, Key, View> member = Members(None);
            return new View.List(axis, Keys, key => member(element(key), key)) {
                Behavior = Behavior.None with { Interaction = this },
                Spoken = Accessible.Derived with { Role = Composite },
            };
        }

        private AccessRole Composite
            => Current switch {
                Selection.One => AccessRole.RadioGroup,
                Selection.Many => AccessRole.List,
            };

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
                    ? Picking(hit.Key, press.Convention.Normalize(press.Modifiers), aim, Framed(aim)).Began(press)
                    : Activated.Map(run => new Press(_ => run(hit.Key)).Holding(aim.Tree.Bounds(hit.Layout.Path).IfNone(aim.Owner.Bounds))),
                None: () => CanEnclose ? Enclosing(aim, Framed(aim)).Began(press) : None);

        internal Option<Reply> Acted(Gesture.Perform perform, HitTarget aim)
            => perform.Action.SwitchPartially(
                (Choose: this, Aim: aim, Gesture: perform),
                @default: static (held, act) => act.Toward.Bind(toward => held.Choose.Toward(held.Aim, toward, held.Gesture.Convention.ExtendsSelection(held.Gesture.Modifiers))),
                press: static held => Picked(held.Choose, held.Aim, held.Gesture),
                confirm: static held => held.Choose.Activated.Bind(run => (held.Choose.Under(held.Aim.Owner.Layout, held.Aim.Hit).Map(static tile => tile.Key) || held.Choose.Leading())
                    .Map(key => new Reply([run(key)], None))) || Picked(held.Choose, held.Aim, held.Gesture),
                showMenu: static held =>
                    from hit in held.Choose.Under(held.Aim.Owner.Layout, held.Aim.Hit)
                    where !held.Choose.Toggles
                    from reply in held.Choose.Stepping(start => start.Holds(hit.Key) ? start : start.Pressed(held.Choose.Keys, hit.Key, KeyModifiers.None, clicked: true))
                    select reply,
                reset: static held => held.Choose.Binding.Bind(static bound => bound.Default).Bind(rest => held.Choose.Stepping(_ => rest)),
                delete: static held =>
                    from removing in held.Choose.Removing
                    from key in held.Choose.Under(held.Aim.Owner.Layout, held.Aim.Hit).Map(static hit => hit.Key) || held.Choose.Current.Lead
                    let deleting = toHashSet(held.Choose.Moving(held.Choose.Current, key)).Except(held.Choose.Pinned)
                    where !deleting.IsEmpty
                    select new Reply([removing.Write(EditPhase.Commit, removing.Value.IfNone(held.Choose.Keys).Filter(item => !deleting.Contains(item)))], None),
                copy: static held =>
                    from lift in held.Choose.Lifted
                    let selected = held.Choose.Keys.Filter(held.Choose.Current.Holds).Strict()
                    let keys = selected.IsEmpty
                        ? held.Choose.Under(held.Aim.Owner.Layout, held.Aim.Hit).Map(static hit => Seq(hit.Key)).IfNone([])
                        : selected
                    where !keys.IsEmpty
                    select Carried(lift(keys), CursorShape.Default),
                selectAll: static held => held.Choose.Stepping(start => start.All(held.Choose.Keys)));

        internal Seq<IO<Unit>> Reported(Option<HoverState> before, HoverState after) {
            Option<(Choose Choose, HoverState State)> previous = before.Bind(prior => prior.Layout.View.Behavior.Interaction
                .Bind(part => part is Choose choose ? Some((choose, prior)) : None));
            return (from report in Hovered
                    let hovered = Hovering(after, toHashSet(Keys))
                    where previous.Bind(static prior => Hovering(prior.State, toHashSet(prior.Choose.Keys))) != hovered
                    select report(hovered)).ToSeq()
            + (from report in Viewed
               where !before.Exists(held => ReferenceEquals(held.Tree, after.Tree))
               let seen = Seen(after.Tree, after.Layout)
               where previous.Map(static prior => prior.Choose.Seen(prior.State.Tree, prior.State.Layout)) != Some(seen)
               select report(seen)).ToSeq();
        }

        internal Option<Reply> Changed(SelectionChange change, HitTarget aim)
            => from binding in Binding
               from hit in Under(aim.Owner.Layout, aim.Hit)
               where hit.Layout.Path == aim.Hit
               let prior = Current
               let next = prior.Changed(change, hit.Key)
               select new Reply(next == prior ? [] : [binding.Write(EditPhase.Commit, next)], None);

        internal Option<Seq<Key>> Led(LayoutNode layout)
            => Leading(Reveal).Bind(lead => Tiles(layout).Find(tile => tile.Key == lead).Map(static tile => tile.Layout.Path)
                || Listing(layout, lead).Map(held => held.Layout.Path + Seq(Entry(lead), lead).Distinct()));

        private Option<(LayoutNode Layout, View.List List)> Listing(LayoutNode layout, Key key) {
            Key entry = Entry(key);
            return layout.Preorder.Choose(node => node.View is View.List list && (node.Path == layout.Path || node.View.Behavior.Interaction.IsNone) && list.Keys.Exists(entry.Equals)
                ? Some((node, list)) : None).Head;
        }

        internal Seq<(Key Key, LayoutNode Layout)> Tiles(LayoutNode layout) => Tiled(layout, toHashSet(Keys));

        private Tracking<Pick> Tracking(CursorShape cursor)
            => new(new Pick(Current, Order.Bind(static order => order.Value).IfNone(Keys)),
                Binding.Map(static bound => Tracking<Pick>.Observe(static held => held.Value, bound.Write)).ToSeq()
                + Reordering.Map(static order => Tracking<Pick>.Observe(static held => held.Order, order.Write)).ToSeq(),
                cursor) {
                Preview = static held => held.Outline,
            };

        private Tracking<Pick> Picking(Key hit, KeyModifiers modifiers, HitTarget aim, Seq<(Key Key, SKRect Frame)> tiles)
            => Tracking(PickCursor(hit)) with {
                Step = (start, last, next) => next is Gesture.Press moved
                    ? Some(Reordered(start with { Value = Selected(start.Value, hit, modifiers, moved.Clicked) }, last.Order, moved, hit, aim, tiles))
                    : None,
                Lifted = state => Lifted.Map(lift => lift(Moving(state.Value, hit))),
            };

        private Pick Reordered(Pick picked, Seq<Key> last, Gesture.Press moved, Key hit, HitTarget aim, Seq<(Key Key, SKRect Frame)> tiles)
            => picked with {
                Order = Reordering.IsSome && !Pinned.Contains(hit) && moved.Dragged.IsSome && (Lifted.IsNone || aim.Owner.Bounds.Contains(moved.At))
                    ? tiles.Find(tile => tile.Frame.Contains(moved.At)).Match(
                        Some: tile => Placed(picked.Order, Moving(picked.Value, hit), tile.Key).IfNone(picked.Order),
                        None: () => last)
                    : picked.Order,
            };

        private Tracking<Pick> Enclosing(HitTarget aim, Seq<(Key Key, SKRect Frame)> tiles) {
            Option<PlotFrame> frame = aim.Frame;
            return Tracking(CursorShape.Default) with {
                Step = (start, _, gesture) => gesture is Gesture.Press press && Marquee.Enclosed(start.Value, Keys, press, tiles, frame) is var (selected, outline)
                    ? Some(start with { Value = selected, Outline = outline })
                    : None,
            };
        }

        private Option<Reply> Stepping(Func<Selection, Selection> next) => Binding.Bind(_ => Tracking(CursorShape.Default).Stepped(start => Some(start with { Value = next(start.Value) })));

        private Option<Reply> Toward(HitTarget aim, Bearing toward, bool extend) {
            LayoutNode layout = aim.Owner.Layout;
            int sign = layout.Mirrors && toward.Along == PhysicalAxis.Horizontal ? -toward.Sign : toward.Sign;
            Option<Key> target = Toggles ? None : toward.Granularity == Granularity.End ? toward.Sign < 0 ? Keys.Head : Keys.Last
                : (Under(layout, aim.Hit).Map(static tile => tile.Key) || Leading()).Match(
                    Some: lead => Advanced(aim, lead, toward, sign),
                    None: () => sign < 0 ? Keys.Last : Keys.Head);
            return target.Bind(key => Stepping(start => start.Navigated(Keys, key, extend)));
        }

        private Option<Key> Advanced(HitTarget aim, Key lead, Bearing toward, int sign) {
            Option<(LayoutNode Layout, View.List List)> listing = Listing(aim.Owner.Layout, lead);
            int tracks = listing.Map(static held => Lattice.PerLine(held.Layout, held.List)).IfNone(1);
            bool across = listing.Exists(held => held.List.Axis != toward.Along);
            return (toward.Granularity == Granularity.Page ? Rowed(Seen(aim.Tree, aim.Owner.Layout))
                : across && tracks is 1 && Entry(lead) == lead ? None
                : Facing() || (across
                    ? Keys.Position(lead).Bind(index => Keys.At(int.Clamp(index + sign, 0, Keys.Count - 1)))
                    : Rowed([]))).Filter(next => next != lead);

            Option<Key> Facing() {
                Seq<(Key Key, SKRect Frame)> frames = Tiles(aim.Owner.Layout).Choose(tile => aim.Tree.Frame(tile.Layout.Path)
                    .Filter(static frame => !frame.IsEmpty).Map(frame => (tile.Key, frame))).Strict();
                return frames.Find(tile => tile.Key == lead).Bind(origin => FocusOrder.Toward(origin.Frame, frames.Filter(tile => tile.Key != lead), toward));
            }

            Option<Key> Rowed(HashSet<Key> seen) {
                Seq<Seq<Key>> rows = toSeq(Keys.AsEnumerable().GroupBy(Entry).Chunk(tracks)).Map(static line => toSeq(line).Bind(static entry => toSeq(entry)).Strict()).Strict();
                return from held in rows.Map(static (row, index) => (Row: row, Index: index)).Find(held => held.Row.Exists(lead.Equals))
                       from column in held.Row.Position(lead)
                       from target in rows.At(int.Clamp(held.Index + sign * int.Max(1, rows.Count(row => row.Exists(seen.Contains))), 0, rows.Count - 1))
                       from key in target.At(int.Min(column, target.Count - 1))
                       select key;
            }
        }

        private static Option<Reply> Picked(Choose choose, HitTarget aim, Gesture.Perform press)
            => choose.Under(aim.Owner.Layout, aim.Hit).Bind(hit => choose.Binding.IsNone
                ? choose.Activated.Map(run => new Reply([run(hit.Key)], None))
                : choose.Stepping(start => choose.Selected(start, hit.Key, press.Convention.Normalize(press.Modifiers), clicked: true)));

        private Selection Selected(Selection start, Key hit, KeyModifiers modifiers, bool clicked)
            => Toggles && start is Selection.Many
                ? clicked ? start.Changed(SelectionChange.Toggle, hit) : start
                : start.Pressed(Keys, hit, modifiers, clicked);

        // --- [READS]

        private Option<Key> Leading(bool reveal = true) {
            return Anchor.Filter(Present) || (reveal ? Current.Lead.Filter(Present) : None);

            bool Present(Key key) => Keys.Exists(key.Equals);
        }

        private Option<(Key Key, LayoutNode Layout)> Under(LayoutNode layout, Seq<Key> over) => Under(layout, over, toHashSet(Keys));

        private static Option<(Key Key, LayoutNode Layout)> Under(LayoutNode layout, Seq<Key> over, HashSet<Key> members)
            => over.At(layout.Path.Count).Bind(segment => layout.Children.Find(held => held.Path.Last == Some(segment)))
                .Bind(child => child.View.Key.Filter(members.Contains).Map(key => (Key: key, Layout: child)) || Under(child, over, members));

        private static Seq<(Key Key, LayoutNode Layout)> Tiled(LayoutNode layout, HashSet<Key> members)
            => layout.Children.Bind(child => child.View.Key.Filter(members.Contains).Match(Some: key => Seq((key, child)), None: () => Tiled(child, members)));

        private Seq<(Key Key, SKRect Frame)> Framed(HitTarget aim) => Tiles(aim.Owner.Layout).Choose(tile => aim.Tree.Visible(tile.Layout.Path).Map(frame => (tile.Key, frame)));

        private Seq<Key> Moving(Selection chosen, Key key) => !Toggles && chosen.Holds(key) ? Keys.Filter(chosen.Holds) : [key];

        private Option<Seq<Key>> Placed(Seq<Key> order, Seq<Key> moving, Key target)
            => from place in Keys.Position(target)
               where !Pinned.Contains(target)
               let lifted = toHashSet(moving).Except(Pinned)
               from first in moving.Find(lifted.Contains).Bind(key => Keys.Position(key))
               let movable = toHashSet(Keys).Except(Pinned)
               let free = order.Filter(movable.Contains).Strict()
               let rest = free.Filter(key => !lifted.Contains(key)).Strict()
               from slot in rest.Position(target)
               let index = place > first ? slot + 1 : slot
               let moved = rest.Take(index) + free.Filter(lifted.Contains) + rest.Skip(index)
               let placed = toHashMap(free.Zip(moved))
               select order.Map(key => placed.Find(key).IfNone(key));

        private static Option<Key> Hovering(HoverState sight, HashSet<Key> members)
            => sight.Hover.Filter(path => path.StartsWith(sight.Layout.Path)).Choose(path => Under(sight.Layout, path, members)).Head.Map(static tile => tile.Key);

        private HashSet<Key> Seen(PaneTree tree, LayoutNode layout)
            => toHashSet(Tiles(layout).Filter(tile => tree.Visible(tile.Layout.Path).IsSome).Map(static tile => tile.Key));
    }
}
