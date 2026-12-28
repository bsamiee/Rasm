using System.Numerics;
using LanguageExt.ClassInstances;
using Rasm.Editing;
using Rasm.Editing.Quantities;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Figures;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Interactions;

// --- [TYPES] ---------------------------------------------------------------------------

internal abstract record GripDrag {
    internal static Option<(PhysicalAxis Along, Axis Axis)> Single(PlotPlane plane) => plane.Dimensions is [var only] ? Some(only) : None;

    internal abstract bool CanAssign { get; }

    internal abstract bool CanPerform(InputAction act);

    internal abstract Option<CursorShape> Cursor(SKPoint at);

    internal abstract Option<Reply> Began(Gesture gesture);

    internal abstract Option<Reply> Performed(Gesture gesture);

    internal abstract Option<Reply> Assigned(double number);

    internal abstract Reply Refused(double number, AccessibilityRange range);
}

internal sealed record GripDrag<T>(Interaction.Drag<T> Drag, T Current, HitTarget Aim, PlotFrame Frame) : GripDrag where T : notnull {
    private readonly record struct DragState(T Value, Selection Selection) {
        internal Option<Vector2> Detent { get; init; }
        internal Option<Figure> Outline { get; init; }
        internal DragMotion Motion { get; init; }
    }

    private readonly record struct DragMotion(Option<SKPoint> At, SKPoint Anchor, double Rate, (double X, double Y) Offset, Vector2 Delta) {
        internal (double X, double Y) Travel => (Offset.X + Rate * Delta.X, Offset.Y + Rate * Delta.Y);
    }

    private Option<(PhysicalAxis Along, Axis Axis)> Track => Single(Frame.Plane);

    private DragStyle Stated => Aim.Owner.Layout.Inner.Sheet.Of<DragStyle>();

    private bool Walks => Drag.Walks && Drag.Choosing.IsSome;

    private int Rising => Track.Map(static axis => MathF.Sign(axis.Axis.Domain.Span)).IfNone(1);

    private PhysicalAxis Leading => Track.Map(static axis => axis.Along).IfNone(PhysicalAxis.Horizontal);

    private CursorShape Moves => Frame.Plane is PlotPlane.Track track ? CursorShape.Resizing(track.Along) : CursorShape.Move;

    private CursorShape Places => Drag.Ground.IfNone(Moves);

    // --- [GRIPS]

    private Seq<Key> Layer => Aim.Owner.Layout.Path.Add(Slots.Grips);

    private Option<Key> Hit => Aim.Hit.StartsWith(Layer) ? Aim.Hit.At(Layer.Count) : None;

    private Option<Grip> Aimed {
        get {
            Seq<Grip> read = Drag.Grips.Read(Current).Strict();
            return Hit.Bind(Find) || Drag.Selected.Lead.Bind(Find) || (read is [var only] ? Some(only) : None);

            Option<Grip> Find(Key key) => read.Find(grip => grip.Key == key);
        }
    }

    private Seq<Key> Removable
        => Drag.Grips.Read(Current).Map(static grip => grip.Key).Filter(Drag.Selected.Holds) switch {
            { IsEmpty: true } => Aimed.Map(static grip => grip.Key).ToSeq(),
            var chosen => chosen,
        };

    private RoleStyle Style(Key key) => Aim.Tree.Index.Find(Layer.Add(key)).Map(static node => node.Style).IfNone(() => Aim.Owner.Layout.Styled(StyleRole.Handle));

    private float Extent(Key key) => Style(key)[LengthProperty.Extent];

    private float Spacing => Aim.Owner.Layout.Styled(StyleRole.Grid)[LengthProperty.Spacing];

    // --- [ANSWERS]

    internal override bool CanAssign => Aimed.IsSome && (Drag.Grips.Adjusted.IsSome || Track.IsSome);

    internal override bool CanPerform(InputAction act)
        => act.SwitchPartially(
            this,
            @default: static (held, act) => act.Toward.IsSome && held.Aimed.IsSome,
            press: static held => held.Walks && held.Aimed.IsSome,
            increment: static held => held.Aimed.IsSome,
            decrement: static held => held.Aimed.IsSome,
            reset: static held => held.Drag.Value.Default.Exists(rest => !EqDefault<T>.Equals(rest, held.Current)),
            delete: static held => held.Drag.Grips.Removed.IsSome && !held.Removable.IsEmpty,
            selectAll: static held => held.Drag.Choosing.IsSome);

    internal override Option<CursorShape> Cursor(SKPoint at)
        => Hit.IsSome ? Some(Moves)
            : Drag.Encloses.IsSome ? Some(CursorShape.Crosshair)
            : Drag.Ground || (Drag.Grips.Placed.IsSome && Frame.At(at).IsSome ? Some(Moves) : Option<CursorShape>.None);

    internal override Option<Reply> Began(Gesture gesture)
        => gesture switch {
            Gesture.Press press => Pressed(press).Bind(tracking => tracking.Began(press)),
            Gesture.Scroll or Gesture.Rotate => Moving.Bind(tracking => tracking.Began(gesture)),
            Gesture.Magnify or Gesture.Perform or Gesture.Text or Gesture.EditText => None,
        };

    internal override Option<Reply> Performed(Gesture gesture)
        => gesture switch {
            Gesture.Scroll or Gesture.Rotate => Moving.Bind(tracking => tracking.Stepped(gesture)),
            Gesture.Perform perform => Commanded(perform),
            Gesture.Press or Gesture.Magnify or Gesture.Text or Gesture.EditText => None,
        };

    internal override Option<Reply> Assigned(double number)
        => double.IsFinite(number) ? Adjusted(new Adjustment.Number(number), KeyModifiers.None,
            grip => Track.Map(axis => axis.Along.With(grip.At, axis.Axis.Constrained((float)number)))) : None;

    internal override Reply Refused(double number, AccessibilityRange range) {
        Error reason = Fault.Of(EditingReason.Range, number);
        Option<string> extent = Drag.Value.Domain.Measure.Bind(scale => scale.Within(range.Min, range.Max).Extent(Drag.Value.Format));
        return new([Drag.Value.Edited(new Edit<T>(EditPhase.Commit, _ => extent.Map(words => Error.New(reason.Code, words, reason)).IfNone(reason)))], None);
    }

    // --- [COMMANDS]

    private Option<Reply> Commanded(Gesture.Perform perform) {
        KeyModifiers modifiers = perform.Convention.Normalize(perform.Modifiers);
        return perform.Action.SwitchPartially(
            (This: this, Modifiers: modifiers),
            @default: static (held, act) => act.Toward.Bind(toward => held.This.Walks && !held.Modifiers.HasFlag(KeyModifiers.Primary)
                ? held.This.Walked(toward, held.Modifiers.HasFlag(KeyModifiers.Shift)) : held.This.Directed(toward, held.Modifiers)),
            press: static held => held.This.Aimed.Filter(_ => held.This.Walks).Bind(grip => held.This.Replied(start => Some(start with {
                Selection = start.Selection.Pressed(held.This.Drag.Grips.Read(start.Value).Map(static read => read.Key), grip.Key, held.Modifiers, clicked: true),
            }))),
            increment: static held => held.This.Shifted(held.This.Leading, held.This.Rising, 1, Granularity.Step, held.Modifiers),
            decrement: static held => held.This.Shifted(held.This.Leading, -held.This.Rising, -1, Granularity.Step, held.Modifiers),
            reset: static held => held.This.Replied(start => held.This.Drag.Value.Default.Map(rest => start with { Value = rest })),
            delete: static held => held.This.Removable is { IsEmpty: false } keys
                ? held.This.Replied(start => held.This.Drag.Grips.Removed.Bind(remove => remove(start.Value, keys)).Map(edit => Edited(start, edit))) : None,
            selectAll: static held => held.This.Drag.Choosing.Bind(_ => held.This.Replied(start => Some(start with {
                Selection = start.Selection.All(held.This.Drag.Grips.Read(start.Value).Map(static grip => grip.Key)),
            }))));
    }

    private Option<Reply> Walked(Bearing toward, bool extend) {
        Seq<(Key Key, SKRect Frame)> tiles = Framed(Drag.Grips.Read(Current).Strict());
        Option<Key> end = (toward.Sign < 0 ? tiles.Head : tiles.Last).Map(static tile => tile.Key);
        return (toward.Granularity != Granularity.Step ? end : Aimed.Match(
                Some: grip => tiles.Find(tile => tile.Key == grip.Key)
                    .Bind(origin => FocusOrder.Toward(origin.Frame, tiles.Filter(tile => tile.Key != grip.Key), toward)),
                None: () => end))
            .Bind(next => Replied(start => Some(start with {
                Selection = extend ? start.Selection.Changed(SelectionChange.Include, next) : start.Selection.Navigated([next], next, extend: false),
            })));
    }

    private Option<Reply> Directed(Bearing toward, KeyModifiers modifiers) {
        PhysicalAxis along = Track.Map(static axis => axis.Along).IfNone(toward.Along);
        SKPoint direction = Frame.Matrix.MapVector(along.With(Vector2.Zero, 1f));
        PhysicalAxis dominant = float.Abs(direction.X) >= float.Abs(direction.Y) ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical;
        bool mapped = toward.Along == dominant && Frame.Plane is not PlotPlane.Polar;
        int step = mapped ? toward.Sign * float.Sign(InputCoordinates.Finite(toward.Along.Of(direction)))
            : toward.Along == PhysicalAxis.Vertical ? -toward.Sign : toward.Sign;
        (int share, int sign) = mapped ? (step, step * Rising) : (step * Rising, step);
        return share is 0 ? None : Shifted(along, share, sign, toward.Granularity, modifiers);
    }

    private Option<Reply> Shifted(PhysicalAxis along, int share, int sign, Granularity by, KeyModifiers modifiers)
        => by == Granularity.End
            ? Adjusted(new Adjustment.End(sign), modifiers, grip => Frame.Ended(grip.At, along, share))
            : Adjusted(new Adjustment.Step(sign, by == Granularity.Page && modifiers.StepSize == StepSize.Normal ? StepSize.Coarse : modifiers.StepSize), modifiers,
                grip => by.Distance(Extent(grip.Key), Spacing).Map(distance => Frame.Stepped(grip.At, along, share, distance * (float)modifiers.StepSize.Factor)));

    private Option<Reply> Adjusted(Adjustment change, KeyModifiers modifiers, Func<Grip, Option<Vector2>> place)
        => Aimed.Bind(grip => Replied(start => Drag.Grips.Adjusted.Match(
            Some: adjust => adjust(start.Value, grip.Key, change).Map(value => start with { Value = value }),
            None: () => place(grip).Map(to => Moved(start, [grip with { At = to }], modifiers)))));

    // --- [TRACKING]

    private Tracking<DragState> Tracked(CursorShape cursor)
        => new(new(Current, Drag.Selected),
            Seq(Tracking<DragState>.Observe(static held => held.Value, Drag.Value.Write))
                + Drag.Choosing.Map(static chosen => Tracking<DragState>.Observe(static held => held.Selection, chosen.Write)).ToSeq(),
            cursor) {
            Detent = static held => held.Detent,
            Preview = static held => held.Outline,
        };

    private Tracking<DragState> Tracked(CursorShape cursor, Func<DragState, Gesture.Press, DragState> step)
        => Tracked(cursor) with { Step = (start, _, gesture) => gesture is Gesture.Press press ? Some(step(start, press)) : None };

    private Option<Reply> Replied(Func<DragState, Option<DragState>> next) => Tracked(CursorShape.Default).Stepped(next);

    private DragState Moved(DragState start, Seq<Grip> targets, KeyModifiers modifiers) => Edited(start, Drag.Grips.Moved(start.Value, targets, modifiers));

    private static DragState Edited(DragState start, GripEdit<T> edit) => start with { Value = edit.Value, Selection = start.Selection.Renamed(edit.Renames) };

    // --- [PRESSES]

    private Option<Tracking<DragState>> Pressed(Gesture.Press press) {
        return Hit.Match(
            Some: key => (from rest in Drag.Value.Default
                          where press.Clicks >= 2
                          from grip in Drag.Grips.Read(rest).Find(grip => grip.Key == key)
                          select Tracked(Moves, (start, _) => Moved(start, [grip], press.Modifiers)))
                || Some(Dragging(Moves, Current, key, press)),
            None: () => (Drag.Marquee, press.Clicks) switch {
                ( { IsSome: true }, < 2) => Enclosed(),
                ( { IsSome: true }, _) => Placed() || Restored() || Enclosed(),
                (_, < 2) => Placed(),
                _ => Restored() || Placed(),
            });

        Option<Tracking<DragState>> Placed()
            => from target in Frame.At(press.From)
               from place in Drag.Grips.Placed
               let read = Drag.Grips.Read(Current).Strict()
               let nearest = Frame.Nearest(target, read.Map(static grip => grip.At), float.PositiveInfinity).Bind(index => read.At(index)).Map(static grip => grip.Key)
               from placed in place(Current, target, nearest, press.Modifiers)
               select Dragging(Places, placed.Value, placed.Key, press);

        Option<Tracking<DragState>> Restored() => Drag.Value.Default.Map(rest => Tracked(Places, (start, _) => start with { Value = rest }));

        Option<Tracking<DragState>> Enclosed() => Drag.Encloses.Map(Enclosing);
    }

    private Seq<(Key Key, SKRect Frame)> Framed(Seq<Grip> read) {
        Seq<Key> layer = Layer;
        return toSeq(read.Zip(Frame.Points(read.Map(static grip => grip.At)),
            (grip, at) => (grip.Key, Aim.Tree.Frame(layer.Add(grip.Key)).IfNone(() => SKRect.Create(at, SKSize.Empty))))).Strict();
    }

    private Tracking<DragState> Enclosing(Marquee marquee) {
        Seq<(Key Key, SKRect Frame)> tiles = Framed(Drag.Grips.Read(Current).Strict());
        Seq<Key> keys = tiles.Map(static tile => tile.Key).Strict();
        return Tracked(CursorShape.Crosshair, (start, press) => {
            (Selection selected, Option<Figure> outline) = marquee.Enclosed(start.Selection, keys, press, tiles, Some(Frame));
            return start with { Selection = selected, Outline = outline };
        });
    }

    private Tracking<DragState> Dragging(CursorShape cursor, T grasped, Key key, Gesture.Press began) {
        Seq<Grip> read = Drag.Grips.Read(grasped).Strict();
        Seq<Key> keys = read.Map(static grip => grip.Key).Strict();
        Seq<Vector2> stops = (Drag.Detents + Drag.Value.Default.Map(Drag.Grips.Read).IfNone([]).Map(static grip => grip.At)).Distinct().Strict();
        float extent = Extent(key);
        KeyModifiers chosen = began.Convention.Normalize(began.Modifiers);
        Selection clicked = Drag.Selected.Pressed(keys, key, chosen, clicked: true);
        Selection selected = Drag.Selected.Pressed(keys, key, chosen, clicked: false);
        return Tracked(cursor) with { Step = (_, last, gesture) => gesture is Gesture.Press press ? Some(MovedTo(last.Motion, press)) : None };

        DragState MovedTo(DragMotion motion, Gesture.Press press) {
            Option<T> spread = press.Scrolled.Y is not 0f && extent > 0f ? Drag.Grips.Spread.Bind(turn => turn(grasped, key, press.Scrolled.Y / extent)) : None;
            DragState start = new(spread.IfNone(grasped), press.Clicked ? clicked : selected);
            return press.Dragged.IsNone ? start
                : Dragged(start with { Motion = Travelled(motion, press) }, press, key, spread.Map(Drag.Grips.Read).IfNone(read).Strict(), stops);
        }
    }

    private DragState Dragged(DragState start, Gesture.Press press, Key key, Seq<Grip> read, Seq<Vector2> stops) {
        float reach = Style(key)[LengthProperty.Reach];
        (double x, double y) = start.Motion.Travel;
        Vector2 travel = new(float.CreateSaturating(x), float.CreateSaturating(y));
        bool free = travel == Vector2.Zero || press.Bypasses;
        HashSet<Key> cohort = start.Selection.Holds(key) ? toHashSet(start.Selection.Ordered) : [key];
        (Seq<Grip> moving, Seq<Grip> still) = read.Partition(grip => cohort.Contains(grip.Key));
        Option<float> grid = !free && press.Modifiers.HasFlag(KeyModifiers.Shift) != Stated.Snaps.IfNone(noneValue: false) ? Some(Spacing) : None;
        Seq<(PhysicalAxis Along, Axis Axis)> axes = Frame.Plane.Dimensions;
        Seq<Grip> targets = moving switch {
            [] => [],
            [var lead] => [lead with { At = Aligned(lead.At + travel) }],
            _ => Grouped(),
        };
        Seq<Vector2> detents = stops + still.Map(static grip => grip.At);
        Option<Vector2> detent = !free && targets is [var only] ? Frame.Nearest(only.At, detents, reach).Bind(index => detents.At(index)) : None;
        return (Drag.Grips.DraggedOut && !SKRect.Inflate(Frame.Box, reach, reach).Contains(press.At)
                ? Drag.Grips.Removed.Bind(remove => remove(start.Value, moving.Map(static grip => grip.Key))) : None)
            .Map(edit => Edited(start, edit))
            .IfNone(() => travel == Vector2.Zero ? start
                : Moved(start, detent.Map(to => targets.Map(target => target with { At = to })).IfNone(targets), press.Modifiers) with { Detent = detent });

        Vector2 Aligned(Vector2 point)
            => grid.Fold(Frame.Plane.Constrained(point), (at, spacing) => axes.Fold(at, (held, axis) => Frame.Stepped(held, axis.Along, 0, spacing)));

        Seq<Grip> Grouped() {
            (Vector2 low, Vector2 high) = moving.Fold((Low: new Vector2(float.PositiveInfinity), High: new Vector2(float.NegativeInfinity)),
                static (held, grip) => (Vector2.Min(held.Low, grip.At), Vector2.Max(held.High, grip.At)));
            Vector2 placed = Bounded(travel);
            Vector2 lead = moving.Find(grip => grip.Key == key).Map(static grip => grip.At).IfNone(low) + placed;
            Vector2 offset = grid.IsSome ? Bounded(placed + (Aligned(lead) - lead)) : placed;
            return moving.Map(grip => grip with { At = Frame.Plane.Constrained(grip.At + offset) }).Strict();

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

    private DragMotion Travelled(DragMotion previous, Gesture.Press press) {
        bool wraps = Drag.Travel.IsNone && Frame.Plane.Dimensions.Exists(static axis => axis.Axis.Periodic);
        double rate = press.Bypasses ? Stated.Fine.Map(static fine => (double)(float)fine).IfNone(StepSize.Fine.Factor) : 1d;
        (SKPoint anchor, (double X, double Y) offset) = previous.At.Match(
            Some: at => !wraps && rate == previous.Rate ? (previous.Anchor, previous.Offset) : (at, previous.Travel),
            None: () => (press.From, (0d, 0d)));
        return new(press.At, anchor, rate, offset, anchor == press.At ? Vector2.Zero : InputCoordinates.Finite(Drag.Travel.Match(
            Some: travel => travel(Paced(press.At)) - travel(Paced(anchor)),
            None: () => Frame.Delta(anchor, press.At).IfNone(Vector2.Zero))));

        Vector2 Paced(SKPoint at)
            => Frame.Matrix.Inverse.Map(inverse => (Vector2)(inverse.MapPoint(at) - inverse.MapPoint(press.From))
                * new Vector2(Frame.Pixels(PhysicalAxis.Horizontal), Frame.Pixels(PhysicalAxis.Vertical))).IfNone(Vector2.Zero);
    }

    // --- [SCROLLING]

    private Option<Tracking<DragState>> Moving
        => from grip in Aimed
           where !Aim.Owner.Path.Init.Inits.Exists(prefix => Aim.Tree.Index.Find(prefix)
               .Exists(static node => node.View.Behavior.Interaction.Exists(static part => part is Interaction.Navigate)))
           select Tracked(Moves) with {
               Step = (start, _, gesture) => gesture switch {
                   Gesture.Scroll scroll => Scrolled(start, grip, scroll),
                   Gesture.Rotate rotate => Frame.Plane.Rotated(grip.At, rotate.Rotation).Map(to => Moved(start, [grip with { At = to }], rotate.Modifiers)),
                   Gesture.Press or Gesture.Magnify or Gesture.Perform or Gesture.Text or Gesture.EditText => None,
               },
           };

    private Option<DragState> Scrolled(DragState start, Grip grip, Gesture.Scroll scroll) {
        Vector2 delta = scroll.DeviceDelta;
        float notch = Extent(grip.Key);
        KeyModifiers modifiers = scroll.Convention.Normalize(scroll.Modifiers);
        float factor = (float)modifiers.StepSize.Factor;
        return delta == Vector2.Zero ? Some(start) : Drag.Grips.Adjusted.Match(
            Some: adjust => Steps(scroll.Along) switch {
                0 => Some(start),
                var steps => adjust(start.Value, grip.Key, new Adjustment.Step(steps, modifiers.StepSize)).Map(value => start with { Value = value }),
            },
            None: () => scroll.Precise ? Followed() : Notched());

        int Steps(PhysicalAxis source) {
            float distance = (source == PhysicalAxis.Horizontal ? 1f : -1f) * source.Of(delta);
            return scroll.Precise ? notch > 0f ? int.CreateSaturating(distance / notch) : 0 : float.Sign(distance);
        }

        Option<DragState> Followed() {
            SKPoint at = Frame.Point(grip.At);
            Vector2 offset = Track.Map(axis => axis.Along.With(Vector2.Zero, (axis.Along == scroll.Along ? 1f : -1f) * scroll.Along.Of(delta))).IfNone(delta);
            return Frame.Delta(at, at + (SKPoint)(offset * factor)).Map(travel => Placed(Frame.Plane.Constrained(grip.At + travel)));
        }

        Option<DragState> Notched()
            => notch > 0f ? Some(Placed(Frame.Plane.Dimensions.Map(axis => (axis.Along, Count: Steps(Track.IsSome ? scroll.Along : axis.Along)))
                .Fold(grip.At, (moved, step) => step.Count is 0 ? moved : Frame.Stepped(moved, step.Along, step.Count, notch * factor)))) : None;

        DragState Placed(Vector2 at) => at == grip.At ? start : Moved(start, [grip with { At = at }], modifiers);
    }
}
