using System.Numerics;
using LanguageExt.ClassInstances;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Interactions;

// --- [TYPES] ---------------------------------------------------------------------------

public closed partial record Interaction {
    public abstract record Drag : Interaction {
        public Option<Func<SKRect, IO<Unit>>> Activated { get; init; }
        public bool Arranges { get; init; }

        internal abstract bool RecordsTrail { get; }

        private protected Drag() { }

        public abstract View Drawn(PlotPlane plane, params Seq<View> ground);

        internal abstract Option<Reply> Grasped(Gesture gesture, HitTarget aim);

        internal abstract Option<Reply> Acted(Gesture gesture, HitTarget aim);

        internal abstract bool Performs(InputAction act, HitTarget aim);

        internal abstract bool CanAssign(HitTarget aim);

        internal abstract Option<Reply> Assigned(double value, HitTarget aim);

        internal abstract HashSet<Seq<Key>> Offered(LayoutNode owner);

        internal abstract Option<Seq<Key>> Led(LayoutNode layout);

        internal abstract Option<CursorShape> HoverCursor(HitTarget aim, SKPoint at);
    }

    public sealed record Drag<T>(Bound<T> Value, Grips<T> Grips) : Drag where T : notnull {
        private readonly record struct DragState(T Value, Selection Selection, Option<Vector2> Detent = default) {
            internal DragMotion Motion { get; init; }
            internal Option<Figure> Outline { get; init; }
        }

        private readonly record struct DragMotion(Option<SKPoint> At, SKPoint Anchor, double Rate, (double X, double Y) Offset, Vector2 Delta) {
            internal (double X, double Y) Travel => (Offset.X + Rate * Delta.X, Offset.Y + Rate * Delta.Y);
        }

        public Option<Bound<Selection>> Chosen { get; init; }
        public Option<Marquee> Marquee { get; init; }
        public Option<CursorShape> Ground { get; init; }
        public Func<Key, Vector2, View> Face { get; init; } = static (_, _) => new View.Layers { Style = StyleRole.Handle };
        public Option<float> Ratio { get; init; }
        public Option<Factor> Fine { get; init; }
        public Func<Key, Option<Vector2>> Span { get; init; } = static _ => None;
        public bool Snaps { get; init; }
        public Seq<Vector2> Detents { get; init; } = [];
        public Option<Func<Vector2, Vector2>> Travel { get; init; }

        private Selection Selected => Selection.Of(Chosen);

        internal override bool RecordsTrail => Marquee.Exists(static marquee => marquee == Interactions.Marquee.Lasso) && Chosen.Exists(static chosen => chosen.Settable);

        // --- [DRAWING]

        public override View Drawn(PlotPlane plane, params Seq<View> ground) {
            HashSet<Key> selected = toHashSet(Selected.Ordered);
            Option<(PhysicalAxis Along, Axis Axis)> axis = plane.Dimensions is [var only] ? Some(only) : None;
            View handles = new View.Plotted(plane, Value.Value.Map(Grips.Read).IfNone([]).Map(grip => new Positioned(grip.At,
                Spoken(Changed(Face(grip.Key, grip.At)), grip, selected.Contains(grip.Key), plane, axis)) {
                Span = Span(grip.Key),
            })) { Key = Slots.Grips }.Grown();
            return new View.Plotted(plane, ground.Map(node => new Positioned(plane.Center, Changed(node))).Add(new Positioned(plane.Center, handles))) {
                Behavior = Behavior.None with { Interaction = Value.Settable ? Some<Interaction>(this) : None },
                Style = ElementStyle.None with { States = Value.Settable ? [] : [StyleState.Disabled] },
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
                   Gesture.Magnify or Gesture.Perform or Gesture.Text or Gesture.EditText => None,
               }
               select reply;

        internal override Option<Reply> Acted(Gesture gesture, HitTarget aim)
            => from current in Value.Value.Filter(_ => Value.Settable)
               from frame in aim.Frame
               from reply in gesture switch {
                   Gesture.Scroll or Gesture.Rotate => Moving(current, aim, frame).Bind(tracking => tracking.Stepped(gesture)),
                   Gesture.Perform perform => Commanded(current, perform, aim, frame),
                   Gesture.Press or Gesture.Magnify or Gesture.Text or Gesture.EditText => None,
               }
               select reply;

        internal override Option<CursorShape> HoverCursor(HitTarget aim, SKPoint at)
            => !Value.Settable || Value.Value.IsNone
                ? None
                : aim.Frame.Bind(frame => HitKey(aim).IsSome
                    ? Some(DragCursor(frame))
                    : Marquee.IsSome && Chosen.Exists(static bound => bound.Settable)
                        ? Some(CursorShape.Crosshair)
                        : Ground | (Grips.Placed.IsSome && frame.At(at).IsSome ? Some(DragCursor(frame)) : Option<CursorShape>.None));

        internal override bool Performs(InputAction act, HitTarget aim)
            => Value.Settable && aim.Frame.IsSome && Value.Value.Exists(current => act == InputAction.Reset ? Value.Default.Exists(rest => !EqDefault<T>.Equals(rest, current))
                : act == InputAction.Delete ? Grips.Removed.IsSome && !Removable(current, aim).IsEmpty
                : act == InputAction.SelectAll ? Chosen.Exists(static chosen => chosen.Settable)
                : (act.Toward.IsSome || act == InputAction.Increment || act == InputAction.Decrement) && Aimed(current, aim).IsSome);

        internal override bool CanAssign(HitTarget aim)
            => Value.Settable && Grips.Assigned.IsSome && Value.Value.Exists(current => Aimed(current, aim).IsSome);

        internal override Option<Reply> Assigned(double value, HitTarget aim)
            => (from current in Value.Value
                where double.IsFinite(value) && Value.Settable
                from grip in Aimed(current, aim)
                from assign in Grips.Assigned
                select (current, grip, assign))
                .Bind(held => Stepped(held.current, start => held.assign(start.Value, held.grip.Key, value).Map(next => start with { Value = next })));

        internal override HashSet<Seq<Key>> Offered(LayoutNode owner)
            => toHashSet(owner.Path.Cons(owner.Children.Find(static child => child.View.Key == Some(Slots.Grips))
                .Map(static layer => layer.Children.Map(static grip => grip.Path)).IfNone([])));

        internal override Option<Seq<Key>> Led(LayoutNode layout) => Selected.Lead.Map(lead => layout.Path.Add(Slots.Grips).Add(lead));

        private Option<Reply> Commanded(T current, Gesture.Perform perform, HitTarget aim, PlotFrame frame)
            => perform.Action.SwitchPartially(
                (Drag: this, Current: current, Aim: aim, Frame: frame, Modifiers: perform.Convention.Normalize(perform.Modifiers)),
                @default: static (held, act) => act.Toward.Bind(toward => held.Drag.Directed(toward, held.Current, held.Aim, held.Frame, held.Modifiers)),
                increment: static held => held.Drag.Incrementing(held.Current, held.Aim, held.Frame, held.Modifiers, 1),
                decrement: static held => held.Drag.Incrementing(held.Current, held.Aim, held.Frame, held.Modifiers, -1),
                reset: static held => held.Drag.Stepped(held.Current, start => held.Drag.Value.Default.Map(rest => start with { Value = rest })),
                delete: static held => held.Drag.Removable(held.Current, held.Aim) is { IsEmpty: false } keys
                    ? held.Drag.Stepped(held.Current, start => held.Drag.Grips.Removed.Bind(remove => remove(start.Value, keys)).Map(changed => Rebuilt(start, changed))) : None,
                selectAll: static held => held.Drag.Chosen.Filter(static chosen => chosen.Settable)
                    .Bind(_ => held.Drag.Stepped(held.Current, start =>
                        Some(start with { Selection = start.Selection.All(held.Drag.Grips.Read(start.Value).Map(static grip => grip.Key)) }))));

        private Option<Reply> Directed(Bearing toward, T current, HitTarget aim, PlotFrame frame, KeyModifiers modifiers) {
            Option<(PhysicalAxis Along, Axis Axis)> axis = frame.Plane.Dimensions is [var only] ? Some(only) : None;
            PhysicalAxis along = axis.Map(static track => track.Along).IfNone(toward.Along);
            SKPoint direction = frame.Matrix.MapVector(along.With(Vector2.Zero, 1f));
            PhysicalAxis dominant = float.Abs(direction.X) >= float.Abs(direction.Y) ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical;
            bool mapped = toward.Along == dominant && frame.Plane is not PlotPlane.Polar;
            int fractionSign = mapped ? toward.Sign * float.Sign(InputCoordinates.Finite(toward.Along.Of(direction)))
                : toward.Along == PhysicalAxis.Vertical ? -toward.Sign : toward.Sign;
            int valueSign = mapped ? axis.Map(track => fractionSign * MathF.Sign(track.Axis.Domain.Span)).IfNone(fractionSign) : fractionSign;
            StepSize adjusted = modifiers.StepSize;
            StepSize size = toward.Granularity == Granularity.Page && adjusted == StepSize.Normal ? StepSize.Coarse : adjusted;
            return fractionSign is 0 ? None : Aimed(current, aim).Bind(grip => Stepped(current, start =>
                toward.Granularity.Distance(Extent(aim, grip.Key), aim.Owner.Layout.Styled(StyleRole.Grid)[LengthProperty.Spacing]).Match(
                    Some: distance => Grips.Incremented.Match(Some: move => move(start.Value, grip.Key, valueSign, size, modifiers).Map(value => start with { Value = value }),
                        None: () => Some(Moved(start, [grip with { At = frame.Stepped(grip.At, along, fractionSign, distance * (float)adjusted.Factor) }], modifiers))),
                    None: () => (axis.IsSome || Grips.Incremented.IsSome ? Grips.Endpoint : None).Match(
                        Some: move => move(start.Value, grip.Key, valueSign).Map(value => start with { Value = value }),
                        None: () => Some(Moved(start, [grip with { At = frame.Ended(grip.At, along, fractionSign) }], modifiers))))));
        }

        // --- [TRACKING]

        private Tracking<DragState> Tracking(DragState origin, CursorShape cursor)
            => new(origin,
                Seq(Tracking<DragState>.Observe(static held => held.Value, Value.Write))
                + Chosen.Filter(static chosen => chosen.Settable)
                    .Map(static chosen => Tracking<DragState>.Observe(static held => held.Selection, chosen.Write)).ToSeq(),
                cursor) {
                Detent = static held => held.Detent,
                Preview = static held => held.Outline,
            };

        private DragState Origin(T current) => new(current, Selected);

        private Option<Reply> Stepped(T current, Func<DragState, Option<DragState>> next)
            => Tracking(Origin(current), CursorShape.Default).Stepped(next);

        private Tracking<DragState> Pressed(T current, CursorShape cursor,
            Func<DragState, Gesture.Press, DragState> step)
            => Tracking(Origin(current), cursor) with { Step = (start, _, gesture) => gesture is Gesture.Press press ? Some(step(start, press)) : None };

        private Option<Reply> Pressing(T current, Gesture.Press press, HitTarget aim, PlotFrame frame)
            => HitKey(aim).Match(
                Some: key => ((from rest in Value.Default.Filter(_ => press.Clicks >= 2)
                               from grip in Grips.Read(rest).Find(grip => grip.Key == key)
                               select Pressed(current, DragCursor(frame), (start, _) => Moved(start, [grip], press.Modifiers)))
                    || Some(Dragging(DragCursor(frame), current, current, key, press, aim, frame))).Bind(tracking => tracking.Began(press)),
                None: () => (Marquee, press.Clicks) switch {
                    ( { IsSome: true }, < 2) => Enclosed(current, press, aim, frame),
                    ( { IsSome: true }, _) => Placed(current, press, aim, frame) || Restored(current, press, frame) || Enclosed(current, press, aim, frame),
                    (_, < 2) => Placed(current, press, aim, frame),
                    _ => Restored(current, press, frame) || Placed(current, press, aim, frame),
                });

        private Option<Reply> Placed(T current, Gesture.Press press, HitTarget aim, PlotFrame frame)
            => from target in frame.At(press.From)
               from place in Grips.Placed
               from placed in place(current, target, Nearest(Grips.Read(current), target, frame), press.Modifiers)
               from reply in Dragging(Ground.IfNone(DragCursor(frame)), current, placed.Value, placed.Key, press, aim, frame).Began(press)
               select reply;

        private Option<Reply> Restored(T current, Gesture.Press press, PlotFrame frame)
            => Value.Default.Bind(rest => Pressed(current, Ground.IfNone(DragCursor(frame)), (start, _) => start with { Value = rest }).Began(press));

        private Option<Reply> Enclosed(T current, Gesture.Press press, HitTarget aim, PlotFrame frame)
            => from marquee in Marquee
               where Chosen.Exists(static bound => bound.Settable)
               from reply in Enclosing(current, marquee, aim, frame).Began(press)
               select reply;

        private Tracking<DragState> Enclosing(T current, Marquee marquee, HitTarget aim, PlotFrame frame) {
            Seq<Grip> read = Grips.Read(current).Strict();
            Seq<Key> keys = read.Map(static grip => grip.Key).Strict();
            Seq<Key> layer = Layer(aim);
            Seq<(Key Key, SKRect Frame)> tiles = toSeq(read.Zip(frame.Points(read.Map(static grip => grip.At)),
                (grip, at) => (grip.Key, aim.Tree.Frame(layer.Add(grip.Key)).IfNone(() => SKRect.Create(at, SKSize.Empty))))).Strict();
            return Pressed(current, CursorShape.Crosshair, (start, press) => {
                (Selection selected, Option<Figure> outline) = marquee.Enclosed(start.Selection, keys, press, tiles, Some(frame));
                return start with { Selection = selected, Outline = outline };
            });
        }

        private Tracking<DragState> Dragging(CursorShape cursor, T current, T grasped, Key key, Gesture.Press began, HitTarget aim, PlotFrame frame) {
            Seq<Grip> read = Grips.Read(grasped).Strict();
            Seq<Key> keys = read.Map(static grip => grip.Key).Strict();
            Seq<Vector2> stops = (Detents + Value.Default.Map(Grips.Read).IfNone([]).Map(static grip => grip.At)).Distinct().Strict();
            float reach = Style(aim, key)[LengthProperty.Reach];
            float extent = Extent(aim, key);
            DragState initial = Origin(current);
            bool wraps = Travel.IsNone && Ratio.IsNone && frame.Plane.Dimensions.Exists(static axis => Periodic(axis.Axis));
            KeyModifiers chosen = began.Convention.Normalize(began.Modifiers);
            Selection clicked = initial.Selection.Pressed(keys, key, chosen, clicked: true);
            Selection selected = initial.Selection.Pressed(keys, key, chosen, clicked: false);
            return Tracking(initial, cursor) with {
                Step = (origin, last, gesture) => gesture is Gesture.Press press ? Some(MovedAt(origin, last, press)) : None,
            };

            static bool Periodic(Axis axis) => axis is Axis.Periodic || (axis is Axis.Aligned aligned && Periodic(aligned.Basis));

            DragState MovedAt(DragState origin, DragState last, Gesture.Press press) {
                Option<T> spread = press.Scrolled.Y is not 0f && extent > 0f ? Grips.Spread(grasped, key, press.Scrolled.Y / extent) : None;
                DragState start = origin with {
                    Value = spread.IfNone(grasped),
                    Selection = press.Clicked ? clicked : selected,
                };
                return press.Dragged.IsNone ? start : Dragged(start with { Motion = Travelled(last.Motion, press, frame, wraps) },
                    press, key, spread.Map(Grips.Read).IfNone(read), aim, frame, stops, reach);
            }
        }

        private DragState Dragged(
            DragState start, Gesture.Press press, Key key,
            Seq<Grip> read, HitTarget aim, PlotFrame frame, Seq<Vector2> stops, float reach) {
            (double x, double y) = start.Motion.Travel;
            Vector2 travel = new(float.CreateSaturating(x), float.CreateSaturating(y));
            HashSet<Key> cohort = start.Selection.Holds(key) ? toHashSet(start.Selection.Ordered) : [key];
            Seq<Grip> moving = read.Filter(grip => cohort.Contains(grip.Key)).Strict();
            bool snap = travel != Vector2.Zero && !press.Bypasses && press.Modifiers.HasFlag(KeyModifiers.Shift) != Snaps;
            float spacing = snap ? aim.Owner.Layout.Styled(StyleRole.Grid)[LengthProperty.Spacing] : 0f;
            Seq<(PhysicalAxis Along, Axis Axis)> axes = frame.Plane.Dimensions;
            Seq<Grip> targets = moving switch {
                [var lead] => [lead with { At = Aligned(lead.At + travel) }],
                [] => [],
                _ => Grouped(),
            };
            Seq<Vector2> detents = stops + read.Filter(grip => !cohort.Contains(grip.Key)).Map(static grip => grip.At);
            Option<Vector2> detent = travel != Vector2.Zero && !press.Bypasses && targets is [var only]
                ? frame.Nearest(only.At, detents, reach).Bind(index => detents.At(index))
                : None;
            return (Grips.DraggedOut && !SKRect.Inflate(frame.Box, reach, reach).Contains(press.At)
                    ? Grips.Removed.Bind(remove => remove(start.Value, moving.Map(static grip => grip.Key)))
                    : None)
                .Map(changed => Rebuilt(start, changed))
                .IfNone(() => travel == Vector2.Zero ? start
                    : Moved(start, detent.Map(to => targets.Map(target => target with { At = to })).IfNone(targets), press.Modifiers) with { Detent = detent });

            Vector2 Aligned(Vector2 point) {
                Vector2 at = frame.Plane.Constrained(point);
                return snap ? axes.Fold(at, (held, axis) => frame.Stepped(held, axis.Along, 0, spacing)) : at;
            }

            Seq<Grip> Grouped() {
                (Vector2 low, Vector2 high) = moving.Fold((Low: new Vector2(float.PositiveInfinity), High: new Vector2(float.NegativeInfinity)),
                    static (held, grip) => (Vector2.Min(held.Low, grip.At), Vector2.Max(held.High, grip.At)));
                Vector2 placed = Bounded(travel);
                Vector2 lead = moving.Find(grip => grip.Key == key).Map(static grip => grip.At).IfNone(low) + placed;
                Vector2 offset = snap ? Bounded(placed + (Aligned(lead) - lead)) : placed;
                return moving.Map(grip => grip with { At = frame.Plane.Constrained(grip.At + offset) }).Strict();

                Vector2 Bounded(Vector2 by) => axes.Fold(by, (held, axis) => axis.Along.Of(held) switch {
                    0f => held,
                    var delta => axis.Along.With(held, Kept(axis, delta)),
                });

                float Kept((PhysicalAxis Along, Axis Axis) axis, float delta) {
                    float end = axis.Along.Of(delta > 0f ? high : low);
                    return axis.Axis.Constrained(end + delta) - end;
                }
            }
        }

        private DragMotion Travelled(DragMotion previous, Gesture.Press press, PlotFrame frame, bool wraps) {
            double rate = press.Bypasses ? Fine.Map(static fine => (double)(float)fine).IfNone(StepSize.Fine.Factor) : 1d;
            (SKPoint anchor, (double X, double Y) offset) = previous.At.Match(
                Some: at => !wraps && rate == previous.Rate ? (previous.Anchor, previous.Offset) : (at, previous.Travel),
                None: () => (press.From, (0d, 0d)));
            Vector2 delta = anchor == press.At ? Vector2.Zero : InputCoordinates.Finite((Travel.Map(move => move(press.At - press.From) - move(anchor - press.From))
                    || (from ratio in Ratio
                        from inverse in frame.Matrix.Inverse
                        let relative = inverse.MapPoint(press.At) - inverse.MapPoint(anchor)
                        select frame.Plane.Dimensions.Fold(Vector2.Zero, (held, axis) => axis.Along.With(held, axis.Along.Of(relative) * frame.Pixels(axis.Along) * ratio))))
                .IfNone(() => frame.Delta(anchor, press.At).IfNone(Vector2.Zero)));
            return new(press.At, anchor, rate, offset, delta);
        }

        private DragState Moved(DragState start, Seq<Grip> targets, KeyModifiers modifiers)
            => Rebuilt(start, Grips.Moved(start.Value, targets, modifiers));

        private Option<Tracking<DragState>> Moving(T current, HitTarget aim, PlotFrame frame)
            => from grip in Aimed(current, aim)
               where !aim.Owner.Path.Init.Inits.Exists(prefix => aim.Tree.Index.Find(prefix).Exists(static node => node.View.Behavior.Interaction.Exists(static part => part is Navigate)))
               select Tracking(Origin(current), DragCursor(frame)) with {
                   Step = (start, _, gesture) => gesture switch {
                       Gesture.Scroll scroll => Scrolled(start, grip, scroll, frame, Extent(aim, grip.Key)),
                       Gesture.Rotate rotate => frame.Plane.Rotated(grip.At, rotate.Rotation).Map(to => Moved(start, [grip with { At = to }], rotate.Modifiers)),
                       Gesture.Press or Gesture.Magnify or Gesture.Perform or Gesture.Text or Gesture.EditText => None,
                   },
               };

        private Option<DragState> Scrolled(DragState start, Grip grip, Gesture.Scroll scroll, PlotFrame frame, float notch) {
            Vector2 delta = scroll.DeviceDelta;
            KeyModifiers modifiers = scroll.Convention.Normalize(scroll.Modifiers);
            StepSize size = modifiers.StepSize;
            return delta == Vector2.Zero ? Some(start) : Grips.Incremented.Match(Some: move => Steps(scroll.Along) switch {
                0 => Some(start),
                var steps => move(start.Value, grip.Key, steps, size, modifiers).Map(value => start with { Value = value }),
            }, None: () => scroll.Precise ? Followed() : Notched());

            int Steps(PhysicalAxis source) {
                float distance = (source == PhysicalAxis.Horizontal ? 1f : -1f) * source.Of(delta);
                return scroll.Precise ? notch > 0f ? int.CreateSaturating(distance / notch) : 0 : float.Sign(distance);
            }

            Option<DragState> Followed() {
                Vector2 offset = frame.Plane.Dimensions is [var axis]
                    ? axis.Along.With(Vector2.Zero, (axis.Along == scroll.Along ? 1f : -1f) * scroll.Along.Of(delta)) : delta;
                SKPoint at = frame.Point(grip.At);
                return frame.Delta(at, at + (SKPoint)(offset * (float)size.Factor))
                    .Map(travel => Placed(frame.Plane.Constrained(grip.At + travel)));
            }

            Option<DragState> Notched()
                => notch > 0f ? Some(Placed((frame.Plane.Dimensions is [var only]
                    ? Seq((only.Along, Count: Steps(scroll.Along))) : frame.Plane.Dimensions.Map(axis => (axis.Along, Count: Steps(axis.Along))))
                    .Fold(grip.At, (moved, step) => step.Count is 0 ? moved : frame.Stepped(moved, step.Along, step.Count, notch * (float)size.Factor)))) : None;

            DragState Placed(Vector2 at) => at == grip.At ? start : Moved(start, [grip with { At = at }], modifiers);
        }

        private Option<Reply> Incrementing(T current, HitTarget aim, PlotFrame frame, KeyModifiers modifiers, int sign) {
            StepSize size = modifiers.StepSize;
            return Aimed(current, aim).Bind(grip => Stepped(current, start => Grips.Incremented.Match(
                Some: move => move(start.Value, grip.Key, sign, size, modifiers).Map(value => start with { Value = value }),
                None: () => {
                    float distance = Extent(aim, grip.Key) * (float)size.Factor;
                    Vector2 to = frame.Plane.Dimensions is [var axis]
                        ? frame.Stepped(grip.At, axis.Along, sign * MathF.Sign(axis.Axis.Domain.Span), distance)
                        : frame.Stepped(grip.At, PhysicalAxis.Horizontal, sign, distance);
                    return Some(Moved(start, [grip with { At = to }], modifiers));
                })));
        }

        // --- [READS]

        private static DragState Rebuilt(DragState start, (T Value, HashMap<Key, Option<Key>> Renames) changed)
            => start with { Value = changed.Value, Selection = start.Selection.Renamed(changed.Renames) };

        private Seq<Key> Removable(T current, HitTarget aim)
            => Grips.Read(current).Map(static grip => grip.Key).Filter(Selected.Holds) switch {
                { IsEmpty: true } => Aimed(current, aim).Map(static grip => grip.Key).ToSeq(),
                var chosen => chosen,
            };

        private static Seq<Key> Layer(HitTarget aim) => aim.Owner.Layout.Path.Add(Slots.Grips);

        private static RoleStyle Style(HitTarget aim, Key key) => aim.Tree.Index.Find(Layer(aim).Add(key)).Map(static node => node.Style).IfNone(() => aim.Owner.Layout.Styled(StyleRole.Handle));

        private static float Extent(HitTarget aim, Key key) => Style(aim, key)[LengthProperty.Extent];

        private static Option<Key> HitKey(HitTarget aim) {
            Seq<Key> layer = Layer(aim);
            return aim.Hit.StartsWith(layer) ? aim.Hit.At(layer.Count) : None;
        }

        private static CursorShape DragCursor(PlotFrame frame) => frame.Plane is PlotPlane.Track track ? CursorShape.Resizing(track.Along) : CursorShape.Move;

        private Option<Grip> Aimed(T current, HitTarget aim) {
            Seq<Grip> read = Grips.Read(current);
            return HitKey(aim).Bind(Find) || Selected.Lead.Bind(Find) || (read is [var only] ? Some(only) : None);

            Option<Grip> Find(Key key) => read.Find(grip => grip.Key == key);
        }

        private static Option<Key> Nearest(Seq<Grip> read, Vector2 target, PlotFrame frame)
            => frame.Nearest(target, read.Map(static grip => grip.At), float.PositiveInfinity).Bind(index => read.At(index)).Map(static grip => grip.Key);
    }
}
