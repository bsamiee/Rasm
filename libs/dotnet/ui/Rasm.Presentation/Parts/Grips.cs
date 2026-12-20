using System.Numerics;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Plotting;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Presentation.Parts;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct Grip(Key Key, Vector2 At);

public sealed record Grips<T>(Func<T, Seq<Grip>> Read, Func<T, Seq<Grip>, KeyModifiers, (T Value, HashMap<Key, Option<Key>> Renames)> Moved) where T : notnull {
    internal static readonly Func<T, Vector2, Option<Key>, Option<(T Value, Key Key)>> s_fixedPlacement = static (_, _, _) => None;
    internal static readonly Func<T, Seq<Key>, Option<(T Value, HashMap<Key, Option<Key>> Renames)>> s_fixedRemoval = static (_, _) => None;

    public Func<T, Vector2, Option<Key>, Option<(T Value, Key Key)>> Placed { get; init; } = s_fixedPlacement;
    public Func<T, Seq<Key>, Option<(T Value, HashMap<Key, Option<Key>> Renames)>> Removed { get; init; } = s_fixedRemoval;
    public bool DraggedOut { get; init; }
    public Func<T, Key, float, Option<T>> Spread { get; init; } = static (_, _, _) => None;
    public Option<Func<T, Key, int, Gear, Option<T>>> Incremented { get; init; }
    public Option<Func<T, Key, int, Option<T>>> Endpoint { get; init; }
    public Option<Func<T, Key, double, Option<T>>> Assigned { get; init; }

    internal bool Placeable => Placed != s_fixedPlacement;
    internal bool Removable => Removed != s_fixedRemoval;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Grips {

    // --- [STATE]

    private static readonly Seq<Vector2> s_anchors = toSeq(from y in Seq(0f, 0.5f, 1f) from x in Seq(0f, 0.5f, 1f) select new Vector2(x, y));
    private static readonly Vector2 s_middle = new(0.5f);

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
            Placed = (value, at, nearest) => from key in nearest from lens in lenses.At(key) select (lens.Set(at, value), key),
        };

    public static Grips<T> Listed<T, TItem>(Func<T, Seq<TItem>> items, Func<TItem, Vector2> at, Func<TItem, Vector2, Option<TItem>> moved,
        Func<T, Seq<TItem>, Option<T>> rebuilt, Func<T, Vector2, Option<TItem>> made, Option<Comparison<TItem>> order = default) where T : notnull {
        static Seq<(Key Key, TItem Item)> Entries(Seq<TItem> held) => held.Map(static (item, index) => (Key: Keyed(index), Item: item)).Strict();

        Option<(T Value, HashMap<Key, Option<Key>> Renames)> Rebuilt(T value, Seq<(Key Key, TItem Item)> affected, Seq<(Key Key, TItem Item)> changed) {
            Seq<(Key Key, TItem Item)> ordered = order
                .Map(comparison => toSeq(changed.OrderBy(static held => held.Item, System.Collections.Generic.Comparer<TItem>.Create(comparison)))).IfNone(changed).Strict();
            return from edited in rebuilt(value, ordered.Map(static held => held.Item))
                   let renamed = toHashMap(ordered.Map(static (held, index) => (held.Key, Keyed(index))))
                   select (edited, toHashMap(affected.Map(held => (held.Key, renamed.Find(held.Key)))));
        }

        Option<(T Value, Key Key)> Grown(T value, TItem item) {
            Seq<(Key Key, TItem Item)> grown = Entries(items(value).Add(item));
            return from placed in Rebuilt(value, grown, grown)
                   from added in grown.Last
                   from leading in placed.Renames.Find(added.Key).Bind(identity)
                   select (placed.Value, leading);
        }

        return new(value => Numbered(items(value).Map(at)),
            (value, targets, _) => {
                Seq<(Key Key, TItem Item)> held = Entries(items(value));
                HashMap<Key, Vector2> positions = toHashMap(targets.Map(static target => (target.Key, target.At)));
                return held.Traverse(entry => positions.Find(entry.Key).Map(target => moved(entry.Item, target)).IfNone(Some(entry.Item)).Map(item => (entry.Key, Item: item))).As()
                    .Bind(shifted => Rebuilt(value, held, shifted)).IfNone((value, []));
            }) {
            Placed = (value, to, _) => made(value, to).Bind(item => Grown(value, item)),
            Removed = (value, keys) => {
                Seq<(Key Key, TItem Item)> held = Entries(items(value));
                HashSet<Key> gone = toHashSet(keys);
                return Rebuilt(value, held, held.Filter(entry => !gone.Contains(entry.Key)));
            },
            DraggedOut = true,
        };
    }

    public static Grips<T> Indexed<T>(Lens<T, Seq<Vector2>> points, Option<Func<Vector2, Vector2>> made = default, Option<Comparison<Vector2>> order = default) where T : notnull
        => Listed(points.Get, static at => at, static (_, to) => Some(to), (value, held) => Some(points.Set(held, value)),
            (_, at) => Some(made.Fold(at, static (point, place) => place(point))), order);

    public static Grips<T> Along<T>(PlotPlane.Track plane, Lens<T, float> value) where T : notnull
        => Fixed(lens(value, Lens<float, Vector2>.New(along => plane.Along.With(s_middle, along), at => _ => plane.Along.Of(at))));

    public static Grips<UnitPoint> Point { get; } = Fixed(Lens<UnitPoint, Vector2>.New(static point => point.Vector, static to => _ => Unit(to)));

    public static Grips<UnitLine> Line { get; } = Fixed(
        Lens<UnitLine, Vector2>.New(static line => line.From.Vector, static to => line => line with { From = Unit(to) }),
        Lens<UnitLine, Vector2>.New(static line => line.To.Vector, static to => line => line with { To = Unit(to) }),
        Lens<UnitLine, Vector2>.New(static line => Vector2.Lerp(line.From.Vector, line.To.Vector, 0.5f),
            static to => line => Slid(line, to - Vector2.Lerp(line.From.Vector, line.To.Vector, 0.5f)))) with {
        Placed = Grips<UnitLine>.s_fixedPlacement,
    };

    public static Grips<UnitRect> Rect(Option<Factor> aspect)
        => Fixed(s_anchors.Map(anchor => Lens<UnitRect, Vector2>.New(
            rect => Vector2.Lerp(rect.Low.Vector, rect.High.Vector, anchor),
            to => rect => Bounded(Locked(Resized(new SKRect(rect.Low.X, rect.Low.Y, rect.High.X, rect.High.Y),
                anchor, Vector2.Clamp(to, Vector2.Zero, Vector2.One)), anchor, aspect).Standardized).IfNone(rect)))) with {
            Placed = Grips<UnitRect>.s_fixedPlacement,
        };

    public static Grips<ColorRamp> Ramp { get; } = Listed(
        static (ColorRamp ramp) => ramp.Stops,
        static stop => new Vector2(stop.At, s_middle.Y),
        static (stop, to) => Fraction.Validated(to.X).ToOption().Map(at => stop with { At = at }),
        static (ramp, stops) => stops.IsEmpty ? None : Some(ramp.WithStops(stops)),
        static (ramp, at) =>
            from position in Fraction.Validated(at.X).ToOption()
            from color in ramp.At(position)
            select new Stop(color, position),
        Some<Comparison<Stop>>(static (left, right) => left.At.CompareTo(right.At)));

    public static Grips<ToneCurve> Curve { get; } = Listed(
        static (ToneCurve curve) => curve.Knots,
        static knot => knot.Vector,
        static (_, to) => Some(Unit(to)),
        static (_, knots) => ToneCurve.Validated(knots).ToOption(),
        static (curve, at) => Fraction.Validated(at.X).ToOption().Map(input => new UnitPoint(input, curve.At(input))),
        Some<Comparison<UnitPoint>>(static (left, right) => left.X.CompareTo(right.X)));

    public static Grips<Seq<Factor>> Divisions(PhysicalAxis along) => Divisions(along, 0.02f);

    public static Grips<Seq<Factor>> Divisions(PhysicalAxis along, float minShare) {
        float floor = float.Clamp(minShare, 0.001f, 0.45f);
        return new Grips<Seq<Factor>>(
            weights => Numbered(TrackPartition.FromWidths(weights.Map(static weight => (float)weight)).Edges.Tail.Init.Map(edge => along.With(s_middle, edge))),
            (weights, targets, _) => {
                Seq<float> edges = TrackPartition.FromWidths(weights.Map(static weight => (float)weight)).Edges.Tail.Init.Strict();
                if (edges.IsEmpty) return (weights, []);
                float bound = float.Min(floor, 1f / (weights.Count + 1));
                HashMap<Key, float> moved = toHashMap(targets.Map(target => (target.Key, float.Clamp(along.Of(target.At), bound, 1f - bound))));
                Seq<float> updated = edges.Map((edge, index) => moved.Find(Keyed(index)).Match(
                    Some: wanted => {
                        float low = index > 0 ? edges[index - 1] + bound : bound;
                        float high = index + 1 < edges.Count ? edges[index + 1] - bound : 1f - bound;
                        return low <= high ? float.Clamp(wanted, low, high) : edge;
                    },
                    None: () => edge)).Strict();
                return (Weighed(updated, weights.Sum(static weight => (double)(float)weight)).IfNone(weights), []);
            }) {
            Placed = Grips<Seq<Factor>>.s_fixedPlacement,
            Removed = Grips<Seq<Factor>>.s_fixedRemoval,
            DraggedOut = false,
            Incremented = Some<Func<Seq<Factor>, Key, int, Gear, Option<Seq<Factor>>>>((weights, key, steps, gear) => {
                Seq<float> edges = TrackPartition.FromWidths(weights.Map(static weight => (float)weight)).Edges.Tail.Init.Strict();
                float bound = float.Min(floor, 1f / float.Max(2f, weights.Count + 1));
                float delta = steps * (float)gear.Factor * 0.02f;
                return key switch {
                    Key.Ordinal { Index: var raw } when (int)raw < edges.Count => ((int)raw) is var index
                        ? Weighed(edges.Map((edge, at) => at == index
                            ? float.Clamp(edge + delta, index > 0 ? edges[index - 1] + bound : bound,
                                index + 1 < edges.Count ? edges[index + 1] - bound : 1f - bound)
                            : edge), weights.Sum(static weight => (double)(float)weight))
                        : None,
                    Key.Ordinal or Key.Named or Key.Position or Key.Slot or Key.Path => None,
                };
            }),
        };
    }

    // --- [KEYS]

    internal static Seq<Grip> Numbered(Seq<Vector2> values) => values.Map(static (at, index) => new Grip(Keyed(index), at));

    internal static Key Keyed(int index) => new Key.Ordinal((uint)index);

    // --- [UNIT_VALUES]

    private static UnitPoint Unit(Vector2 at) => new(Fraction.Clamped(at.X), Fraction.Clamped(at.Y));

    private static UnitLine Slid(UnitLine line, Vector2 by) {
        Vector2 kept = Vector2.Clamp(by, -Vector2.Min(line.From.Vector, line.To.Vector), Vector2.One - Vector2.Max(line.From.Vector, line.To.Vector));
        return new UnitLine(Unit(line.From.Vector + kept), Unit(line.To.Vector + kept));
    }

    private static SKRect Resized(SKRect bounds, Vector2 anchor, Vector2 at)
        => anchor == s_middle
            ? SKRect.Create(float.Clamp(at.X - bounds.Width / 2f, 0f, 1f - bounds.Width),
                float.Clamp(at.Y - bounds.Height / 2f, 0f, 1f - bounds.Height), bounds.Width, bounds.Height)
            : new SKRect(anchor.X is 0f ? at.X : bounds.Left, anchor.Y is 0f ? at.Y : bounds.Top, anchor.X is 1f ? at.X : bounds.Right, anchor.Y is 1f ? at.Y : bounds.Bottom);

    private static SKRect Locked(SKRect moved, Vector2 anchor, Option<Factor> aspect)
        => aspect.Map(static wide => (float)wide).Map(wide => anchor switch {
            { X: not 0.5f, Y: 0f } => moved with { Top = moved.Bottom - float.Abs(moved.Width) / wide },
            { X: not 0.5f } => moved with { Bottom = moved.Top + float.Abs(moved.Width) / wide },
            { Y: not 0.5f } => moved with { Right = moved.Left + float.Abs(moved.Height) * wide },
            _ => moved,
        }).IfNone(moved);

    private static Option<UnitRect> Bounded(SKRect edges)
        => edges is { Left: >= 0f, Top: >= 0f, Right: <= 1f, Bottom: <= 1f } && edges.Left < edges.Right && edges.Top < edges.Bottom
            ? Some(new UnitRect(Unit(new Vector2(edges.Left, edges.Top)), Unit(new Vector2(edges.Right, edges.Bottom))))
            : None;

    // --- [DIVISIONS]

    private static Option<Seq<Factor>> Weighed(Seq<float> edges, double total)
        => toSeq(0f.Cons(edges).Add(1f).Window(2, pair => Factor.Validated((float)((pair[1] - pair[0]) * total)))).Traverse(static weight => weight).As().ToOption();
}
