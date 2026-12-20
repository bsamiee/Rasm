using System.Numerics;
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Input;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Styling;
using SkiaSharp;

namespace Rasm.Presentation.Parts;

// --- [MODELS] --------------------------------------------------------------------------

public closed partial record Part {
    public abstract record Drag : Part {
        private protected Drag() { }

        public Option<Func<SKRect, IO<Unit>>> Activated { get; init; }

        public abstract View Drawn(PlotPlane plane, params Seq<View> ground);

        internal abstract Option<Reply> Grasped(Gesture gesture, HitTarget aim);

        internal abstract Option<Reply> Acted(Gesture gesture, HitTarget aim);

        internal abstract bool Performs(Act act, HitTarget aim);

        internal abstract bool CanAssign(HitTarget aim);

        internal abstract Option<Reply> Assigned(double value, HitTarget aim);

        internal abstract HashSet<Seq<Key>> Offered(LayoutNode owner);

        internal abstract Option<Seq<Key>> Led(LayoutNode layout);

        internal abstract Option<CursorShape> HoverCursor(HitTarget aim, SKPoint at, KeyModifiers modifiers);
    }

    public sealed record Drag<T>(Bound<T> Value, Grips<T> Grips) : Drag where T : notnull {

        // --- [STATE]

        public Option<Bound<Selection>> Chosen { get; init; }
        public Option<Marquee> Marquee { get; init; }
        public Option<CursorShape> Ground { get; init; }
        public Func<Key, Vector2, View> Face { get; init; } = static (_, _) => new View.Layers { Style = new(StyleRole.Handle) };
        public Option<float> Gearing { get; init; }
        public Option<Factor> Fine { get; init; }
        public Func<Key, Option<Vector2>> Span { get; init; } = static _ => None;
        public bool Snaps { get; init; }
        public Seq<Vector2> Detents { get; init; } = [];
        public Option<Func<Vector2, Vector2>> Travel { get; init; }

        private Selection Selected => Selection.Of(Chosen);

        // --- [DRAWING]

        public override View Drawn(PlotPlane plane, params Seq<View> ground) {
            HashSet<Key> selected = toHashSet(Selected.Ordered);
            Option<(PhysicalAxis Along, Axis Axis)> axis = plane.Dimensions is [var only] ? Some(only) : None;
            View handles = new View.Plotted(plane, Value.Value.Map(Grips.Read).IfNone([]).Map(grip => new Pinned(grip.At,
                Spoken(Changed(Face(grip.Key, grip.At)), grip, selected.Contains(grip.Key), plane, axis)) {
                Span = Span(grip.Key),
            })) { Key = Key.Slot.Grips }.Grown();
            return new View.Plotted(plane, ground.Map(node => new Pinned(plane.Center, Changed(node))).Add(new Pinned(plane.Center, handles))) {
                Behavior = Behavior.None with { Part = Value.Settable ? Some<Part>(this) : None },
                Style = Look.None with { States = Value.Settable ? [] : [StyleState.Disabled] },
            };
        }

        private View Changed(View node) => Value.Changed ? node.WithState(StyleState.Changed) : node;

        private View Spoken(View node, Grip grip, bool chosen, PlotPlane plane, Option<(PhysicalAxis Along, Axis Axis)> track)
            => node with {
                Key = grip.Key,
                Style = node.Style with { Role = node.Style.Role | Some(StyleRole.Handle), States = chosen ? node.Style.States.TryAdd(StyleState.Chosen) : node.Style.States },
                Spoken = node.Spoken.Combine(Accessible.Derived with {
                    Role = track.IsSome ? AccessRole.Slider : AccessRole.Handle,
                    Label = Value.Name,
                    Help = Value.Help,
                    Value = track.Map<AccessValue>(axis => new AccessValue.Ranged(axis.Axis, axis.Along.Of(grip.At))).IfNone(() => new AccessValue.Point(plane, grip.At)),
                    Orientation = track.Map(static axis => axis.Along),
                }),
            };

        // --- [GESTURES]

        internal override Option<Reply> Grasped(Gesture gesture, HitTarget aim)
            => from current in Value.Value.Filter(_ => Value.Settable)
               from frame in aim.Frame
               from reply in gesture switch {
                   Gesture.Press press => Pressing(current, press, aim, frame),
                   Gesture.Scroll or Gesture.Rotate => Moving(current, aim, frame).Bind(tracking => tracking.Began(gesture)),
                   Gesture.Magnify or Gesture.Perform or Gesture.Typed or Gesture.Composing or Gesture.EditText => None,
               }
               select reply;

        internal override Option<Reply> Acted(Gesture gesture, HitTarget aim)
            => from current in Value.Value.Filter(_ => Value.Settable)
               from frame in aim.Frame
               from reply in gesture switch {
                   Gesture.Scroll scroll => Moving(current, aim, frame).Bind(tracking => tracking.Stepped(scroll)),
                   Gesture.Perform perform when Performs(perform.Act, aim) => Commanded(current, perform, aim, frame),
                   Gesture.Perform => None,
                   Gesture.Press or Gesture.Magnify or Gesture.Rotate or Gesture.Typed or Gesture.Composing or Gesture.EditText => None,
               }
               select reply;

        internal override Option<CursorShape> HoverCursor(HitTarget aim, SKPoint at, KeyModifiers modifiers)
            => !Value.Settable || Value.Value.IsNone
                ? None
                : aim.Frame.Bind(frame => HitKey(aim).IsSome
                    ? Some(DragCursor(frame))
                    : Marquee.IsSome && Chosen.Exists(static bound => bound.Settable)
                        ? Some(CursorShape.Crosshair)
                        : Ground | (Grips.Placeable && frame.At(at).IsSome ? Some(DragCursor(frame)) : Option<CursorShape>.None));

        internal override bool Performs(Act act, HitTarget aim)
            => Value.Settable && Value.Value.IsSome && aim.Frame.IsSome && act.SwitchPartially(
                (Drag: this, Aim: aim),
                @default: static (held, action) => action.Toward.IsSome && held.Drag.Nominates(held.Aim),
                increment: static held => held.Drag.Nominates(held.Aim),
                decrement: static held => held.Drag.Nominates(held.Aim),
                reset: static held => held.Drag.Value.Default.IsSome,
                delete: static held => held.Drag.Grips.Removable && (held.Drag.Nominates(held.Aim) || held.Drag.Selected.Lead.IsSome),
                selectAll: static held => held.Drag.Chosen.Exists(static chosen => chosen.Settable));

        internal override bool CanAssign(HitTarget aim)
            => Value.Settable && Value.Value.IsSome && Grips.Assigned.IsSome && Nominates(aim);

        internal override Option<Reply> Assigned(double value, HitTarget aim)
            => (from current in Value.Value
                where double.IsFinite(value) && CanAssign(aim)
                from grip in Aimed(current, aim)
                from assign in Grips.Assigned
                select (current, grip, assign))
                .Bind(held => Stepped(held.current, start => held.assign(start.Value, held.grip.Key, value).Map(next => start with { Value = next })));

        internal override HashSet<Seq<Key>> Offered(LayoutNode owner)
            => toHashSet(owner.Path.Cons(owner.Children.Find(static child => child.View.Key == Some(Key.Slot.Grips))
                .Map(static layer => layer.Children.Map(static grip => grip.Path)).IfNone([])));

        internal override Option<Seq<Key>> Led(LayoutNode layout) => Selected.Lead.Map(lead => layout.Path.Add(Key.Slot.Grips).Add(lead));

        private Option<Reply> Commanded(T current, Gesture.Perform perform, HitTarget aim, PlotFrame frame)
            => perform.Act.SwitchPartially(
                (Drag: this, Current: current, Aim: aim, Frame: frame, perform.Modifiers),
                @default: static (held, act) => act.Toward.Bind(toward => held.Drag.Directed(toward, held.Current, held.Aim, held.Frame, held.Modifiers)),
                increment: static held => held.Drag.Incrementing(held.Current, held.Aim, held.Frame, held.Modifiers, 1),
                decrement: static held => held.Drag.Incrementing(held.Current, held.Aim, held.Frame, held.Modifiers, -1),
                reset: static held => held.Drag.Stepped(held.Current, start => held.Drag.Value.Default.Map(rest => start with { Value = rest })),
                delete: static held => held.Drag.Stepped(held.Current, start => held.Drag.Grips.Removed(start.Value,
                    held.Drag.Removable(held.Current, held.Aim)).Map(changed => Rebuilt(start, changed))),
                selectAll: static held => held.Drag.Chosen.Filter(static chosen => chosen.Settable)
                    .Bind(_ => held.Drag.Stepped(held.Current, start =>
                        Some(start with { Selection = start.Selection.All(held.Drag.Grips.Read(start.Value).Map(static grip => grip.Key)) }))));

        private Option<Reply> Directed(Bearing toward, T current, HitTarget aim, PlotFrame frame, KeyModifiers modifiers) {
            bool scalar = Grips.Incremented.IsSome || frame.Plane.Dimensions.Count is 1;
            PhysicalAxis along = scalar && frame.Plane.Dimensions is [var axis] ? axis.Along : toward.Along;
            int sign = along == toward.Along && frame.Plane is not PlotPlane.Polar
                ? frame.Sign(toward)
                : toward.Along == PhysicalAxis.Vertical ? -toward.Sign : toward.Sign;
            return toward.Granularity.Switch(
                (Drag: this, Current: current, Aim: aim, Frame: frame, Modifiers: modifiers, Scalar: scalar, Along: along, Sign: sign),
                step: static held => held.Scalar ? held.Drag.Incrementing(held.Current, held.Aim, held.Frame, held.Modifiers, held.Sign)
                    : held.Drag.Nudged(held.Current, held.Aim, held.Modifiers,
                        grip => held.Frame.Stepped(grip.At, held.Along, held.Sign, Extent(held.Aim, grip.Key))),
                page: static held => held.Scalar && held.Drag.Grips.Incremented.IsSome ? held.Drag.Adjusting(held.Current, held.Aim, held.Sign, Gear.Coarse)
                    : held.Drag.Nudged(held.Current, held.Aim, held.Modifiers,
                        grip => held.Frame.Stepped(grip.At, held.Along, held.Sign, held.Aim.Owner.Layout.Styled(StyleRole.Grid)[StyleLength.Spacing])),
                end: static held => held.Scalar && held.Drag.Grips.Endpoint.IsSome
                    ? held.Drag.Aimed(held.Current, held.Aim).Bind(grip => held.Drag.Stepped(held.Current, start => held.Drag.Grips.Endpoint
                        .Bind(move => move(start.Value, grip.Key, held.Sign)).Map(value => start with { Value = value })))
                    : held.Drag.Nudged(held.Current, held.Aim, held.Modifiers, grip => held.Frame.Ended(grip.At, held.Along, held.Sign)));
        }

        // --- [TRACKING]

        private Tracking<DragState> Tracking(DragState origin, CursorShape cursor)
            => new(origin,
                Seq(Tracking<DragState>.Observe(static held => held.Value, Value.Write))
                + Chosen.Filter(static chosen => chosen.Settable)
                    .Map(static chosen => Tracking<DragState>.Observe(static held => held.Selection, chosen.Write)).ToSeq(),
                cursor) {
                Detent = static held => held.Detent,
            };

        private DragState Origin(T current) => new(current, Selected);

        private Option<Reply> Stepped(T current, Func<DragState, Option<DragState>> next)
            => Tracking(Origin(current), CursorShape.Default).Stepped(next);

        private Tracking<DragState> Pressed(T current, CursorShape cursor,
            Func<DragState, Gesture.Press, DragState> step)
            => Tracking(Origin(current), cursor) with { Step = (start, gesture) => gesture is Gesture.Press press ? Some(step(start, press)) : None };

        private Option<Reply> Pressing(T current, Gesture.Press press, HitTarget aim, PlotFrame frame)
            => HitKey(aim).Match(
                Some: key => ((from rest in Value.Default.Filter(_ => press.Clicks >= 2)
                               from grip in Grips.Read(rest).Find(grip => grip.Key == key)
                               select Pressed(current, DragCursor(frame), (start, _) => Moved(start, [grip], press.Modifiers)))
                    || Some(Dragging(DragCursor(frame), current, current, key, aim, frame))).Bind(tracking => tracking.Began(press)),
                None: () => Value.Default.Filter(_ => press.Clicks >= 2)
                    .Bind(rest => Pressed(current, Ground.IfNone(DragCursor(frame)), (start, _) => start with { Value = rest }).Began(press))
                    || (from marquee in Marquee
                        from chosen in Chosen.Filter(static bound => bound.Settable)
                        from reply in Enclosing(current, marquee, chosen, frame).Began(press)
                        select reply)
                    || (from target in frame.At(press.From)
                        from placed in Grips.Placed(current, target, Nearest(Grips.Read(current), target, frame))
                        from reply in Dragging(Ground.IfNone(DragCursor(frame)), current, placed.Value, placed.Key, aim, frame).Began(press)
                        select reply));

        private Tracking<(Selection Selection, Option<Figure> Outline)> Enclosing(T current, Marquee marquee, Bound<Selection> chosen, PlotFrame frame) {
            Seq<Grip> read = Grips.Read(current).Strict();
            Seq<Key> keys = read.Map(static grip => grip.Key).Strict();
            Seq<(Key Key, SKRect Frame)> tiles = toSeq(read.Zip(frame.Points(read.Map(static grip => grip.At)),
                static (grip, at) => (grip.Key, SKRect.Create(at, SKSize.Empty)))).Strict();
            (Selection Selection, Option<Figure> Outline) origin = (Selected, None);
            return new(origin, [Tracking<(Selection Selection, Option<Figure> Outline)>.Observe(static held => held.Selection, chosen.Write)], CursorShape.Crosshair) {
                Step = (start, gesture) => gesture is Gesture.Press press
                    ? Some((marquee.Enclosed(start.Selection, keys, press, tiles), marquee.Outlined(frame, press)))
                    : None,
                Preview = static held => held.Outline,
            };
        }

        private Tracking<DragState> Dragging(CursorShape cursor, T current, T grasped, Key key, HitTarget aim, PlotFrame frame) {
            Seq<Grip> read = Grips.Read(grasped).Strict();
            Seq<Key> keys = read.Map(static grip => grip.Key).Strict();
            Seq<Vector2> stops = (Detents + Value.Default.Map(Grips.Read).IfNone([]).Map(static grip => grip.At)).Distinct().Strict();
            float reach = Style(aim, key)[StyleLength.Reach];
            float extent = Extent(aim, key);
            return Tracking(Origin(current), cursor) with {
                Advance = Some<Func<DragState, DragState, Gesture, Option<DragState>>>((origin, last, gesture) =>
                    gesture is Gesture.Press press ? Some(MovedAt(origin, last, press)) : None),
            };

            DragState MovedAt(DragState origin, DragState last, Gesture.Press press) {
                Option<T> spread = press.Scrolled.Y is not 0f && extent > 0f ? Grips.Spread(grasped, key, press.Scrolled.Y / extent) : None;
                DragState start = origin with {
                    Value = spread.IfNone(grasped),
                    Selection = origin.Selection.Pressed(keys, key, press.Modifiers, press.Clicked),
                };
                return press.Dragged.IsNone ? start : Dragged(start with { Motion = Segment(last.Motion, press, frame) },
                    press, key, spread.Map(Grips.Read).IfNone(read), aim, frame, stops, reach);
            }
        }

        private DragState Dragged(
            DragState start, Gesture.Press press, Key key,
            Seq<Grip> read, HitTarget aim, PlotFrame frame, Seq<Vector2> stops, float reach) {
            Vector2 travel = start.Motion.Map(static segment => segment.Travel).IfNone(Vector2.Zero);
            bool group = start.Selection.Holds(key);
            (Seq<Grip> moving, Seq<Grip> still) = read.Partition(grip => group ? start.Selection.Holds(grip.Key) : grip.Key == key);
            bool snap = !press.Bypasses && press.Modifiers.HasFlag(KeyModifiers.Shift) != Snaps;
            float spacing = snap ? aim.Owner.Layout.Styled(StyleRole.Grid)[StyleLength.Spacing] : 0f;
            Seq<Grip> targets = moving.Map(grip => {
                Vector2 at = frame.Plane.Constrained(grip.At + travel);
                return grip with { At = snap ? frame.Plane.Dimensions.Fold(at, (held, free) => frame.Stepped(held, free.Along, 0, spacing)) : at };
            }).Strict();
            Seq<Vector2> detents = stops + still.Map(static grip => grip.At);
            Option<Vector2> detent = !press.Bypasses && targets is [var only]
                ? frame.Nearest(only.At, detents, reach).Bind(index => detents.At(index))
                : None;
            return (Grips.DraggedOut && !SKRect.Inflate(frame.Box, reach, reach).Contains(press.At) ? Grips.Removed(start.Value, [key]) : None)
                .Map(changed => Rebuilt(start, changed))
                .IfNone(() => Moved(start, detent.Map(to => targets.Map(target => target with { At = to })).IfNone(targets), press.Modifiers) with { Detent = detent });
        }

        private TravelSegment Segment(Option<TravelSegment> previous, Gesture.Press press, PlotFrame frame) {
            float gear = press.Bypasses ? Fine.Map(static fine => (float)fine).IfNone((float)Gear.Fine.Factor) : 1f;
            (SKPoint anchor, Vector2 offset) = previous.Match(
                Some: segment => gear == segment.Factor ? (segment.From, segment.Offset) : (segment.To, segment.Travel),
                None: () => (press.From, Vector2.Zero));
            Vector2 delta = (Vector2)(press.At - anchor);
            Vector2 travelled = (Travel.Map(move => move((Vector2)(press.At - press.From)) - move((Vector2)(anchor - press.From)))
                || Gearing.Map(gearing => frame.Plane.Dimensions.Fold(Vector2.Zero,
                    (moved, axis) => axis.Along.With(moved, axis.Along.Of(delta) * gearing * frame.Sign(axis.Along)))))
                .IfNone(() => frame.Delta(anchor, press.At).IfNone(Vector2.Zero));
            return new(anchor, press.At, gear, offset, offset + gear * travelled);
        }

        private DragState Moved(DragState start, Seq<Grip> targets, KeyModifiers modifiers)
            => Rebuilt(start, Grips.Moved(start.Value, targets, modifiers));

        private Option<Tracking<DragState>> Moving(T current, HitTarget aim, PlotFrame frame)
            => from grip in Aimed(current, aim)
               where !aim.Owner.Path.Init.Inits.Exists(prefix => aim.Tree.Index.Find(prefix).Exists(static node => node.View.Behavior.Part.Exists(static part => part is Navigate)))
               select Tracking(Origin(current), DragCursor(frame)) with {
                   Step = (start, gesture) => gesture switch {
                       Gesture.Scroll scroll => Some(Scrolled(start, grip, scroll, frame, Extent(aim, grip.Key))),
                       Gesture.Rotate rotate => frame.Plane.Rotated(grip.At, rotate.Rotation).Map(to => Moved(start, [grip with { At = to }], rotate.Modifiers)),
                       Gesture.Press or Gesture.Magnify or Gesture.Perform or Gesture.Typed or Gesture.Composing or Gesture.EditText => None,
                   },
               };

        private DragState Scrolled(
            DragState start, Grip grip, Gesture.Scroll scroll, PlotFrame frame, float notch) {
            Seq<(PhysicalAxis Along, Axis Axis)> axes = frame.Plane.Dimensions;
            Vector2 delta = scroll.DeviceDelta;
            Option<PhysicalAxis> deviceAxis = axes.Count is 1 ? Some(scroll.Along) : None;
            return Grips.Incremented.Match(
                Some: MovedSteps,
                None: () => notch > 0f
                ? axes.Map(free => (free.Along, Count: short.CreateSaturating(deviceAxis.IfNone(free.Along).Of(delta) / notch)))
                    .Filter(static step => step.Count is not 0)
                    .Strict() switch {
                        [] => start,
                        var steps => Moved(start, [grip with { At = steps.Fold(grip.At, (moved, step) => frame.Stepped(moved, step.Along, step.Count, notch)) }], scroll.Modifiers),
                    }
                : start);

            DragState MovedSteps(Func<T, Key, int, Gear, Option<T>> move) {
                PhysicalAxis device = scroll.Along;
                float distance = (device == PhysicalAxis.Horizontal ? 1f : -1f) * device.Of(delta);
                int steps = !float.IsFinite(distance) ? 0
                    : scroll.Precise ? notch > 0f ? short.CreateSaturating(distance / notch) : 0
                    : float.Sign(distance);
                return steps is 0 ? start
                    : move(start.Value, grip.Key, steps, Gear.Adjusting(scroll.Modifiers))
                        .Map(value => start with { Value = value }).IfNone(start);
            }
        }

        private Option<Reply> Nudged(T current, HitTarget aim, KeyModifiers modifiers, Func<Grip, Vector2> move)
            => Aimed(current, aim).Bind(grip => Stepped(current, start => Some(Moved(start, [grip with { At = move(grip) }], modifiers))));

        private Option<Reply> Incrementing(T current, HitTarget aim, PlotFrame frame, KeyModifiers modifiers, int sign)
            => Grips.Incremented.IsSome ? Adjusting(current, aim, sign, Gear.Adjusting(modifiers))
                : Nudged(current, aim, modifiers, grip => frame.Stepped(grip.At,
                    frame.Plane.Dimensions is [var axis] ? axis.Along : PhysicalAxis.Horizontal, sign, Extent(aim, grip.Key)));

        private Option<Reply> Adjusting(T current, HitTarget aim, int sign, Gear gear)
            => Aimed(current, aim).Bind(grip => Stepped(current, start =>
                Grips.Incremented.Bind(move => move(start.Value, grip.Key, sign, gear)).Map(value => start with { Value = value })));

        // --- [READS]

        private readonly record struct DragState(T Value, Selection Selection, Option<Vector2> Detent = default) {
            internal Option<TravelSegment> Motion { get; init; }
        }

        private readonly record struct TravelSegment(SKPoint From, SKPoint To, float Factor, Vector2 Offset, Vector2 Travel);

        private static DragState Rebuilt(DragState start, (T Value, HashMap<Key, Option<Key>> Renames) changed)
            => start with { Value = changed.Value, Selection = start.Selection.Renamed(changed.Renames) };

        private Seq<Key> Removable(T current, HitTarget aim)
            => Grips.Read(current).Map(static grip => grip.Key).Filter(Selected.Holds) switch {
                { IsEmpty: true } => Aimed(current, aim).Map(static grip => grip.Key).ToSeq(),
                var chosen => chosen,
            };

        private static Seq<Key> Layer(HitTarget aim) => aim.Owner.Layout.Path.Add(Key.Slot.Grips);

        private static RoleStyle Style(HitTarget aim, Key key) => aim.Tree.Index.Find(Layer(aim).Add(key)).Map(static node => node.Style).IfNone(() => aim.Owner.Layout.Styled(StyleRole.Handle));

        private static float Extent(HitTarget aim, Key key) => Style(aim, key)[StyleLength.Extent];

        private static Option<Key> HitKey(HitTarget aim) {
            Seq<Key> layer = Layer(aim);
            return aim.Hit.StartsWith(layer) ? aim.Hit.At(layer.Count) : None;
        }

        private bool Nominates(HitTarget aim)
            => (HitKey(aim) || Selected.Lead).Match(
                Some: key => aim.Tree.Index.ContainsKey(Layer(aim).Add(key)),
                None: () => aim.Tree.Index.Find(Layer(aim)).Exists(static handles => handles.Children.Count is 1));

        private static CursorShape DragCursor(PlotFrame frame) => frame.Plane is PlotPlane.Track track ? CursorShape.Resizing(track.Along) : CursorShape.Move;

        private Option<Grip> Aimed(T current, HitTarget aim) {
            Seq<Grip> read = Grips.Read(current);
            return (HitKey(aim) || Selected.Lead).Match(
                Some: key => read.Find(grip => grip.Key == key),
                None: () => read is [var only] ? Some(only) : None);
        }

        private static Option<Key> Nearest(Seq<Grip> read, Vector2 target, PlotFrame frame)
            => frame.Nearest(target, read.Map(static grip => grip.At), float.PositiveInfinity).Bind(index => read.At(index)).Map(static grip => grip.Key);
    }
}
