using System.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Parts;

// --- [MODELS] --------------------------------------------------------------------------

public closed partial record Part {
    public abstract record Drag : Part {
        private protected Drag() { }

        public abstract View Drawn(PlotPlane plane, params Seq<View> ground);

        internal abstract Option<Reply> Grasped(Gesture gesture, HitTarget aim);

        internal abstract Option<Reply> Acted(Gesture gesture, HitTarget aim);

        internal abstract HashSet<Seq<Key>> Offered(LayoutNode owner);

        internal abstract Option<Seq<Key>> Led(LayoutNode layout);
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
                Behavior = Behavior.None with { Part = this },
            };
        }

        private View Changed(View node) => Value.Changed ? node.WithState(StyleState.Changed) : node;

        private static View Spoken(View node, Grip grip, bool chosen, PlotPlane plane, Option<(PhysicalAxis Along, Axis Axis)> track)
            => node with {
                Key = grip.Key,
                Style = node.Style with { Role = node.Style.Role | Some(StyleRole.Handle), States = chosen ? node.Style.States.TryAdd(StyleState.Chosen) : node.Style.States },
                Spoken = node.Spoken.Combine(Accessible.Derived with {
                    Role = track.IsSome ? AccessRole.Slider : AccessRole.Handle,
                    Value = track.Map<AccessValue>(axis => new AccessValue.Ranged(axis.Axis, axis.Along.Of(grip.At))).IfNone(() => new AccessValue.Point(plane, grip.At)),
                    Orientation = track.Map(static axis => axis.Along),
                }),
            };

        // --- [GESTURES]

        internal override Option<Reply> Grasped(Gesture gesture, HitTarget aim)
            => from current in Value.Value
               from frame in aim.Frame
               from reply in gesture switch {
                   Gesture.Press press => Pressing(current, press, aim, frame),
                   Gesture.Scroll or Gesture.Rotate => Moving(current, aim, frame).Bind(tracking => tracking.Began(gesture)),
                   Gesture.Magnify or Gesture.Perform or Gesture.Typed or Gesture.Composing => None,
               }
               select reply;

        internal override Option<Reply> Acted(Gesture gesture, HitTarget aim)
            => from current in Value.Value
               from frame in aim.Frame
               from reply in gesture switch {
                   Gesture.Scroll scroll => Moving(current, aim, frame).Bind(tracking => tracking.Stepped(scroll)),
                   Gesture.Perform perform => Commanded(current, perform, aim, frame),
                   Gesture.Press or Gesture.Magnify or Gesture.Rotate or Gesture.Typed or Gesture.Composing => None,
               }
               select reply;

        internal override HashSet<Seq<Key>> Offered(LayoutNode owner)
            => toHashSet(owner.Path.Cons(owner.Children.Find(static child => child.View.Key == Some(Key.Slot.Grips))
                .Map(static layer => layer.Children.Map(static grip => grip.Path)).IfNone([])));

        internal override Option<Seq<Key>> Led(LayoutNode layout) => Selected.Lead.Map(lead => layout.Path.Add(Key.Slot.Grips).Add(lead));

        private Option<Reply> Commanded(T current, Gesture.Perform perform, HitTarget aim, PlotFrame frame)
            => perform.Act.SwitchPartially(
                (Drag: this, Current: current, Aim: aim, Frame: frame, perform.Modifiers),
                @default: static (held, act) => from toward in act.Toward
                                                 let sign = toward.Sign * held.Frame.Sign(toward.Along)
                                                 from reply in toward.Granularity == Granularity.Step && held.Frame.Plane.Dimensions is [var only] && only.Along == toward.Along
                                                     ? held.Drag.Incrementing(held.Current, held.Aim, held.Frame, held.Modifiers, sign)
                                                     : held.Drag.Nudged(held.Current, held.Aim, held.Modifiers, grip =>
                                                         toward.Granularity.Distance(Extent(held.Aim, grip.Key), held.Aim.Owner.Layout.Styled(StyleRole.Grid)[StyleLength.Spacing]).Match(
                                                             Some: stride => held.Frame.Stepped(grip.At, toward.Along, sign, stride),
                                                             None: () => held.Frame.Ended(grip.At, toward.Along, sign)))
                                                 select reply,
                increment: static held => held.Drag.Incrementing(held.Current, held.Aim, held.Frame, held.Modifiers, 1),
                decrement: static held => held.Drag.Incrementing(held.Current, held.Aim, held.Frame, held.Modifiers, -1),
                reset: static held => held.Drag.Stepped(held.Current, start => held.Drag.Value.Default.Map(rest => start with { Value = rest })),
                delete: static held => held.Drag.Stepped(held.Current, start => held.Drag.Grips.Removed(start.Value,
                    held.Drag.Removable(held.Current, held.Aim)).Map(changed => Rebuilt(start, changed))),
                selectAll: static held => held.Drag.Chosen.Filter(static chosen => chosen.Settable)
                    .Bind(_ => held.Drag.Stepped(held.Current, start =>
                        Some(start with { Selection = start.Selection.All(held.Drag.Grips.Read(start.Value).Map(static grip => grip.Key)) }))));

        // --- [TRACKING]

        private Tracking<(T Value, Selection Selection, Option<Vector2> Detent)> Tracking((T Value, Selection Selection, Option<Vector2> Detent) origin, CursorShape cursor)
            => new(origin,
                Seq(Tracking<(T Value, Selection Selection, Option<Vector2> Detent)>.Observe(static held => held.Value, Value.Write))
                + Chosen.Filter(static chosen => chosen.Settable)
                    .Map(static chosen => Tracking<(T Value, Selection Selection, Option<Vector2> Detent)>.Observe(static held => held.Selection, chosen.Write)).ToSeq(),
                cursor) {
                Detent = static held => held.Detent,
            };

        private (T Value, Selection Selection, Option<Vector2> Detent) Origin(T current) => (current, Selected, None);

        private Option<Reply> Stepped(T current, Func<(T Value, Selection Selection, Option<Vector2> Detent), Option<(T Value, Selection Selection, Option<Vector2> Detent)>> next)
            => Tracking(Origin(current), CursorShape.Default).Stepped(next);

        private Tracking<(T Value, Selection Selection, Option<Vector2> Detent)> Pressed(T current, CursorShape cursor,
            Func<(T Value, Selection Selection, Option<Vector2> Detent), Gesture.Press, (T Value, Selection Selection, Option<Vector2> Detent)> step)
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

        private Tracking<(T Value, Selection Selection, Option<Vector2> Detent)> Dragging(CursorShape cursor, T current, T grasped, Key key, HitTarget aim, PlotFrame frame) {
            Seq<Grip> read = Grips.Read(grasped).Strict();
            Seq<Key> keys = read.Map(static grip => grip.Key).Strict();
            Seq<Vector2> stops = (Detents + Value.Default.Map(Grips.Read).IfNone([]).Map(static grip => grip.At)).Distinct().Strict();
            float reach = Style(aim, key)[StyleLength.Reach];
            return Pressed(current, cursor, (origin, press) => {
                Option<T> spread = press.Scrolled.Y switch {
                    not 0f and var scrolled when Extent(aim, key) is > 0f and var extent => Grips.Spread(grasped, key, scrolled / extent),
                    _ => None,
                };
                (T Value, Selection Selection, Option<Vector2> Detent) start = origin with {
                    Value = spread.IfNone(grasped),
                    Selection = origin.Selection.Pressed(keys, key, press.Modifiers, press.Clicked),
                };
                return press.Dragged.IsNone ? start : Dragged(start, press, key, spread.Map(Grips.Read).IfNone(read), aim, frame, stops, reach);
            });
        }

        private (T Value, Selection Selection, Option<Vector2> Detent) Dragged(
            (T Value, Selection Selection, Option<Vector2> Detent) start, Gesture.Press press, Key key,
            Seq<Grip> read, HitTarget aim, PlotFrame frame, Seq<Vector2> stops, float reach) {
            Vector2 delta = (Vector2)(press.At - press.From);
            Vector2 travel = (press.Bypasses ? Fine.Map(static fine => (float)fine).IfNone((float)Gear.Fine.Factor) : 1f)
                * (Travel.Map(move => move(delta)) || Gearing.Map(gearing => frame.Plane.Dimensions.Fold(Vector2.Zero,
                    (moved, free) => free.Along.With(moved, free.Along.Of(delta) * gearing * frame.Sign(free.Along)))))
                .IfNone(() => frame.Delta(press.From, press.At).IfNone(Vector2.Zero));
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

        private (T Value, Selection Selection, Option<Vector2> Detent) Moved((T Value,
            Selection Selection, Option<Vector2> Detent) start, Seq<Grip> targets, KeyModifiers modifiers) => Rebuilt(start, Grips.Moved(start.Value, targets, modifiers));

        private Option<Tracking<(T Value, Selection Selection, Option<Vector2> Detent)>> Moving(T current, HitTarget aim, PlotFrame frame)
            => from grip in Aimed(current, aim)
               where !aim.Owner.Path.Init.Inits.Exists(prefix => aim.Tree.Index.Find(prefix).Exists(static node => node.View.Behavior.Part.Exists(static part => part is Navigate)))
               select Tracking(Origin(current), DragCursor(frame)) with {
                   Step = (start, gesture) => gesture switch {
                       Gesture.Scroll scroll => Some(Scrolled(start, grip, scroll, frame, Extent(aim, grip.Key))),
                       Gesture.Rotate rotate => frame.Plane.Rotated(grip.At, rotate.Rotation).Map(to => Moved(start, [grip with { At = to }], rotate.Modifiers)),
                       Gesture.Press or Gesture.Magnify or Gesture.Perform or Gesture.Typed or Gesture.Composing => None,
                   },
               };

        private (T Value, Selection Selection, Option<Vector2> Detent) Scrolled(
            (T Value, Selection Selection, Option<Vector2> Detent) start, Grip grip, Gesture.Scroll scroll, PlotFrame frame, float notch) {
            Seq<(PhysicalAxis Along, Axis Axis)> axes = frame.Plane.Dimensions;
            Vector2 delta = scroll.DeviceDelta;
            Option<PhysicalAxis> deviceAxis = axes.Count is 1 ? Some(scroll.Along) : None;
            return notch > 0f
                ? axes.Map(free => (free.Along, Count: short.CreateSaturating(deviceAxis.IfNone(free.Along).Of(delta) / notch)))
                    .Filter(static step => step.Count is not 0)
                    .Strict() switch {
                        [] => start,
                        var steps => Moved(start, [grip with { At = steps.Fold(grip.At, (moved, step) => frame.Stepped(moved, step.Along, step.Count, notch)) }], scroll.Modifiers),
                    }
                : start;
        }

        private Option<Reply> Nudged(T current, HitTarget aim, KeyModifiers modifiers, Func<Grip, Vector2> move)
            => Aimed(current, aim).Bind(grip => Stepped(current, start => Some(Moved(start, [grip with { At = move(grip) }], modifiers))));

        private Option<Reply> Incrementing(T current, HitTarget aim, PlotFrame frame, KeyModifiers modifiers, int sign)
            => Aimed(current, aim).Bind(grip => Stepped(current, start =>
                Grips.Incremented(start.Value, grip.Key, sign).Map(value => start with { Value = value })
                    || Some(Moved(start, [grip with { At = frame.Stepped(grip.At, PhysicalAxis.Horizontal, sign, Extent(aim, grip.Key)) }], modifiers))));

        // --- [READS]

        private static (T Value, Selection Selection, Option<Vector2> Detent) Rebuilt((T Value,
            Selection Selection, Option<Vector2> Detent) start, (T Value, HashMap<Key, Option<Key>> Renames) changed)
            => (changed.Value, start.Selection.Renamed(changed.Renames), start.Detent);

        private Seq<Key> Removable(T current, HitTarget aim)
            => Grips.Read(current).Map(static grip => grip.Key).Filter(Selected.Holds) switch {
                { IsEmpty: true } => Aimed(current, aim).Map(static grip => grip.Key).ToSeq(),
                var chosen => chosen,
            };

        private static Seq<Key> Layer(HitTarget aim) => aim.Owner.Layout.Path.Add(Key.Slot.Grips);

        private static RoleStyle Style(HitTarget aim, Key key)
            => aim.Tree.Index.Find(Layer(aim).Add(key)).Map(static node => node.Style).IfNone(() => aim.Owner.Layout.Styled(StyleRole.Handle));

        private static float Extent(HitTarget aim, Key key) => Style(aim, key)[StyleLength.Extent];

        private static Option<Key> HitKey(HitTarget aim) {
            Seq<Key> layer = Layer(aim);
            return aim.Hit.StartsWith(layer) ? aim.Hit.At(layer.Count) : None;
        }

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
