using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using SkiaSharp;

namespace Rasm.Skia.Interactions;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct Grip(Key Key, Vector2 At);

public sealed record Grips<T>(Func<T, Seq<Grip>> Read, Func<T, Seq<Grip>, KeyModifiers, (T Value, HashMap<Key, Option<Key>> Renames)> Moved) where T : notnull {
    public Option<Func<T, Vector2, Option<Key>, KeyModifiers, Option<(T Value, Key Key)>>> Placed { get; init; }
    public Option<Func<T, Seq<Key>, Option<(T Value, HashMap<Key, Option<Key>> Renames)>>> Removed { get; init; }
    public bool DraggedOut { get; init; }
    public Func<T, Key, float, Option<T>> Spread { get; init; } = static (_, _, _) => None;
    public Option<Func<T, Key, int, StepSize, KeyModifiers, Option<T>>> Incremented { get; init; }
    public Option<Func<T, Key, int, Option<T>>> Endpoint { get; init; }
    public Option<Func<T, Key, double, Option<T>>> Assigned { get; init; }

    public Grips<T> Grasped()
        => this with { Placed = Some<Func<T, Vector2, Option<Key>, KeyModifiers, Option<(T Value, Key Key)>>>(static (value, _, nearest, _) => nearest.Map(key => (value, key))) };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Grips {
    private static readonly Seq<UnitPoint> s_anchors = from y in Fraction.Partition(3) from x in Fraction.Partition(3) select new UnitPoint(x, y);

    public static Grips<UnitPoint> Point { get; } = Fixed(Lens<UnitPoint, Vector2>.New(static point => point.Vector, static to => _ => UnitPoint.Clamped(to)));

    public static Grips<UnitLine> Line { get; } = Fixed(
        Lens<UnitLine, Vector2>.New(static line => line.From.Vector, static to => line => line with { From = UnitPoint.Clamped(to) }),
        Lens<UnitLine, Vector2>.New(static line => line.To.Vector, static to => line => line with { To = UnitPoint.Clamped(to) }),
        Lens<UnitLine, Vector2>.New(static line => line.At(Fraction.Half).Vector, static to => line => Slid(line, to - line.At(Fraction.Half).Vector))) with {
        Placed = None,
    };

    public static Grips<ColorRamp> Ramp { get; } = Listed(
        static (ColorRamp ramp) => ramp.Stops,
        static stop => new Vector2(stop.At, Fraction.Half),
        static (stop, to) => Fraction.Validated(to.X).ToOption().Map(at => stop with { At = at }),
        static (ramp, stops) => stops.IsEmpty ? None : Some(ramp.WithStops(stops)),
        static (ramp, at) =>
            from position in Fraction.Validated(at.X).ToOption()
            from color in ramp.At(position)
            select new RampStop(color, position),
        Some<Comparison<RampStop>>(static (left, right) => left.At.CompareTo(right.At)));

    public static Grips<Response<double>> Curve(Scale along, Scale up)
        => Listed(
            static (Response<double> response) => response.Knots,
            knot => new Vector2(along.Share(knot.At), up.Share(knot.Value)),
            (_, to) => Some(new Knot<double>(along.Positioned(to.X, StepSize.Fine), up.Positioned(to.Y, StepSize.Fine))),
            Reknotted,
            (response, at) => Knotted(response, along.Positioned(at.X, StepSize.Fine)),
            Some<Comparison<Knot<double>>>(static (left, right) => left.At.CompareTo(right.At)));

    public static Grips<Response<T>> Knots<T>(PhysicalAxis axis, Scale along) where T : notnull
        => Listed(
            static (Response<T> response) => response.Knots,
            knot => axis.With(UnitPoint.Center.Vector, along.Share(knot.At)),
            (knot, to) => Some(knot with { At = along.Positioned(axis.Of(to), StepSize.Fine) }),
            Reknotted,
            (response, at) => Knotted(response, along.Positioned(axis.Of(at), StepSize.Fine)),
            Some<Comparison<Knot<T>>>(static (left, right) => left.At.CompareTo(right.At)));

    public static Grips<Shares> Shares(PhysicalAxis along)
        => new(
            shares => Numbered(shares.Edges.Tail.Init.Map(edge => along.With(UnitPoint.Center.Vector, (float)edge))),
            (shares, targets, _) => (targets.Fold(shares, (held, target) => Traded(held, target.Key, edge => along.Of(target.At) - edge).IfNone(held)), [])) {
            Incremented = Some<Func<Shares, Key, int, StepSize, KeyModifiers, Option<Shares>>>((shares, key, steps, size, _) => Traded(shares, key, _ => steps * Scale.Percent.Step * size.Factor)),
            Assigned = Some<Func<Shares, Key, double, Option<Shares>>>((shares, key, target) => Traded(shares, key, edge => target - edge)),
        };

    extension<TItem>(Seq<TItem> items) {
        internal Option<TItem> At(Key key)
            => key switch {
                Key.Ordinal ordinal => items.At(int.CreateSaturating(ordinal.Index)),
                Key.Named or Key.Position or Key.Slot or Key.Path => None,
            };
    }

    // --- [FORMS]

    public static Grips<T> Fixed<T>(params Seq<Lens<T, Vector2>> lenses) where T : notnull
        => new(value => Numbered(lenses.Map(lens => lens.Get(value))),
            (value, targets, _) => (targets.Fold(value, (held, target) => lenses.At(target.Key).Map(lens => lens.Set(target.At, held)).IfNone(held)), [])) {
            Placed = Some<Func<T, Vector2, Option<Key>, KeyModifiers, Option<(T Value, Key Key)>>>((value, at, nearest, _) =>
                from key in nearest from lens in lenses.At(key) select (lens.Set(at, value), key)),
        };

    public static Grips<T> Listed<T, TItem>(Func<T, Seq<TItem>> items, Func<TItem, Vector2> at, Func<TItem, Vector2, Option<TItem>> moved,
        Func<T, Seq<TItem>, Option<T>> rebuilt, Func<T, Vector2, Option<TItem>> made, Option<Comparison<TItem>> order = default) where T : notnull {
        static Seq<(Key Key, TItem Item)> Entries(Seq<TItem> held) => held.Map(static (item, index) => (Key: Keyed(index), Item: item)).Strict();

        Seq<(Key Key, TItem Item)> Ordered(Seq<(Key Key, TItem Item)> entries) => order
            .Map(comparison => toSeq(entries.OrderBy(static held => held.Item, System.Collections.Generic.Comparer<TItem>.Create(comparison))).Strict()).IfNone(entries);

        Option<(T Value, HashMap<Key, Option<Key>> Renames)> Rebuilt(T value, Seq<(Key Key, TItem Item)> affected, Seq<(Key Key, TItem Item)> changed) {
            Seq<(Key Key, TItem Item)> ordered = Ordered(changed);
            return from edited in rebuilt(value, ordered.Map(static held => held.Item))
                   let renamed = toHashMap(ordered.Map(static (held, index) => (held.Key, Keyed(index))))
                   select (edited, toHashMap(affected.Map(held => (held.Key, renamed.Find(held.Key)))));
        }

        return new(value => Numbered(items(value).Map(at)),
            (value, targets, _) => {
                Seq<(Key Key, TItem Item)> held = Entries(items(value));
                HashMap<Key, Vector2> positions = targets.Fold(HashMap<Key, Vector2>(), static (map, target) => map.AddOrUpdate(target.Key, target.At));
                return held.Traverse(entry => positions.Find(entry.Key).Map(target => moved(entry.Item, target)).IfNone(Some(entry.Item)).Map(item => (entry.Key, Item: item))).As()
                    .Bind(shifted => Rebuilt(value, held, shifted)).IfNone((value, []));
            }) {
            Placed = Some<Func<T, Vector2, Option<Key>, KeyModifiers, Option<(T Value, Key Key)>>>((value, to, _, _) =>
                from item in made(value, to)
                let grown = Entries(items(value).Add(item))
                let ordered = Ordered(grown)
                from index in ordered.Map(static entry => entry.Key).Position(Keyed(grown.Count - 1))
                from edited in rebuilt(value, ordered.Map(static entry => entry.Item))
                select (edited, Keyed(index))),
            Removed = Some<Func<T, Seq<Key>, Option<(T Value, HashMap<Key, Option<Key>> Renames)>>>((value, keys) => {
                Seq<(Key Key, TItem Item)> held = Entries(items(value));
                HashSet<Key> gone = toHashSet(keys);
                return Rebuilt(value, held, held.Filter(entry => !gone.Contains(entry.Key)));
            }),
            DraggedOut = true,
        };
    }

    public static Grips<T> Indexed<T>(Lens<T, Seq<Vector2>> points, Option<Func<Vector2, Vector2>> made = default, Option<Comparison<Vector2>> order = default) where T : notnull
        => Listed(points.Get, static at => at, static (_, to) => Some(to), (value, held) => Some(points.Set(held, value)),
            (_, at) => Some(made.Fold(at, static (point, place) => place(point))), order);

    public static Grips<T> Along<T>(PlotPlane.Track plane, Lens<T, float> value) where T : notnull
        => Fixed(lens(value, Lens<float, Vector2>.New(along => plane.Along.With(UnitPoint.Center.Vector, along), at => _ => plane.Along.Of(at)))) with {
            Assigned = Some<Func<T, Key, double, Option<T>>>((held, key, target) => key == Keyed(0) && double.IsFinite(target)
                ? Some(value.Set(plane.Axis.Constrained((float)target), held))
                : None),
        };

    public static Grips<UnitRect> Rect(Option<Factor> aspect)
        => Fixed(s_anchors.Map(anchor => Lens<UnitRect, Vector2>.New(
            rect => rect.At(anchor).Vector,
            to => rect => anchor == UnitPoint.Center
                ? rect.Centered(UnitPoint.Clamped(to))
                : Bounded(Resized(rect, anchor.Vector, to, aspect).Standardized).IfNone(rect)))) with {
            Placed = None,
        };

    public static Grips<Seq<Factor>> Divisions(PhysicalAxis along, float minShare = 0.02f)
        => new(
            weights => Numbered(DivisionEdges(weights).Map(edge => along.With(UnitPoint.Center.Vector, edge))),
            (weights, targets, _) => {
                HashMap<Key, float> moved = targets.Fold(HashMap<Key, float>(), (map, target) => map.AddOrUpdate(target.Key, along.Of(target.At)));
                return (Divided(weights, minShare, (index, _) => moved.Find(Keyed(index))).IfNone(weights), []);
            }) {
            Incremented = Some<Func<Seq<Factor>, Key, int, StepSize, KeyModifiers, Option<Seq<Factor>>>>((weights, key, steps, size, _) =>
                DivisionAt(weights, key, minShare, edge => {
                    double step = minShare is > 0f and < float.PositiveInfinity ? Math.Min(minShare, 1d / weights.Count) : 1d / (weights.Count * StepSize.Coarse.Factor);
                    return (float)(edge + steps * size.Factor * step);
                })),
            Endpoint = Some<Func<Seq<Factor>, Key, int, Option<Seq<Factor>>>>((weights, key, sign) =>
                sign is 0 ? None : DivisionAt(weights, key, minShare, _ => sign > 0 ? 1f : 0f)),
            Assigned = Some<Func<Seq<Factor>, Key, double, Option<Seq<Factor>>>>((weights, key, target) =>
                double.IsFinite(target) ? DivisionAt(weights, key, minShare, _ => (float)double.Clamp(target, 0d, 1d)) : None),
        };

    // --- [KEYS]

    internal static Seq<Grip> Numbered(Seq<Vector2> values) => values.Map(static (at, index) => new Grip(Keyed(index), at));

    internal static Key Keyed(int index) => new Key.Ordinal((uint)index);

    // --- [ANSWERS]

    private static Option<Response<T>> Reknotted<T>(Response<T> response, Seq<Knot<T>> knots) where T : notnull
        => knots.Count < int.Min(2, response.Knots.Count) ? None : Some(response with { Knots = knots });

    private static Option<Knot<T>> Knotted<T>(Response<T> response, double place) where T : notnull => response.At(place).Map(value => new Knot<T>(place, value));

    private static Option<Shares> Traded(Shares shares, Key key, Func<double, double> amount)
        => key is Key.Ordinal { Index: <= int.MaxValue and var index } && (int)index + 1 < shares.Rows.Count
            ? shares.Traded((int)index, amount(shares.Edges[(int)index + 1])).ToOption() : None;

    // --- [UNIT_VALUES]

    private static UnitLine Slid(UnitLine line, Vector2 by) {
        Vector2 kept = Vector2.Clamp(by, -Vector2.Min(line.From.Vector, line.To.Vector), Vector2.One - Vector2.Max(line.From.Vector, line.To.Vector));
        return new UnitLine(UnitPoint.Clamped(line.From.Vector + kept), UnitPoint.Clamped(line.To.Vector + kept));
    }

    private static SKRect Resized(UnitRect rect, Vector2 anchor, Vector2 to, Option<Factor> aspect) {
        SKRect bounds = new(rect.Low.X, rect.Low.Y, rect.High.X, rect.High.Y);
        Vector2 at = Vector2.Clamp(to, Vector2.Zero, Vector2.One);
        return aspect.Map(static wide => (float)wide).Match(
            Some: wide => Locked(bounds, anchor, at, wide),
            None: () => new SKRect(anchor.X is 0f ? at.X : bounds.Left, anchor.Y is 0f ? at.Y : bounds.Top,
                anchor.X is 1f ? at.X : bounds.Right, anchor.Y is 1f ? at.Y : bounds.Bottom));
    }

    private static SKRect Locked(SKRect bounds, Vector2 anchor, Vector2 at, double aspect) {
        (float x, float y) = (float.Lerp(bounds.Right, bounds.Left, anchor.X), float.Lerp(bounds.Bottom, bounds.Top, anchor.Y));
        double wanted = (anchor.X, anchor.Y) switch {
            (0.5f, _) => Distance(anchor.Y, y, at.Y),
            (_, 0.5f) => Distance(anchor.X, x, at.X) / aspect,
            _ => (aspect * Distance(anchor.X, x, at.X) + Distance(anchor.Y, y, at.Y)) / (aspect * aspect + 1d),
        };
        double height = double.Clamp(wanted, 0d, double.Min(Room(anchor.Y, y), Room(anchor.X, x) / aspect));
        (float left, float right) = Edges(anchor.X, x, height * aspect);
        (float top, float bottom) = Edges(anchor.Y, y, height);
        return new SKRect(left, top, right, bottom);

        static float Distance(float side, float origin, float target) => side is 0f ? origin - target : target - origin;

        static double Room(float side, float origin) => side switch { 0f => origin, 1f => 1d - origin, _ => 2d * double.Min(origin, 1d - origin) };

        static (float Low, float High) Edges(float side, float origin, double size)
            => ((float)(origin - (1d - side) * size), (float)(origin + side * size));
    }

    private static Option<UnitRect> Bounded(SKRect edges)
        => edges is { Left: >= 0f, Top: >= 0f, Right: <= 1f, Bottom: <= 1f } && edges.Left < edges.Right && edges.Top < edges.Bottom
            ? Some(new UnitRect(UnitPoint.Clamped(edges.Location), UnitPoint.Clamped(new Vector2(edges.Right, edges.Bottom))))
            : None;

    // --- [DIVISIONS]

    private static Seq<float> DivisionEdges(Seq<Factor> weights)
        => weights.Count < 2 ? [] : TrackPartition.FromWidths(weights.Map(static weight => (float)weight)).Edges.Tail.Init.Strict();

    private static Option<Seq<Factor>> DivisionAt(Seq<Factor> weights, Key key, float minShare, Func<float, float> target)
        => key switch {
            Key.Ordinal { Index: var index } when index < weights.Count - 1 => Divided(weights, minShare,
                (position, edge) => position == index ? Some(target(edge)) : None),
            Key.Ordinal or Key.Named or Key.Position or Key.Slot or Key.Path => None,
        };

    private static Option<Seq<Factor>> Divided(Seq<Factor> weights, float minShare, Func<int, float, Option<float>> place) {
        Seq<float> edges = DivisionEdges(weights);
        float floor = edges.IsEmpty ? 0f : float.Clamp(float.IsFinite(minShare) ? minShare : 0f, 0f, 1f / weights.Count);
        Seq<(float Edge, Option<float> Wanted)> planned = edges.Map((edge, index) => (Edge: edge, Wanted: place(index, edge).Filter(float.IsFinite))).Strict();
        Seq<float> ceilings = planned.FoldBack((Next: 1f, Bounds: Seq<float>()), (state, item) => {
            float limit = item.Wanted.IsSome ? float.Min(float.BitDecrement(state.Next), state.Next - floor) : item.Edge;
            return (limit, limit.Cons(state.Bounds));
        }).Bounds;
        Seq<float> updated = planned.Zip(ceilings).Fold((Prev: 0f, Edges: Seq<float>()), (state, item) => {
            float placed = item.First.Wanted.Map(wanted => {
                float low = float.Max(float.BitIncrement(state.Prev), state.Prev + floor);
                return low <= item.Second ? float.Clamp(wanted, low, item.Second) : item.First.Edge;
            }).IfNone(item.First.Edge);
            return (placed, state.Edges.Add(placed));
        }).Edges;
        return updated == edges ? None : Some(Weighed(weights, edges, updated));
    }

    private static Seq<Factor> Weighed(Seq<Factor> weights, Seq<float> before, Seq<float> after) {
        double total = weights.Sum(static weight => (double)(float)weight);
        Seq<double> adjusted = weights.Zip(Widths(before).Zip(Widths(after))).Map(pair => {
            (double old, double next) = pair.Second;
            double weight = (float)pair.First + (next - old) * total;
            return weight > 0d ? weight : next > 0d ? next * total : (float)pair.First;
        }).Strict();
        double scale = Math.Min(1d, float.MaxValue / adjusted.Max(1d));
        return adjusted.Map(weight => Factor.Clamped((float)(scale * weight))).Strict();

        static Seq<double> Widths(Seq<float> edges)
            => 0f.Cons(edges).Zip(edges.Add(1f)).Map(static pair => (double)pair.Second - pair.First);
    }
}
