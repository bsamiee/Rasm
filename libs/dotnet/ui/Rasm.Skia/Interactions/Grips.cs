using System.ComponentModel;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;

namespace Rasm.Skia.Interactions;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct Grip(Key Key, Vector2 At);

public closed record Adjustment {
    public sealed record Step(int Count, StepSize StepSize) : Adjustment;

    public sealed record End(int Sign) : Adjustment;

    public sealed record Number(double Value) : Adjustment;
}

public sealed record GripEdit<T>(T Value, HashMap<Key, Option<Key>> Renames = default) where T : notnull {
    public static implicit operator GripEdit<T>(T value) => new(value);
}

public sealed record Grips<T>(Func<T, Seq<Grip>> Read, Func<T, Seq<Grip>, KeyModifiers, GripEdit<T>> Moved) where T : notnull {
    [Description("What a press between the grips does. It gives the value and the grip the drag goes on with, and gets the nearest grip")]
    public Option<Func<T, Vector2, Option<Key>, KeyModifiers, Option<(T Value, Key Key)>>> Placed { get; init; }

    public Option<Func<T, Seq<Key>, Option<GripEdit<T>>>> Removed { get; init; }

    [Description("Whether a grip dragged out of the plot is removed")]
    public bool DraggedOut { get; init; }

    [Description("What turning the wheel over a held grip does, by the part of the grip's size it turned")]
    public Option<Func<T, Key, float, Option<T>>> Spread { get; init; }

    [Description("How the number of a grip answers arrow keys, the wheel, assistive technology and typing. The axis of a one-dimensional plane answers without it")]
    public Option<Func<T, Key, Adjustment, Option<T>>> Adjusted { get; init; }

    [Description("A press anywhere takes the nearest grip from where it is")]
    public Grips<T> Grasped()
        => this with { Placed = Some(static (T value, Vector2 _, Option<Key> nearest, KeyModifiers _) => nearest.Map(key => (Value: value, Key: key))) };

    [Description("Shows the grips at other positions than the value holds")]
    public Grips<T> Through(Func<Vector2, Vector2> shown, Func<Vector2, Vector2> held)
        => Landed((_, _, at, _) => held(at)) with { Read = value => Read(value).Map(grip => grip with { At = shown(grip.At) }) };

    [Description("A coarse drag lands on a lattice with this many divisions along each axis")]
    public Grips<T> OnLattice(float along = 20f, float up = 20f) {
        Vector2 divisions = new(along, up);
        return Landed((value, key, to, modifiers) => modifiers.StepSize == StepSize.Coarse
            ? Vector2.ConditionalSelect(Vector2.Equals(From(value, key), to), to, Vector2.Round(to * divisions) / divisions)
            : to);

        Vector2 From(T value, Option<Key> key)
            => key.Bind(held => Read(value).Find(grip => grip.Key == held)).Map(static grip => grip.At).IfNone(new Vector2(float.NaN));
    }

    private Grips<T> Landed(Func<T, Option<Key>, Vector2, KeyModifiers, Vector2> land)
        => this with {
            Moved = (value, targets, modifiers) => Moved(value, targets.Map(target => target with { At = land(value, target.Key, target.At, modifiers) }).Strict(), modifiers),
            Placed = Placed.Map<Func<T, Vector2, Option<Key>, KeyModifiers, Option<(T Value, Key Key)>>>(place =>
                (value, at, nearest, modifiers) => place(value, land(value, None, at, modifiers), nearest, modifiers)),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Grips {
    private static readonly Seq<UnitPoint> s_anchors = from y in Fraction.Partition(3) from x in Fraction.Partition(3) select new UnitPoint(x, y);

    // --- [VALUES]

    public static Grips<UnitPoint> Point { get; } = Fixed(Lens<UnitPoint, Vector2>.New(static point => point.Vector, static to => _ => UnitPoint.Clamped(to)));

    public static Grips<UnitLine> Line { get; } = Fixed(
        Lens<UnitLine, Vector2>.New(static line => line.From.Vector, static to => line => line with { From = UnitPoint.Clamped(to) }),
        Lens<UnitLine, Vector2>.New(static line => line.To.Vector, static to => line => line with { To = UnitPoint.Clamped(to) }),
        Lens<UnitLine, Vector2>.New(static line => line.At(Fraction.Half).Vector, static to => line => line.Shifted(to - line.At(Fraction.Half).Vector))) with {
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

    public static Grips<UnitRect> Rect(Option<Factor> aspect)
        => Fixed(s_anchors.Map(anchor => Lens<UnitRect, Vector2>.New(
            rect => rect.At(anchor).Vector, to => rect => rect.Moved(anchor, UnitPoint.Clamped(to), aspect)))) with { Placed = None };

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

    public static Grips<Shares> Shares(PhysicalAxis along, double least = 0d) {
        return Of<Shares>(
            shares => Numbered(shares.Edges.Tail.Init.Map(edge => along.With(UnitPoint.Center.Vector, (float)edge))),
            (shares, target, _) => Traded(shares, target.Key, edge => along.Of(target.At) - edge)) with {
            Placed = None,
            Adjusted = Some((Shares shares, Key key, Adjustment change) => Traded(shares, key, edge => change switch {
                Adjustment.Step { Count: var count, StepSize.Factor: var factor } => count * factor * Scale.Percent.Step,
                Adjustment.End { Sign: var sign } => sign,
                Adjustment.Number { Value: var value } => value - edge,
            })),
        };

        Option<Shares> Traded(Shares shares, Key key, Func<double, double> amount)
            => from index in Index(key).Filter(held => held + 1 < shares.Rows.Count)
               from traded in shares.Traded(index, amount(shares.Edges[index + 1]), least).ToOption()
               select traded;
    }

    // --- [FORMS]

    [Description("Grips that are read together and placed one at a time. A press between them moves the nearest")]
    public static Grips<T> Of<T>(Func<T, Seq<Grip>> read, Func<T, Grip, KeyModifiers, Option<T>> place) where T : notnull
        => new(read, (value, targets, modifiers) => targets.Fold(value, (held, target) => place(held, target, modifiers).IfNone(held))) {
            Placed = Some((T value, Vector2 at, Option<Key> nearest, KeyModifiers modifiers) =>
                from key in nearest
                from placed in place(value, new Grip(key, at), modifiers)
                select (Value: placed, Key: key)),
        };

    public static Grips<T> Fixed<T>(params Seq<Lens<T, Vector2>> lenses) where T : notnull
        => Of<T>(value => Numbered(lenses.Map(lens => lens.Get(value))), (value, target, _) => lenses.At(target.Key).Map(lens => lens.Set(target.At, value)));

    public static Grips<T> Along<T>(PhysicalAxis along, Lens<T, float> value) where T : notnull
        => Fixed(lens(value, Lens<float, Vector2>.New(at => along.With(UnitPoint.Center.Vector, at), at => _ => along.Of(at))));

    [Description("One grip for each item, added by a press between them and removed by dragging out. An order keeps the items sorted, and the grips keep their identity")]
    public static Grips<T> Listed<T, TItem>(Func<T, Seq<TItem>> items, Func<TItem, Vector2> at, Func<TItem, Vector2, Option<TItem>> moved,
        Func<T, Seq<TItem>, Option<T>> rebuilt, Func<T, Vector2, Option<TItem>> made, Option<Comparison<TItem>> order = default) where T : notnull {
        return new(value => Numbered(items(value).Map(at)), (value, targets, _) => {
            HashMap<Key, Vector2> positions = HashMap<Key, Vector2>().AddOrUpdateRange(targets.Map(static target => (target.Key, target.At)));
            Seq<(Key Key, TItem Item)> held = Entries(items(value));
            return held.Traverse(entry => positions.Find(entry.Key).Map(to => moved(entry.Item, to)).IfNone(Some(entry.Item)).Map(item => (entry.Key, Item: item))).As()
                .Bind(shifted => Rebuilt(value, held, shifted)).IfNone(value);
        }) {
            Placed = Some((T value, Vector2 to, Option<Key> _, KeyModifiers _) =>
                from item in made(value, to)
                let grown = Entries(items(value).Add(item))
                let ordered = Ordered(grown)
                from index in ordered.Map(static entry => entry.Key).Position(Keyed(grown.Count - 1))
                from edited in rebuilt(value, ordered.Map(static entry => entry.Item))
                select (Value: edited, Key: Keyed(index))),
            Removed = Some((T value, Seq<Key> keys) => {
                Seq<(Key Key, TItem Item)> held = Entries(items(value));
                HashSet<Key> gone = toHashSet(keys);
                return Rebuilt(value, held, held.Filter(entry => !gone.Contains(entry.Key)));
            }),
            DraggedOut = true,
        };

        static Seq<(Key Key, TItem Item)> Entries(Seq<TItem> held) => held.Map(static (item, index) => (Key: Keyed(index), Item: item)).Strict();

        Seq<(Key Key, TItem Item)> Ordered(Seq<(Key Key, TItem Item)> entries) => order
            .Map(comparison => toSeq(entries.OrderBy(static held => held.Item, System.Collections.Generic.Comparer<TItem>.Create(comparison))).Strict()).IfNone(entries);

        Option<GripEdit<T>> Rebuilt(T value, Seq<(Key Key, TItem Item)> affected, Seq<(Key Key, TItem Item)> changed) {
            Seq<(Key Key, TItem Item)> ordered = Ordered(changed);
            return from edited in rebuilt(value, ordered.Map(static held => held.Item))
                   let renamed = toHashMap(ordered.Map(static (held, index) => (held.Key, Keyed(index))))
                   select new GripEdit<T>(edited, toHashMap(affected.Map(held => (held.Key, renamed.Find(held.Key)))));
        }
    }

    public static Grips<T> Indexed<T>(Lens<T, Seq<Vector2>> points, Option<Func<Vector2, Vector2>> made = default, Option<Comparison<Vector2>> order = default) where T : notnull
        => Listed(points.Get, static at => at, static (_, to) => Some(to), (value, held) => Some(points.Set(held, value)),
            (_, at) => Some(made.Fold(at, static (point, place) => place(point))), order);

    // --- [KEYS]

    extension<TItem>(Seq<TItem> items) {
        internal Option<TItem> At(Key key) => Index(key).Bind(index => items.At(index));
    }

    internal static Seq<Grip> Numbered(Seq<Vector2> values) => values.Map(static (at, index) => new Grip(Keyed(index), at));

    internal static Key Keyed(int index) => new Key.Ordinal((uint)index);

    internal static Option<int> Index(Key key) => key is Key.Ordinal { Index: <= int.MaxValue and var index } ? Some((int)index) : None;

    // --- [RESPONSES]

    private static Option<Response<T>> Reknotted<T>(Response<T> response, Seq<Knot<T>> knots) where T : notnull
        => knots.Count < int.Min(2, response.Knots.Count) ? None : Some(response with { Knots = knots });

    private static Option<Knot<T>> Knotted<T>(Response<T> response, double place) where T : notnull => response.At(place).Map(value => new Knot<T>(place, value));
}
