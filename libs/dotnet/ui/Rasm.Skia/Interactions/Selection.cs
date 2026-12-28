using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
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

internal sealed record ChoiceTiles(Interaction.Choose Choose, LayoutNode Layout) {
    internal Seq<(Key Key, LayoutNode Layout)> All => Within(Layout);

    internal Option<Seq<Key>> Lead
        => Leading(Choose.Reveal).Bind(lead => All.Find(tile => tile.Key == lead).Map(static tile => tile.Layout.Path)
            || Listing(lead).Map(held => held.Layout.Path + Seq(Choose.Entry(lead), lead).Distinct()));

    internal Option<Key> Leading(bool reveal = true)
        => Choose.Anchor.Filter(Choose.Members.Value.Contains) || (reveal ? Choose.Current.Lead.Filter(Choose.Members.Value.Contains) : None);

    internal Option<(Key Key, LayoutNode Layout)> Under(Seq<Key> path) => Found(Layout, path);

    internal HashSet<Key> Seen(PaneTree tree) => toHashSet(All.Filter(tile => tree.Visible(tile.Layout.Path).IsSome).Map(static tile => tile.Key));

    internal Option<(LayoutNode Layout, View.List List)> Listing(Key key) {
        Key entry = Choose.Entry(key);
        return Layout.Preorder.Choose(node => node.View is View.List list && (node.Path == Layout.Path || node.View.Behavior.Interaction.IsNone) && list.Keys.Exists(entry.Equals)
            ? Some((node, list)) : None).Head;
    }

    internal Seq<IO<Unit>> Reported(Option<HoverState> before, HoverState after) {
        Option<(ChoiceTiles Tiles, HoverState State)> previous = before.Bind(static prior => prior.Layout.View.Behavior.Interaction
            .Bind(held => held is Interaction.Choose choose ? Some((new ChoiceTiles(choose, prior.Layout), prior)) : None));
        return (from report in Choose.Hovered
                let hovered = Over(after)
                where previous.Bind(static prior => prior.Tiles.Over(prior.State)) != hovered
                select report(hovered)).ToSeq()
            + (from report in Choose.Viewed
               where !before.Exists(held => ReferenceEquals(held.Tree, after.Tree))
               let seen = Seen(after.Tree)
               where previous.Map(static prior => prior.Tiles.Seen(prior.State.Tree)) != Some(seen)
               select report(seen)).ToSeq();
    }

    private Option<Key> Over(HoverState state)
        => state.Hover.Filter(path => path.StartsWith(Layout.Path)).Choose(Under).Head.Map(static tile => tile.Key);

    private Option<(Key Key, LayoutNode Layout)> Found(LayoutNode layout, Seq<Key> path)
        => path.At(layout.Path.Count).Bind(segment => layout.Children.Find(held => held.Path.Last == Some(segment)))
            .Bind(child => child.View.Key.Filter(Choose.Members.Value.Contains).Map(key => (Key: key, Layout: child)) || Found(child, path));

    private Seq<(Key Key, LayoutNode Layout)> Within(LayoutNode layout)
        => layout.Children.Bind(child => child.View.Key.Filter(Choose.Members.Value.Contains).Match(Some: key => Seq((key, child)), None: () => Within(child)));
}

internal sealed record KeyChoice(Interaction.Choose Choose, HitTarget Aim) {
    private readonly record struct Pick(Selection Value, Seq<Key> Order, Option<Figure> Outline = default);

    private ChoiceTiles Tiles { get; } = new(Choose, Aim.Owner.Layout);

    private Option<(Key Key, LayoutNode Layout)> Hit => Tiles.Under(Aim.Hit);

    private Option<Key> Lead => Hit.Map(static tile => tile.Key) || Tiles.Leading();

    private Option<Func<Seq<Key>, IO<DataTransfer>>> Lift { get; } = Interactions.Lift.At(Aim.Tree, Aim.Owner.Path).Map(static lift => lift.Payload);

    private bool CanPick => Choose.Choosing.IsSome || Choose.Reordering.IsSome || Lift.IsSome;

    private bool CanEnclose => !Choose.Toggles && Choose.Choosing.IsSome && Choose.Current is Selection.Many;

    private CursorShape Picks(Key key) => Choose.Reordering.IsSome && !Choose.Pinned.Contains(key) ? CursorShape.Grab : CursorShape.Default;

    // --- [ANSWERS]

    internal Option<CursorShape> Cursor
        => Hit.Match(
            Some: hit => CanPick || Choose.Activated.IsSome ? Some(Picks(hit.Key)) : None,
            None: () => CanEnclose ? Some(CursorShape.Default) : None);

    internal bool CanPerform(InputAction act)
        => act != InputAction.ShowMenu && (Performed(new Gesture.Perform(act)).IsSome
            || (act == InputAction.Press && Performed(new Gesture.Perform(act) { Modifiers = KeyModifiers.Primary }).IsSome));

    internal Option<Reply> Began(Gesture.Press press)
        => Hit.Match(
            Some: hit => CanPick
                ? Picking(hit.Key, press.Convention.Normalize(press.Modifiers)).Began(press)
                : from run in Choose.Activated
                  let bounds = Aim.Tree.Bounds(hit.Layout.Path).IfNone(Aim.Owner.Bounds)
                  select new Interaction.Press(_ => run(hit.Key)).Holding(bounds, bounds.Contains),
            None: () => CanEnclose ? Enclosing().Began(press) : None);

    internal Option<Reply> Performed(Gesture.Perform perform)
        => perform.Action.SwitchPartially(
            (This: this, Perform: perform),
            @default: static (held, act) => act.Toward.Bind(toward => held.This.Directed(toward, held.Perform.Convention.ExtendsSelection(held.Perform.Modifiers))),
            press: static held => held.This.Picked(held.This.Hit.Map(static tile => tile.Key), held.Perform),
            confirm: static held => (from run in held.This.Choose.Activated from key in held.This.Lead select new Reply([run(key)], None))
                || held.This.Picked(held.This.Lead, held.Perform),
            showMenu: static held => held.This.Hit.Filter(_ => !held.This.Choose.Toggles).Bind(hit => held.This.Replied(start =>
                start.Holds(hit.Key) ? start : start.Pressed(held.This.Choose.Keys, hit.Key, KeyModifiers.None, clicked: true))),
            reset: static held => held.This.Choose.Choosing.Bind(static bound => bound.Default).Bind(rest => held.This.Replied(_ => rest)),
            delete: static held =>
                from removing in held.This.Choose.Order.Filter(order => held.This.Choose.Removable && order.Settable)
                from key in held.This.Hit.Map(static hit => hit.Key) || held.This.Choose.Current.Lead
                let deleting = toHashSet(held.This.Moving(held.This.Choose.Current, key)).Except(held.This.Choose.Pinned)
                where !deleting.IsEmpty
                select new Reply([removing.Write(EditPhase.Commit, removing.Value.IfNone(held.This.Choose.Keys).Filter(item => !deleting.Contains(item)))], None),
            copy: static held =>
                from lift in held.This.Lift
                let selected = held.This.Choose.Keys.Filter(held.This.Choose.Current.Holds).Strict()
                let keys = selected.IsEmpty ? held.This.Hit.Map(static hit => hit.Key).ToSeq() : selected
                where !keys.IsEmpty
                select Interaction.Carried(lift(keys)),
            selectAll: static held => held.This.Replied(start => start.All(held.This.Choose.Keys)));

    internal Option<Reply> Changed(SelectionChange change)
        => from binding in Choose.Choosing
           from hit in Hit
           where hit.Layout.Path == Aim.Hit
           let next = Choose.Current.Changed(change, hit.Key)
           select new Reply(next == Choose.Current ? [] : [binding.Write(EditPhase.Commit, next)], None);

    // --- [TRACKING]

    private Tracking<Pick> Tracked(CursorShape cursor)
        => new(new Pick(Choose.Current, Choose.Order.Bind(static order => order.Value).IfNone(Choose.Keys)),
            Choose.Choosing.Map(bound => Tracking<Pick>.Observe(static held => held.Value, bound.Write, Choose.Picks)).ToSeq()
            + Choose.Reordering.Map(static order => Tracking<Pick>.Observe(static held => held.Order, order.Write)).ToSeq(),
            cursor) {
            Preview = static held => held.Outline,
        };

    private Option<Reply> Replied(Func<Selection, Selection> next, Option<EditPhase> phase = default)
        => Choose.Choosing.Bind(_ => Tracked(CursorShape.Default).Stepped(start => Some(start with { Value = next(start.Value) }), phase));

    private Seq<(Key Key, SKRect Frame)> Framed() => Tiles.All.Choose(tile => Aim.Tree.Visible(tile.Layout.Path).Map(frame => (tile.Key, frame))).Strict();

    private Tracking<Pick> Picking(Key hit, KeyModifiers modifiers) {
        Seq<(Key Key, SKRect Frame)> tiles = Framed();
        bool moves = Choose.Reordering.IsSome && !Choose.Pinned.Contains(hit);
        return Tracked(Picks(hit)) with {
            Step = (start, last, next) => next is Gesture.Press moved
                ? Some(Reordered(start with { Value = Selected(start.Value, hit, modifiers, moved.Clicked) }, last.Order, moved)) : None,
            Lifted = state => from lift in Lift
                              let keys = Moving(state.Value, hit)
                              select (Keys: keys, Transfer: lift(keys)),
        };

        Pick Reordered(Pick picked, Seq<Key> last, Gesture.Press moved)
            => !moves || moved.Dragged.IsNone || (Lift.IsSome && !Aim.Owner.Bounds.Contains(moved.At)) ? picked : picked with {
                Order = tiles.Find(tile => tile.Frame.Contains(moved.At)).Match(
                    Some: tile => Placed(picked.Order, Moving(picked.Value, hit), tile.Key).IfNone(picked.Order), None: () => last),
            };
    }

    private Tracking<Pick> Enclosing() {
        Seq<(Key Key, SKRect Frame)> tiles = Framed();
        Option<PlotFrame> frame = Aim.Frame;
        return Tracked(CursorShape.Default) with {
            Step = (start, _, gesture) => gesture is Gesture.Press press && Choose.Marquee.Enclosed(start.Value, Choose.Keys, press, tiles, frame) is var (selected, outline)
                ? Some(start with { Value = selected, Outline = outline })
                : None,
        };
    }

    // --- [CHOICES]

    private Option<Reply> Picked(Option<Key> item, Gesture.Perform perform)
        => item.Bind(key => Choose.Choosing.IsNone
            ? Choose.Activated.Map(run => new Reply([run(key)], None))
            : Replied(start => Selected(start, key, perform.Convention.Normalize(perform.Modifiers), clicked: true)));

    private Selection Selected(Selection start, Key hit, KeyModifiers modifiers, bool clicked)
        => Choose.Toggles && start is Selection.Many
            ? clicked ? start.Changed(SelectionChange.Toggle, hit) : start
            : start.Pressed(Choose.Keys, hit, modifiers, clicked);

    private Seq<Key> Moving(Selection chosen, Key key) => !Choose.Toggles && chosen.Holds(key) ? Choose.Keys.Filter(chosen.Holds) : [key];

    private Option<Seq<Key>> Placed(Seq<Key> order, Seq<Key> moving, Key target)
        => from place in Choose.Keys.Position(target)
           where !Choose.Pinned.Contains(target)
           let lifted = toHashSet(moving).Except(Choose.Pinned)
           from first in moving.Find(lifted.Contains).Bind(key => Choose.Keys.Position(key))
           let movable = Choose.Members.Value.Except(Choose.Pinned)
           let free = order.Filter(movable.Contains).Strict()
           let rest = free.Filter(key => !lifted.Contains(key)).Strict()
           from slot in rest.Position(target)
           let index = place > first ? slot + 1 : slot
           let placed = toHashMap(free.Zip(rest.Take(index) + free.Filter(lifted.Contains) + rest.Skip(index)))
           select order.Map(key => placed.Find(key).IfNone(key));

    // --- [DIRECTIONS]

    private Option<Reply> Directed(Bearing toward, bool extend) {
        int sign = Aim.Owner.Layout.Mirrors && toward.Along == PhysicalAxis.Horizontal ? -toward.Sign : toward.Sign;
        Option<Key> target = Choose.Toggles ? None : toward.Granularity == Granularity.End ? toward.Sign < 0 ? Choose.Keys.Head : Choose.Keys.Last
            : Lead.Match(
                Some: lead => Advanced(lead, toward, sign),
                None: () => sign < 0 ? Choose.Keys.Last : Choose.Keys.Head);
        return target.Bind(key => Replied(start => start.Navigated(Choose.Keys, key, extend), Choose.Picks ? EditPhase.Preview : EditPhase.Commit));
    }

    private Option<Key> Advanced(Key lead, Bearing toward, int sign) {
        Option<(LayoutNode Layout, View.List List)> listing = Tiles.Listing(lead);
        int tracks = listing.Map(static held => Lattice.PerLine(held.Layout, held.List)).IfNone(1);
        bool across = listing.Exists(held => held.List.Axis != toward.Along);
        return (toward.Granularity == Granularity.Page ? Rowed(Tiles.Seen(Aim.Tree))
            : across && tracks is 1 && Choose.Entry(lead) == lead ? None
            : Facing() || (across
                ? Choose.Keys.Position(lead).Bind(index => Choose.Keys.At(int.Clamp(index + sign, 0, Choose.Keys.Count - 1)))
                : Rowed([]))).Filter(next => next != lead);

        Option<Key> Facing() {
            Seq<(Key Key, SKRect Frame)> frames = Tiles.All.Choose(tile => Aim.Tree.Frame(tile.Layout.Path)
                .Filter(static frame => !frame.IsEmpty).Map(frame => (tile.Key, frame))).Strict();
            return frames.Find(tile => tile.Key == lead).Bind(origin => FocusOrder.Toward(origin.Frame, frames.Filter(tile => tile.Key != lead), toward));
        }

        Option<Key> Rowed(HashSet<Key> seen) {
            Seq<Seq<Key>> rows = toSeq(Choose.Keys.AsEnumerable().GroupBy(Choose.Entry).Chunk(tracks)).Map(static line => toSeq(line).Bind(static entry => toSeq(entry)).Strict()).Strict();
            return from held in rows.Map(static (row, index) => (Row: row, Index: index)).Find(held => held.Row.Exists(lead.Equals))
                   from column in held.Row.Position(lead)
                   from target in rows.At(int.Clamp(held.Index + sign * int.Max(1, rows.Count(row => row.Exists(seen.Contains))), 0, rows.Count - 1))
                   from key in target.At(int.Min(column, target.Count - 1))
                   select key;
        }
    }
}
