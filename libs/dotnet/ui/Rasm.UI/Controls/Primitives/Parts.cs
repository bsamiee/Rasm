using System.Diagnostics.CodeAnalysis;
using System.Numerics;
using Rasm.UI.Automation;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;
using Topten.RichTextKit;

namespace Rasm.UI.Controls.Primitives;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Part {

    // --- [GESTURES]

    internal abstract Option<Reply> Began(Gesture gesture, HitTarget aim);

    internal virtual Option<Reply> Performed(Gesture gesture, HitTarget aim) => None;

    internal virtual bool Offers(LayoutNode owner, Seq<Key> path) => path == owner.Path;

    // --- [WATCHING]

    internal virtual Option<Seq<Key>> Revealed(LayoutNode layout) => None;

    internal virtual Seq<IO<Unit>> Watched(Option<HoverState> before, HoverState after) => [];

    // --- [CASES]

    private protected Part() { }

    public sealed record Press(Func<SKRect, IO<Unit>> Run) : Part {
        public Func<SKRect, Option<IO<Unit>>> Secondary { get; init; } = static _ => None;
        public Option<IO<Unit>> Reset { get; init; }
        public Option<IO<Unit>> Delete { get; init; }

        public View Drawn(View face) => face with { Part = this, Accessible = face.Accessible.Combine(new Accessible { Role = AccessRole.Button }) };

        internal static View Dismiss(IO<Unit> run) => new Press(_ => run) { Delete = Some(run) }.Drawn(new View.Box { Role = StyleRole.Dismiss, Align = UnitPoint.Center });

        internal override Option<Reply> Began(Gesture gesture, HitTarget aim) => gesture is Gesture.Press ? Some(new Reply([], Some(Holding(aim)))) : None;

        internal override Option<Reply> Performed(Gesture gesture, HitTarget aim)
            => from perform in Optional(gesture as Gesture.Perform)
               from effect in perform.Act.SwitchPartially(
                   (Press: this, aim.Owner.Bounds),
                   @default: static (_, _) => Option<IO<Unit>>.None,
                   press: Activated,
                   confirm: Activated,
                   showMenu: static held => held.Press.Secondary(held.Bounds),
                   reset: static held => held.Press.Reset,
                   delete: static held => held.Press.Delete)
               select new Reply([effect], None);

        private Track Holding(HitTarget aim)
            => new(_ => new Reply([], Some(Holding(aim))),
                gesture => gesture is Gesture.Press press && aim.Owner.Bounds.Contains(press.At) ? Seq(Run(aim.Owner.Bounds)) : [],
                static () => []);

        private static Option<IO<Unit>> Activated((Press Press, SKRect Bounds) held) => Some(held.Press.Run(held.Bounds));
    }

    public sealed record Choice(Seq<Key> Items, Selection Value, Func<Edit<Selection>, IO<Unit>> Edited) : Part {

        // --- [STATE]

        public Choice(Seq<Key> items, Option<Key> value, Func<Edit<Key>, IO<Unit>> edited) : this(items, new Selection.One(value), edit => edited(edit.Choose(static held => held.Lead))) { }

        private readonly Membership _members = new(Items);

        public Seq<Key> Items { get; init { field = value; _members = new(value); } } = Items;

        public Option<Func<Edit<Seq<Key>>, IO<Unit>>> Reorder { get; init; }
        public Option<Func<Seq<Key>, IO<Unit>>> Removed { get; init; }
        public Func<Seq<Key>, SKRect, Option<IO<Unit>>> Menu { get; init; } = static (_, _) => None;
        public Option<Func<Option<Key>, IO<Unit>>> Hover { get; init; }
        public Option<Func<HashSet<Key>, IO<Unit>>> Viewed { get; init; }
        public Option<Selection> Rest { get; init; }
        public HashSet<Key> Highlighted { get; init; }
        public Marquee Marquee { get; init; } = Marquee.Box;

        private AccessRole Composite => Value.Map(one: AccessRole.RadioGroup, many: AccessRole.List);

        // --- [DRAWING]

        public View Drawn(Func<Func<View, Key, View>, View> content) {
            View held = content((node, key) => Member(node, key, Some(StyleRole.ListRow)));
            return held with { Part = this, Accessible = held.Accessible.Combine(new Accessible { Role = Composite }) };
        }

        public View Drawn(Seq<View> faces, Func<Seq<View>, View> container)
            => Drawn(member => container(toSeq(Items.Zip(faces, (key, face) => member(face, key)))));

        public View Drawn(Func<Key, View> item, Func<Seq<View>, View> container) => Drawn(Items, item, container);

        public View Drawn(Seq<Key> shown, Func<Key, View> item, Func<Seq<View>, View> container)
            => Drawn(member => container(shown.Map(key => member(_members.Value.Contains(key) ? item(key) : item(key).WithState(StyleState.Disabled), key))));

        public View.Lazy Drawn<T>(Seq<(Key Key, T Item)> items, Func<T, View> face, PhysicalAxis axis, Tracks across, HashSet<Key> realized) where T : notnull {
            Seq<Key> keys = items.Map(static held => held.Key).Strict();
            Part.Choice listed = Items == keys ? this : this with { Items = Items.Filter(new Membership(keys).Value.Contains).Strict() };
            return new(axis, across, listed.Items) {
                Realized = toHashMap(items.Filter(held => realized.Contains(held.Key) && (ReferenceEquals(listed, this) || _members.Value.Contains(held.Key))).Map(held => (held.Key, Member(face(held.Item), held.Key, None)))),
                Part = listed,
                Accessible = new Accessible { Role = Composite },
            };
        }

        private View Member(View node, Key key, Option<StyleRole> row) {
            HashSet<StyleState> states = Value.Holds(key) ? node.States.TryAdd(StyleState.Selected) : node.States;
            return node with {
                Key = key,
                Role = node.Role | row,
                States = Highlighted.Contains(key) ? states.TryAdd(StyleState.Highlighted) : states,
                Accessible = node.Accessible.Combine(new Accessible { Role = Composite.Owns.IfNone(AccessRole.Radio) }),
            };
        }

        // --- [REMOVAL]

        public static Func<Seq<Key>, IO<Unit>> Without(Seq<Key> items, Func<Edit<Seq<Key>>, IO<Unit>> edited)
            => removed => edited(Edit.Of(EditPhase.Commit, toSeq(items.Except(removed))));

        internal Option<View> Dismiss(Key key) => Removed.Map(removed => Press.Dismiss(removed([key])));

        // --- [GESTURES]

        internal override bool Offers(LayoutNode owner, Seq<Key> path) => path == owner.Path || Under(owner, path).Exists(tile => tile.Layout.Path == path);

        internal override Option<Seq<Key>> Revealed(LayoutNode layout)
            => layout.View is View.Lazy
                ? Value.Lead.Filter(_members.Value.Contains).Map(layout.Path.Add)
                : Value.Lead.Bind(lead => Tiles(layout).Find(tile => tile.Key == lead)).Map(static tile => tile.Layout.Path);

        internal override Option<Reply> Began(Gesture gesture, HitTarget aim) {
            Seq<(Key Item, SKRect Frame)> tiles = Framed(aim);
            return from press in Optional(gesture as Gesture.Press)
                   from session in Under(aim.Owner.Layout, aim.Hit).Map(hit => Session(Reorder.IsSome ? CursorShape.Grab : CursorShape.Default) with {
                       Step = (start, next) =>
                           from moved in Optional(next as Gesture.Press)
                           let selection = start.Value.Pressed(Items, hit.Key, moved.Modifiers, moved.Clicked)
                           select start with {
                               Value = selection,
                               Order = Reorder.IsSome && moved.Dragged.IsSome && (aim.Owner.Layout.View.Lift.IsNone || aim.Scene.Covers(moved.At))
                                   ? tiles.Find(tile => tile.Frame.Contains(moved.At)).Bind(tile => Ordered(Moving(selection, hit.Key), tile.Item)).IfNone(Items)
                                   : Items,
                           },
                       Lifted = state =>
                           from lift in aim.Owner.Layout.View.Lift
                           let moving = Moving(state.Value, hit.Key)
                           select (new Transfer.Keys(Paths(aim.Owner.Layout, moving)), lift.Payload(moving)),
                   }) || (Value is Selection.Many ? Some(Enclosing(aim, tiles)) : None)
                   from reply in session.Began(press)
                   select reply;
        }

        internal override Option<Reply> Performed(Gesture gesture, HitTarget aim)
            => gesture is Gesture.Perform perform
                ? perform.Act.SwitchPartially(
                    (Choice: this, Aim: aim, perform.Modifiers),
                    @default: static (held, act) => act.Toward.Bind(toward => toward.Granularity.Switch(
                        (held.Choice, Tiles: held.Choice.Framed(held.Aim), Toward: toward),
                        step: static held => held.Choice.Value.Lead.Match(
                            Some: lead => held.Tiles.Find(tile => tile.Item == lead).Bind(origin => Routing.Toward(origin.Frame, held.Tiles.Filter(tile => tile.Item != lead), held.Toward)),
                            None: () => held.Choice.Items.Head),
                        page: static _ => Option<Key>.None,
                        end: static held => held.Toward.Sign < 0 ? held.Choice.Items.Head : held.Choice.Items.Last)).Bind(key => held.Choice.Stepping(start => start.Navigated(held.Choice.Items, key, held.Modifiers.Shift))),
                    press: Activated,
                    confirm: Activated,
                    showMenu: static held =>
                        from hit in held.Choice.Under(held.Aim.Owner.Layout, held.Aim.Hit)
                        from frame in held.Aim.Scene.Frame(hit.Layout.Path)
                        from effect in held.Choice.Menu(held.Choice.Moving(held.Choice.Value, hit.Key), frame)
                        select new Reply([effect], None),
                    reset: static held => Edit.Restoring(held.Choice.Rest, Some(held.Choice.Value)).Bind(rest => held.Choice.Stepping(_ => rest)),
                    delete: static held =>
                        from removed in held.Choice.Removed
                        from key in held.Choice.Under(held.Aim.Owner.Layout, held.Aim.Hit).Map(static hit => hit.Key) || held.Choice.Value.Lead
                        select new Reply([removed(held.Choice.Moving(held.Choice.Value, key))], None),
                    selectAll: static held => held.Choice.Stepping(start => start.All(held.Choice.Items)))
                : None;

        internal override Seq<IO<Unit>> Watched(Option<HoverState> before, HoverState after)
            => (from report in Hover
                let hovered = Hovered(after)
                where before.Bind(Hovered) != hovered
                select report(hovered)).ToSeq()
            + (from report in Viewed
               where !before.Exists(held => ReferenceEquals(held.Scene, after.Scene))
               let seen = Seen(after)
               where before.Map(Seen) != Some(seen)
               select report(seen)).ToSeq();

        private Session<(Selection Value, Seq<Key> Order, Option<Figure> Outline)> Session(CursorShape cursor)
            => new((Value, Items, None),
                Seq(Receiver<(Selection Value, Seq<Key> Order, Option<Figure> Outline)>.Of(static held => held.Value, edit => Some(Edited(edit))))
                + Reorder.Map(static reorder => Receiver<(Selection Value, Seq<Key> Order, Option<Figure> Outline)>.Of(static held => held.Order, edit => Some(reorder(edit)))).ToSeq(),
                cursor) {
                Preview = static held => held.Outline,
            };

        private Session<(Selection Value, Seq<Key> Order, Option<Figure> Outline)> Enclosing(HitTarget aim, Seq<(Key Item, SKRect Frame)> tiles) {
            PlotFrame frame = aim.Frame.IfNone(() => PlotPlane.Cartesian.Unit.In(aim.Owner.Bounds));
            return Session(CursorShape.Default) with {
                Step = (start, gesture) => Optional(gesture as Gesture.Press).Map(press => start with {
                    Value = start.Value.Enclosed(Items, toHashSet(Marquee.Covered(press, tiles, static tile => tile.Frame).Map(static tile => tile.Item)), press.Modifiers),
                    Outline = Marquee.Outlined(frame, press),
                }),
            };
        }

        private Option<Reply> Stepping(Func<Selection, Selection> next)
            => Session(CursorShape.Default).Stepped(start => Some(start with { Value = next(start.Value) }));

        private static Option<Reply> Activated((Choice Choice, HitTarget Aim, KeyModifiers Modifiers) held)
            => held.Choice.Under(held.Aim.Owner.Layout, held.Aim.Hit).Bind(hit => held.Choice.Stepping(start => start.Pressed(held.Choice.Items, hit.Key, held.Modifiers, clicked: true)));

        // --- [READS]

        private Option<(Key Key, LayoutNode Layout)> Under(LayoutNode layout, Seq<Key> over)
            => over.At(layout.Path.Count).Bind(segment => layout.Children.Find(held => held.Path.Last == Some(segment))).Bind(child => Tile(child) || Under(child, over));

        private Seq<(Key Key, LayoutNode Layout)> Tiles(LayoutNode layout) => layout.Children.Bind(child => Tile(child).Map(static tile => Seq(tile)).IfNone(() => Tiles(child)));

        private Option<(Key Key, LayoutNode Layout)> Tile(LayoutNode layout) => layout.View.Key.Filter(_members.Value.Contains).Map(key => (Key: key, Layout: layout));

        private Seq<Seq<Key>> Paths(LayoutNode layout, Seq<Key> keys)
            => layout.View is View.Lazy ? keys.Map(layout.Path.Add) : keys.Choose(toHashMap(Tiles(layout).Map(static tile => (tile.Key, tile.Layout.Path))).Find);

        private Seq<(Key Item, SKRect Frame)> Framed(HitTarget aim) => Tiles(aim.Owner.Layout).Choose(tile => aim.Scene.Frame(tile.Layout.Path).Map(frame => (Item: tile.Key, Frame: frame)));

        private Seq<Key> Moving(Selection selection, Key key) => selection.Holds(key) ? Items.Filter(selection.Holds) : [key];

        private Option<Seq<Key>> Ordered(Seq<Key> moving, Key target) {
            HashSet<Key> moved = toHashSet(moving);
            return from place in Items.Position(target)
                   from first in moving.Head.Bind(key => Items.Position(key))
                   let rest = Items.Filter(key => !moved.Contains(key)).Strict()
                   from slot in rest.Position(target)
                   let index = place > first ? slot + 1 : slot
                   select rest.Take(index) + moving + rest.Skip(index);
        }

        private Option<Key> Hovered(HoverState sight) => sight.Hover.Filter(path => path.StartsWith(sight.Layout.Path)).Choose(path => Under(sight.Layout, path)).Head.Map(static tile => tile.Key);

        private HashSet<Key> Seen(HoverState sight)
            => toHashSet(Optional(sight.Layout.View as View.Lazy).Match(
                Some: lazy => Lattice.Visible(sight.Scene, sight.Layout, lazy),
                None: () => Tiles(sight.Layout).Filter(tile => sight.Scene.Bounds(tile.Layout.Path).Exists(static bounds => !bounds.IsEmpty)).Map(static tile => tile.Key)));

        private sealed class Membership(Seq<Key> items) : Lazy<System.Collections.Generic.IReadOnlySet<Key>>(() => new System.Collections.Generic.HashSet<Key>(items)) {
            public override bool Equals([NotNullWhen(true)] object? obj) => obj is Membership;

            public override int GetHashCode() => 0;
        }
    }

    public sealed record Viewport(PlotPlane Rest, Func<Edit<PlotPlane>, IO<Unit>> Edited) : Part {

        // --- [STATE]

        private static readonly HashSet<PhysicalAxis> s_axes = toHashSet(PhysicalAxis.Items);

        public HashSet<PhysicalAxis> Free { get; init; } = s_axes;
        public Option<PlotPlane> Bounds { get; init; }
        public bool Boxed { get; init; }
        public Limits Magnification { get; init; } = Limits.Open;
        public Option<Vector2> Natural { get; init; }

        // --- [GESTURES]

        internal override Option<Reply> Began(Gesture gesture, HitTarget aim)
            => aim.Frame.Bind(frame => gesture.SwitchPartially(
                (Viewport: this, Frame: frame, Style: aim.Owner.Layout.Styled(StyleRole.Handle)),
                @default: static (held, _) => held.Viewport.Panning(held.Frame, held.Style),
                press: static (held, press) =>
                    press.Clicks >= 2 ? held.Viewport.Cycling(held.Frame)
                    : held.Viewport.Boxed ? held.Viewport.Boxing(held.Frame)
                    : held.Viewport.Panning(held.Frame, held.Style)).Began(gesture));

        internal override Option<Reply> Performed(Gesture gesture, HitTarget aim)
            => from frame in aim.Frame
               from move in gesture.SwitchPartially(
                   (Viewport: this, Frame: frame, Center: new SKPoint(aim.Owner.Bounds.MidX, aim.Owner.Bounds.MidY), Style: aim.Owner.Layout.Styled(StyleRole.Handle)),
                   @default: static (_, _) => Option<Func<PlotPlane, Option<PlotPlane>>>.None,
                   scroll: static (held, wheel) => held.Viewport.Wheeled(held.Frame, wheel, held.Style, notch: true),
                   perform: static (held, perform) => perform.Act.SwitchPartially(
                       (held.Viewport, held.Frame, held.Center, Notch: held.Style.Metrics[Metric.Notch], Extent: held.Style.Metrics[Metric.Extent], Fine: perform.Modifiers.Primary ? held.Style.Metrics[Metric.Fine] : 1f),
                       @default: static (state, act) => act.Toward.Map<Func<PlotPlane, Option<PlotPlane>>>(toward => start => toward.Granularity.Distance(state.Extent, state.Frame.Pixels(toward.Along)).Match(
                           Some: distance => state.Viewport.Panned(state.Frame, start, state.Center + (SKPoint)(toward.Along.With(Vector2.Zero, toward.Sign) * distance), state.Center),
                           None: () => from bound in state.Viewport.Bounds.Bind(bounds => bounds.Dimension(toward.Along))
                                       from held in start.Dimension(toward.Along)
                                       where state.Viewport.Free.Contains(toward.Along)
                                       from plane in start.Shifted(toward.Along.With(Vector2.Zero, toward.Sign * state.Frame.Sign(toward.Along) > 0 ? bound.Domain.High - held.Domain.High : bound.Domain.Low - held.Domain.Low))
                                       select plane)),
                       increment: static state => Some(state.Viewport.Notched(state.Frame, state.Center, state.Notch, -state.Fine)),
                       decrement: static state => Some(state.Viewport.Notched(state.Frame, state.Center, state.Notch, state.Fine)),
                       reset: static state => Some<Func<PlotPlane, Option<PlotPlane>>>(start => state.Viewport.Cycled(state.Frame, start))))
               from reply in Tracking(frame, (start, _) => move(start)).Stepped(gesture)
               select reply;

        // --- [SESSIONS]

        private Session<(PlotPlane Plane, Option<Figure.Region> Box)> Tracking(PlotFrame frame, Func<PlotPlane, Gesture, Option<PlotPlane>> step)
            => new((frame.Plane, None), [Receiver<(PlotPlane Plane, Option<Figure.Region> Box)>.Of(static view => view.Plane, edit => Some(Edited(edit)))], CursorShape.Grab) {
                Step = (start, gesture) => step(start.Plane, gesture).Bind(plane => Bounded(frame, plane)).Map(static plane => (plane, Option<Figure.Region>.None)),
            };

        private Session<(PlotPlane Plane, Option<Figure.Region> Box)> Cycling(PlotFrame frame) => Tracking(frame, (start, gesture) => gesture is Gesture.Press ? Cycled(frame, start) : None);

        private Session<(PlotPlane Plane, Option<Figure.Region> Box)> Boxing(PlotFrame frame)
            => Tracking(frame, static (_, _) => None) with {
                Cursor = CursorShape.Crosshair,
                Step = (start, gesture) => Optional(gesture as Gesture.Press).Map(press => start with {
                    Box = press.Enclosed(frame).Map(box => box with { First = box.First.Filter(_ => Free.Contains(PhysicalAxis.Horizontal)), Second = box.Second.Filter(_ => Free.Contains(PhysicalAxis.Vertical)) }),
                }),
                Released = view => view.Box.Bind(box => Fitted(frame, view.Plane, box)).Map(static plane => (plane, Option<Figure.Region>.None)).IfNone(view),
                Preview = static view => view.Box.Map(static box => (Figure)box),
            };

        private Session<(PlotPlane Plane, Option<Figure.Region> Box)> Panning(PlotFrame frame, RoleStyle style)
            => Tracking(frame, (start, gesture) => gesture.SwitchPartially(
                (Viewport: this, Frame: frame, Start: start, Style: style),
                @default: static (_, _) => Option<PlotPlane>.None,
                press: static (held, press) => held.Viewport.Panned(held.Frame, held.Start, press.From, press.At),
                scroll: static (held, slid) => held.Viewport.Wheeled(held.Frame, slid, held.Style, notch: false).Bind(move => move(held.Start)),
                magnify: static (held, pinched) => held.Frame.At(pinched.About).Bind(about => held.Viewport.Zoomed(held.Start, about, 1f / (1f + pinched.Magnification)))));

        // --- [MOVES]

        private Option<Func<PlotPlane, Option<PlotPlane>>> Wheeled(PlotFrame frame, Gesture.Scroll scroll, RoleStyle style, bool notch)
            => from along in Some(MathF.Abs(scroll.Delta.X) > MathF.Abs(scroll.Delta.Y) ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical)
               let zooms = scroll.Modifiers.Primary || (notch && along == PhysicalAxis.Vertical && Free.Contains(along))
               where zooms || Free.Contains(along)
               select zooms
                   ? Notched(frame, scroll.At, style.Metrics[Metric.Notch], -along.Of(scroll.Delta) / style.Metrics[Metric.Extent])
                   : start => Panned(frame, start, scroll.At, scroll.At + (SKPoint)scroll.Delta);

        private Option<PlotPlane> Panned(PlotFrame frame, PlotPlane start, SKPoint from, SKPoint to)
            => frame.Delta(from, to).Bind(travel => start.Shifted(-Free.Fold(Vector2.Zero, (held, along) => along.With(held, along.Of(travel)))));

        private Option<PlotPlane> Zoomed(PlotPlane start, Vector2 about, float factor)
            => from rooms in start.Dimensions.Filter(free => Free.Contains(free.Along)).Traverse(free => Room(free)).As()
               from room in Limits.Validated(rooms.Map(static limit => limit.Min).Max(0f), rooms.Map(static limit => limit.Max).Min(float.PositiveInfinity)).ToOption()
               let held = room.Clamped(factor)
               from plane in held.CompareTo(1f) is 0 ? Some(start) : start.Scaled(about, about, Free.Fold(Vector2.One, (factors, along) => along.With(factors, held)))
               select plane;

        private Func<PlotPlane, Option<PlotPlane>> Notched(PlotFrame frame, SKPoint about, float notch, float notches)
            => start => frame.At(about).Bind(at => Zoomed(start, at, MathF.Pow(notch, notches)));

        private Option<PlotPlane> Fitted(PlotFrame frame, PlotPlane start, Figure.Region box) {
            Seq<(PlaneAxis Free, AxisRange Target)> targets = start.Dimensions.Map(free => (free, free.Along.Map(horizontal: box.First, vertical: box.Second).IfNone(free.Axis.Domain)));
            return from centered in start.Shifted(targets.Fold(Vector2.Zero, static (held, target) => target.Free.Along.With(held, target.Target.Mid - target.Free.Axis.Domain.Mid)))
                   from zoomed in Zoomed(centered, targets.Fold(Vector2.Zero, static (held, target) => target.Free.Along.With(held, target.Target.Mid)), targets.Fold(0f, static (most, target) => float.Max(most, MathF.Abs(target.Target.Span / target.Free.Axis.Domain.Span))))
                   from plane in Bounded(frame, zoomed)
                   select plane;
        }

        private Option<PlotPlane> Cycled(PlotFrame frame, PlotPlane start)
            => start != Rest
                ? Some(Rest)
                : from natural in Natural
                  from factors in start.Dimensions.Filter(free => Free.Contains(free.Along))
                      .Traverse(free => Room(free).Map(room => (free.Along, Factor: room.Clamped(frame.Pixels(free.Along) * free.Along.Of(natural) / MathF.Abs(free.Axis.Domain.Span))))).As()
                  from plane in start.Scaled(start.Center, start.Center, factors.Fold(Vector2.One, static (held, factor) => factor.Along.With(held, factor.Factor)))
                  select plane;

        private Option<PlotPlane> Bounded(PlotFrame frame, PlotPlane plane)
            => Bounds.Map(bounds => plane.Dimensions.Fold(Vector2.Zero, (delta, held) => bounds.Dimension(held.Along).Map(bound => held.Along.With(delta, float.Max(bound.Domain.Low - held.Axis.Domain.Low, 0f) + float.Min(bound.Domain.High - held.Axis.Domain.High, 0f))).IfNone(delta)))
                .Filter(static excess => excess != Vector2.Zero)
                .Match(Some: plane.Shifted, None: () => Some(plane))
                .Filter(held => (frame with { Plane = held }).Resolves);

        // --- [READS]

        private Option<Limits> Room(PlaneAxis held)
            => from rest in Rest.Dimension(held.Along)
               let span = MathF.Abs(held.Axis.Domain.Span)
               let ratio = span / MathF.Abs(rest.Domain.Span)
               from room in Limits.Validated(Magnification.Min / ratio, float.Min(Magnification.Max / ratio, Bounds.Bind(bounds => bounds.Dimension(held.Along)).Map(bound => MathF.Abs(bound.Domain.Span) / span).IfNone(float.PositiveInfinity))).ToOption()
               select room;

        // --- [DRAWING]

        public View Zooms(PlotPlane view)
            => new View.Flex(PhysicalAxis.Horizontal, [
                Zoom(StyleRole.Add, Some(Stepped(view, -1))),
                Zoom(StyleRole.Subtract, Some(Stepped(view, 1))),
                Zoom(StyleRole.Revert, view == Rest ? None : Some<Part>(new Press(_ => Edited(Edit.Of(EditPhase.Commit, Rest))))),
            ]) {
                Role = StyleRole.Hud,
            };

        internal View.Plot Overview(PlotPlane view, Seq<View> content) => new(Rest, content.Add(new Brush(view, Edited).Drawn(Rest))) { Role = StyleRole.Well, Aspect = Rest.Proportion };

        private static View.Flex Zoom(StyleRole glyph, Option<Part> part)
            => new(PhysicalAxis.Horizontal, [new View.Box { Role = glyph }]) {
                Role = StyleRole.Button,
                States = part.IsSome ? [StyleState.Borderless] : [StyleState.Borderless, StyleState.Disabled],
                Part = part,
                Accessible = new Accessible { Role = AccessRole.Button },
            };

        // --- [STEPS]

        public Part Stepped(PlotPlane view, int notches) => new Stepping(this, view, notches);

        private sealed record Stepping(Viewport Owner, PlotPlane View, int Notches) : Part {
            internal override Option<Reply> Began(Gesture gesture, HitTarget aim) => Pressed(aim).Began(gesture, aim);

            internal override Option<Reply> Performed(Gesture gesture, HitTarget aim) => Pressed(aim).Performed(gesture, aim);

            private Press Pressed(HitTarget aim)
                => new(_ => Owner.Zoomed(View, View.Center, MathF.Pow(aim.Owner.Layout.Styled(StyleRole.Handle).Metrics[Metric.Notch], Notches))
                    .Map(plane => Owner.Edited(Edit.Of(EditPhase.Commit, plane))).IfNone(unitIO));
        }
    }

    public sealed record Trace(Func<Edit<Seq<PointerSample>>, IO<Unit>> Edited) : Part {
        public bool Closed { get; init; }

        internal override Option<Reply> Began(Gesture gesture, HitTarget aim)
            => from press in Optional(gesture as Gesture.Press)
               from frame in aim.Frame
               from reply in new Session<Seq<PointerSample>>([], [Receiver<Seq<PointerSample>>.Of(static points => points, edit => Some(Edited(edit)))], CursorShape.Crosshair) {
                   Step = (_, next) => Optional(next as Gesture.Press).Map(traced => traced.Trail.Choose(sample => frame.At(sample.At).Map(at => sample with { At = at }))),
                   Released = points => Closed && points is [var first, _, _, ..] ? points.Add(first) : points,
               }.Began(press)
               select reply;
    }

    public sealed record Selecting(Func<Edit<TextRange>, IO<Unit>> Edited) : Part {
        internal override Option<Reply> Began(Gesture gesture, HitTarget aim)
            => from press in Optional(gesture as Gesture.Press)
               from text in aim.Owner.Layout.TextNode
               let anchor = Caret(text, aim.Owner.Bounds.Location, press.From)
               let stops = press.Clicks is 2 ? toSeq(text.Typeset.Source.WordBoundaryIndicies) : []
               from reply in (Spanning(text) with {
                   Step = (_, next) =>
                       from moved in Optional(next as Gesture.Press)
                       let at = Caret(text, aim.Owner.Bounds.Location, moved.At)
                       select press.Clicks switch {
                           <= 1 => new TextRange(anchor, at),
                           2 => new TextRange(stops.TakeWhile(stop => stop <= int.Min(anchor, at)).Last.IfNone(0), stops.Find(stop => stop > int.Max(anchor, at)).IfNone(text.Typeset.Source.Length)),
                           _ => Whole(text),
                       },
               }).Began(press)
               select reply;

        internal override Option<Reply> Performed(Gesture gesture, HitTarget aim)
            => from perform in Optional(gesture as Gesture.Perform)
               where perform.Act == Act.SelectAll
               from text in aim.Owner.Layout.TextNode
               from reply in Spanning(text).Stepped(_ => Some(Whole(text)))
               select reply;

        private Session<TextRange> Spanning(LayoutNode.Text text)
            => new(text.Typeset.Text.Selected.IfNone(new TextRange(0)), [Receiver<TextRange>.Of(static range => range, edit => Some(Edited(edit)))], CursorShape.Text);

        private static TextRange Whole(LayoutNode.Text text) => new(0, text.Typeset.Source.Length);

        private static int Caret(LayoutNode.Text text, SKPoint origin, SKPoint at)
            => text.Typeset.HitTest(new SKPoint(at.X - origin.X - text.Origin.X, at.Y - origin.Y - text.Origin.Y)).ClosestCodePointIndex;
    }
}
