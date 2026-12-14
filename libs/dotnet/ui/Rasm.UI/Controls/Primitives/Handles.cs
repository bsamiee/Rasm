using System.Numerics;
using Rasm.UI.Automation;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Controls.Primitives;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record HandlePoint(Key Key, Vector2 At);

public sealed record Points<TValue>(Func<TValue, Seq<HandlePoint>> Read, Func<TValue, Seq<HandlePoint>, KeyModifiers, (TValue Value, HashMap<Key, Option<Key>> Renames)> Moved) where TValue : notnull {
    public Func<TValue, Vector2, Option<Key>, Option<(TValue Value, Key Key)>> Placed { get; init; } = static (_, _, _) => None;
    public Func<TValue, Seq<Key>, Option<(TValue Value, HashMap<Key, Option<Key>> Renames)>> Removed { get; init; } = static (_, _) => None;
    public bool DraggedOut { get; init; }
    public Func<TValue, Key, float, Option<TValue>> Spread { get; init; } = static (_, _, _) => None;
    public Func<TValue, Key, int, Option<TValue>> Incremented { get; init; } = static (_, _, _) => None;
}

public static class Points {
    extension<TItem>(Seq<TItem> items) {
        internal Option<TItem> At(Key key) => Optional(key as Key.Ordinal).Bind(ordinal => items.At(int.CreateSaturating(ordinal.Index)));
    }

    public static Points<TValue> Fixed<TValue>(Seq<Lens<TValue, Vector2>> lenses) where TValue : notnull
        => new(value => Numbered(lenses.Map(lens => lens.Get(value))),
            (value, targets, _) => (targets.Fold(value, (held, target) => lenses.At(target.Key).Map(lens => lens.Set(target.At, held)).IfNone(held)), [])) {
            Placed = (value, at, nearest) => from key in nearest from lens in lenses.At(key) select (lens.Set(at, value), key),
        };

    public static Points<TValue> Listed<TValue, TItem>(
        Func<TValue, Seq<TItem>> items, Func<TItem, Vector2> at, Func<TItem, Vector2, Option<TItem>> moved,
        Func<TValue, Seq<TItem>, Option<TValue>> rebuilt, Func<TValue, Vector2, Option<TItem>> made,
        Option<Comparison<TItem>> order = default) where TValue : notnull {
        Option<System.Collections.Generic.Comparer<TItem>> comparer = order.Map(System.Collections.Generic.Comparer<TItem>.Create);
        return new(value => Numbered(items(value).Map(at)),
            (value, targets, _) => {
                HashMap<Key, Vector2> positions = toHashMap(targets.Map(static target => (target.Key, target.At)));
                Seq<(Key Key, TItem Item)> held = KeyedItems(value);
                return held.Traverse(entry => positions.Find(entry.Key).Map(target => moved(entry.Item, target)).IfNone(Some(entry.Item)).Map(item => (entry.Key, Item: item))).As()
                    .Bind(shifted => Rebuilt(value, held, shifted)).IfNone((value, []));
            }) {
            Placed = (value, to, _) =>
                from item in made(value, to)
                let held = KeyedItems(value)
                let key = Keyed(held.Count)
                let grown = held.Add((key, item))
                from placed in Rebuilt(value, grown, grown)
                from leading in placed.Renames.Find(key).Bind(identity)
                select (placed.Value, leading),
            Removed = (value, keys) => {
                HashSet<Key> removed = toHashSet(keys);
                Seq<(Key Key, TItem Item)> held = KeyedItems(value);
                return Rebuilt(value, held, held.Filter(entry => !removed.Contains(entry.Key)));
            },
            DraggedOut = true,
        };

        Seq<(Key Key, TItem Item)> KeyedItems(TValue value) => items(value).Map(static (item, index) => (Keyed(index), item)).Strict();

        Option<(TValue Value, HashMap<Key, Option<Key>> Renames)> Rebuilt(TValue value, Seq<(Key Key, TItem Item)> affected, Seq<(Key Key, TItem Item)> changed) {
            Seq<(Key Key, TItem Item)> ordered = comparer.Map(sorted => toSeq(changed.OrderBy(static held => held.Item, sorted))).IfNone(changed).Strict();
            return from edited in rebuilt(value, ordered.Map(static held => held.Item))
                   let renamed = toHashMap(ordered.Map(static (held, index) => (held.Key, Keyed(index))))
                   select (edited, toHashMap(affected.Map(held => (held.Key, renamed.Find(held.Key)))));
        }
    }

    public static Points<TValue> Indexed<TValue>(Lens<TValue, Seq<Vector2>> points, Option<Func<Vector2, Vector2>> made = default, Option<Comparison<Vector2>> order = default) where TValue : notnull
        => Listed(points.Get, static at => at, static (_, to) => Some(to), (value, held) => Some(points.Set(held, value)), (_, at) => made.Map(placed => placed(at)) || Some(at), order);

    public static Points<TValue> Scalar<TValue>(PlotPlane.Track plane, Lens<TValue, float> value) where TValue : notnull
        => Fixed([lens(value, Lens<float, Vector2>.New(along => plane.Along.With(new Vector2(0.5f), along), at => _ => plane.Along.Of(at)))]);

    internal static Seq<HandlePoint> Numbered(Seq<Vector2> values) => values.Map(static (at, index) => new HandlePoint(Keyed(index), at));

    internal static Key Keyed(int index) => new Key.Ordinal((uint)index);
}

[SmartEnum]
public sealed partial class Marquee {
    public static readonly Marquee Box = new(
        static (frame, press) => press.Enclosed(frame).Map(static region => (Figure)region),
        static (press, tiles) => Inside(tiles, new SKRect(press.From.X, press.From.Y, press.At.X, press.At.Y).Standardized.IntersectsWith));

    public static readonly Marquee Lasso = new(
        static (frame, press) => press.Trail.Choose(sample => frame.At(sample.At)) switch {
            [_, _, ..] and var traced => Some<Figure>(new Figure.Path(traced) { Closed = true }),
            _ => None,
        },
        static (press, tiles) => {
            using SKPathBuilder builder = new();
            builder.AddPoly([.. press.Trail.Map(static sample => sample.At)], close: true);
            using SKPath lasso = builder.Detach();
            return Inside(tiles, frame => lasso.Contains(frame.MidX, frame.MidY)).Strict();
        });

    [UseDelegateFromConstructor]
    internal partial Option<Figure> Outlined(PlotFrame frame, Gesture.Press press);

    internal HashSet<Key> Covered(Gesture.Press press, Seq<(Key Key, SKRect Frame)> tiles) => press.Dragged.IsNone ? [] : toHashSet(Covering(press, tiles));

    [UseDelegateFromConstructor]
    private partial Seq<Key> Covering(Gesture.Press press, Seq<(Key Key, SKRect Frame)> tiles);

    private static Seq<Key> Inside(Seq<(Key Key, SKRect Frame)> tiles, Func<SKRect, bool> holds) => tiles.Filter(tile => holds(tile.Frame)).Map(static tile => tile.Key);
}

public sealed record Handles<TValue>(TValue Value, Points<TValue> Points, Func<Edit<TValue>, IO<Unit>> Edited) : Part where TValue : notnull {

    // --- [STATE]

    private static readonly Key s_background = new Key.Named("background");
    private static readonly Key s_layer = new Key.Named("handles");

    public Selection Selection { get; init; } = Selection.Unselected;
    public Option<Func<Edit<Selection>, IO<Unit>>> Selected { get; init; }
    public Option<Marquee> Marquee { get; init; }
    public Option<CursorShape> BackgroundCursor { get; init; }
    public Func<Key, Vector2, View> Handle { get; init; } = static (_, at) => new View.Pin(at, new View.Box()) { Role = StyleRole.Handle, Align = UnitPoint.Center };
    public Option<TValue> Rest { get; init; }
    public Option<float> Gearing { get; init; }
    public bool Snaps { get; init; }

    // --- [DRAWING]

    public View Drawn(PlotPlane plane, Seq<View> background) {
        bool modified = Edit.Restoring(Rest, Some(Value)).IsSome;
        Option<PlaneAxis> track = plane.Dimensions is [var only] ? Some(only) : None;
        return new View.Overlay(
            new View.Plot(plane, background.Map(node => Modified(node, modified))) { Key = s_background }.Grown,
            [new View.Plot(plane, from point in Points.Read(Value)
                                  let node = Modified(Handle(point.Key, point.At), modified)
                                  select node with {
                                      Key = point.Key,
                                      Role = node.Role | Some(StyleRole.Handle),
                                      Accessible = node.Accessible.Combine(new Accessible {
                                          Role = track.IsSome ? AccessRole.Slider : AccessRole.Handle,
                                          Value = track.Map<AccessValue>(axis => new AccessValue.Ranged(axis.Axis, axis.Along.Of(point.At))).IfNone(() => new AccessValue.Point(plane, point.At)),
                                          Orientation = track.Map(static axis => axis.Along),
                                      }),
                                  }) { Key = s_layer }.Grown]) {
            Part = this,
        };
    }

    private static View Modified(View node, bool modified) => modified ? node.WithState(StyleState.Modified) : node;

    // --- [GESTURES]

    internal override Option<Reply> Began(Gesture gesture, HitTarget aim)
        => from frame in Framed(aim)
           from session in gesture.SwitchPartially(
               (Handles: this, Aim: aim, Frame: frame),
               @default: static (_, _) => Option<Session<State>>.None,
               press: static (held, press) => held.Handles.Pressing(press, held.Aim, held.Frame),
               scroll: static (held, _) => held.Handles.Moving(held.Aim, held.Frame),
               rotate: static (held, _) => held.Handles.Moving(held.Aim, held.Frame))
           from reply in session.Began(gesture)
           select reply;

    internal override Option<Reply> Performed(Gesture gesture, HitTarget aim)
        => Framed(aim).Bind(frame => gesture.SwitchPartially(
            (Handles: this, Aim: aim, Frame: frame),
            @default: static (_, _) => Option<Reply>.None,
            scroll: static (held, scroll) => held.Handles.Moving(held.Aim, held.Frame).Bind(session => session.Stepped(scroll)),
            perform: static (held, perform) => perform.Act.SwitchPartially(
                (held.Handles, held.Aim, held.Frame, perform.Modifiers),
                @default: static (state, act) => act.Toward.Bind(toward =>
                    toward.Granularity == Granularity.Step && state.Frame.Plane.Dimensions is [var only] && only.Along == toward.Along
                        ? state.Handles.Incrementing(state.Aim, state.Frame, state.Modifiers, toward.Sign * state.Frame.Sign(toward.Along))
                        : state.Handles.Nudged(state.Aim, state.Modifiers, point => toward.Granularity.Distance(Extent(state.Aim, point.Key), state.Aim.Owner.Layout.Styled(StyleRole.Grid).Metrics[Metric.Spacing]).Match(
                            Some: stride => state.Frame.Stepped(point.At, toward.Along, toward.Sign * state.Frame.Sign(toward.Along), stride),
                            None: () => state.Frame.Ended(point.At, toward.Along, toward.Sign)))),
                increment: static state => state.Handles.Incrementing(state.Aim, state.Frame, state.Modifiers, 1),
                decrement: static state => state.Handles.Incrementing(state.Aim, state.Frame, state.Modifiers, -1),
                reset: static state => state.Handles.Stepped(start => state.Handles.Rest.Map(rest => start with { Value = rest })),
                delete: static state => state.Handles.Stepped(start => state.Handles.Points.Removed(start.Value, state.Handles.Keys(state.Handles.Value).Filter(state.Handles.Selection.Holds) switch {
                    { IsEmpty: true } => state.Handles.Aimed(state.Aim).Map(static point => point.Key).ToSeq(),
                    var selection => selection,
                }).Map(start.Rebuilt)),
                selectAll: static state => state.Handles.Selected.Bind(_ => state.Handles.Stepped(start => Some(start with { Selection = start.Selection.All(state.Handles.Keys(start.Value)) }))))));

    private Session<State> Session(CursorShape cursor)
        => new(new State(Value, Selection), Seq(Receiver<State>.Of(static held => held.Value, edit => Some(Edited(edit)))) + Selected.Map(static selected => Receiver<State>.Of(static held => held.Selection, edit => Some(selected(edit)))).ToSeq(), cursor) {
            Detent = static held => held.Detent,
            Preview = static held => held.Outline,
        };

    private Option<Reply> Stepped(Func<State, Option<State>> next) => Session(CursorShape.Default).Stepped(next);

    private Session<State> Tracking(CursorShape cursor, Func<State, Gesture.Press, State> step)
        => Session(cursor) with { Step = (start, gesture) => Optional(gesture as Gesture.Press).Map(press => step(start, press)) };

    private Option<Session<State>> Pressing(Gesture.Press press, HitTarget aim, PlotFrame frame) {
        Option<TValue> restored = Rest.Filter(_ => press.Clicks >= 2);
        CursorShape cursor = DragCursor(frame);
        CursorShape background = BackgroundCursor.IfNone(cursor);
        return HitKey(aim).Match(
            Some: key => (from rest in restored
                          from point in Points.Read(rest).Find(point => point.Key == key)
                          select Tracking(cursor, (start, _) => Moved(start, [point], press.Modifiers)))
                || Some(Dragging(cursor, Value, key, aim, frame)),
            None: () => restored.Map(rest => Tracking(background, (start, _) => start with { Value = rest }))
                || Marquee.Filter(_ => Selected.IsSome).Map(marquee => Enclosing(marquee, frame))
                || (from target in frame.At(press.From)
                    from placed in Points.Placed(Value, target, Nearest(target, frame))
                    select Dragging(background, placed.Value, placed.Key, aim, frame)));
    }

    private Session<State> Enclosing(Marquee marquee, PlotFrame frame) {
        Seq<HandlePoint> read = Points.Read(Value).Strict();
        Seq<(Key Key, SKRect Frame)> tiles = toSeq(read.Zip(frame.Points(read.Map(static point => point.At)), static (point, at) => (point.Key, SKRect.Create(at, SKSize.Empty)))).Strict();
        return Tracking(CursorShape.Crosshair, (start, press) => start with {
            Selection = start.Selection.Enclosed(tiles.Map(static tile => tile.Key), marquee.Covered(press, tiles), press.Modifiers),
            Outline = marquee.Outlined(frame, press),
        });
    }

    private Session<State> Dragging(CursorShape cursor, TValue grasped, Key key, HitTarget aim, PlotFrame frame) {
        HashMap<Metric, float> metrics = Metrics(aim, key);
        float spacing = aim.Owner.Layout.Styled(StyleRole.Grid).Metrics[Metric.Spacing];
        SKRect kept = SKRect.Inflate(frame.Box, metrics[Metric.Reach], metrics[Metric.Reach]);
        Seq<PlaneAxis> dimensions = frame.Plane.Dimensions.Strict();
        Seq<HandlePoint> read = Points.Read(grasped).Strict();
        Seq<HandlePoint> resting = Rest.Map(Points.Read).IfNone([]).Strict();
        return Tracking(cursor, (origin, press) => {
            Option<TValue> spread = press.Scrolled.Y.CompareTo(0f) is 0 ? None : Points.Spread(grasped, key, press.Scrolled.Y / metrics[Metric.Extent]);
            State start = new(spread.IfNone(grasped), origin.Selection.Pressed(read.Map(static point => point.Key), key, press.Modifiers, press.Clicked));
            (Seq<HandlePoint> moving, Seq<HandlePoint> still) = (spread.IsSome ? Points.Read(start.Value) : read).Partition(point => start.Selection.Holds(key) ? start.Selection.Holds(point.Key) : point.Key == key);
            return press.Dragged.IsSome ? Dragged(press, start, moving, still) : start;
        });

        State Dragged(Gesture.Press press, State start, Seq<HandlePoint> moving, Seq<HandlePoint> still) {
            bool fine = press.Modifiers.Primary;
            Vector2 travel = (fine ? metrics[Metric.Fine] : 1f) * Gearing
                .Map(gearing => dimensions.Fold(Vector2.Zero, (moved, free) => free.Along.With(moved, free.Along.Of((Vector2)(press.At - press.From)) * gearing * frame.Sign(free.Along))))
                .IfNone(() => frame.Delta(press.From, press.At).IfNone(Vector2.Zero));
            Seq<HandlePoint> targets = from point in moving
                                       let at = frame.Plane.Constrained(point.At + travel)
                                       select point with { At = press.Modifiers.Shift == Snaps ? at : dimensions.Fold(at, (held, free) => frame.Stepped(held, free.Along, 0, spacing)) };
            Seq<Vector2> detents = (resting + still).Map(static point => point.At);
            Option<Vector2> detent = !fine && targets is [var only] ? frame.Nearest(only.At, detents, metrics[Metric.Reach]).Bind(index => detents.At(index)) : None;
            return (Points.DraggedOut && !kept.Contains(press.At) ? Points.Removed(start.Value, [key]) : None).Map(start.Rebuilt)
                .IfNone(() => Moved(start, detent.Map(to => targets.Map(target => target with { At = to })).IfNone(targets), press.Modifiers) with { Detent = detent });
        }
    }

    private State Moved(State start, Seq<HandlePoint> targets, KeyModifiers modifiers) => start.Rebuilt(Points.Moved(start.Value, targets, modifiers));

    private Option<Session<State>> Moving(HitTarget aim, PlotFrame frame)
        => from point in Aimed(aim)
           where !aim.Scene.Owners(aim.Owner.Layout.Path.Init).Exists(static owner => owner.Part is Viewport)
           select Session(DragCursor(frame)) with {
               Step = (start, gesture) => gesture.SwitchPartially(
                   (Handles: this, Start: start, Point: point, Frame: frame, Dimensions: frame.Plane.Dimensions, Notch: Extent(aim, point.Key)),
                   @default: static (_, _) => Option<State>.None,
                   scroll: static (held, scroll) => {
                       Seq<(PhysicalAxis Along, int Count)> steps = held.Dimensions
                           .Map(free => (free.Along, Count: (int)short.CreateSaturating((held.Dimensions.Count > 1 ? free.Along : scroll.Along).Of(scroll.Delta) / held.Notch)))
                           .Filter(static step => step.Count is not 0);
                       return Some(steps.IsEmpty ? held.Start
                           : held.Handles.Moved(held.Start, [held.Point with { At = steps.Fold(held.Point.At, (moved, step) => held.Frame.Stepped(moved, step.Along, step.Count, held.Notch)) }], scroll.Modifiers));
                   },
                   rotate: static (held, rotate) => held.Frame.Plane.Rotated(held.Point.At, rotate.Rotation).Map(to => held.Handles.Moved(held.Start, [held.Point with { At = to }], rotate.Modifiers))),
           };

    private Option<Reply> Nudged(HitTarget aim, KeyModifiers modifiers, Func<HandlePoint, Vector2> move)
        => Aimed(aim).Bind(point => Stepped(start => Some(Moved(start, [point with { At = move(point) }], modifiers))));

    private Option<Reply> Incrementing(HitTarget aim, PlotFrame frame, KeyModifiers modifiers, int sign)
        => Aimed(aim).Bind(point => Stepped(start => Points.Incremented(start.Value, point.Key, sign).Map(value => start with { Value = value })))
            || Nudged(aim, modifiers, point => frame.Stepped(point.At, PhysicalAxis.Horizontal, sign, Extent(aim, point.Key)));

    // --- [READS]

    internal override Option<Seq<Key>> Revealed(LayoutNode layout) => Selection.Lead.Map(lead => layout.Path.Add(s_layer).Add(lead));

    internal override HashSet<Seq<Key>> Offers(LayoutNode owner)
        => toHashSet(owner.Path.Cons(owner.Children.Find(static child => child.View.Key == s_layer).Map(static layer => layer.Children.Map(static handle => handle.Path)).IfNone([])));

    private static Seq<Key> Layer(HitTarget aim) => aim.Owner.Layout.Path.Add(s_layer);

    private static HashMap<Metric, float> Metrics(HitTarget aim, Key key)
        => aim.Scene.Index.Find(Layer(aim).Add(key)).Map(static drawn => drawn.Style).IfNone(() => aim.Owner.Layout.Styled(StyleRole.Handle)).Metrics;

    private static Option<PlotFrame> Framed(HitTarget aim) => aim.Scene.Index.Find(Layer(aim)).Bind(plot => plot.Plotted(aim.Owner.Bounds.Location + plot.Frame.Location));

    private static Option<Key> HitKey(HitTarget aim) => Some(Layer(aim)).Filter(layer => aim.Hit.StartsWith(layer)).Bind(layer => aim.Hit.At(layer.Count));

    private static CursorShape DragCursor(PlotFrame frame) => frame.Plane is PlotPlane.Track track ? CursorShape.Resizing(track.Along) : CursorShape.Move;

    private Seq<Key> Keys(TValue value) => Points.Read(value).Map(static point => point.Key);

    private Option<HandlePoint> Aimed(HitTarget aim) {
        Seq<HandlePoint> points = Points.Read(Value);
        return (HitKey(aim) || Selection.Lead || (points is [var only] ? Some(only.Key) : None)).Bind(key => points.Find(point => point.Key == key));
    }

    private Option<Key> Nearest(Vector2 target, PlotFrame frame) {
        Seq<HandlePoint> read = Points.Read(Value);
        return frame.Nearest(target, read.Map(static point => point.At), float.PositiveInfinity).Bind(index => read.At(index)).Map(static point => point.Key);
    }

    private static float Extent(HitTarget aim, Key key) => Metrics(aim, key)[Metric.Extent];

    private sealed record State(TValue Value, Selection Selection) {
        internal Option<Vector2> Detent { get; init; }
        internal Option<Figure> Outline { get; init; }

        internal State Rebuilt((TValue Value, HashMap<Key, Option<Key>> Renames) changed) => new(changed.Value, Selection.Renamed(changed.Renames));
    }
}
