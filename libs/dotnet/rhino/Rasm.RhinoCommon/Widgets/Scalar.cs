using System.Collections.Generic;
using AppKit;
using Rasm.RhinoCommon.Documents;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rhino;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Scalar {

    // --- [CASES]

    public sealed record Constant(double Amount) : Scalar;

    public sealed record Read(Bound Of, int Component) : Scalar {
        internal rhino_operation_kind Kind { get; init; } = rhino_operation_kind.component;
    }

    public sealed record Placed(WidgetPart Of, int Axis) : Scalar;

    public sealed record Projected(WidgetPart Of, int Axis) : Scalar;

    public sealed record Pane(Key Owner, Key Control, UnitPoint At, int Axis) : Scalar;

    public sealed record ViewportPoint(UnitPoint At, int Axis) : Scalar;

    public sealed record PointAt(WidgetPart Of) : Scalar;

    public sealed record Proximity(WidgetPart Of) : Scalar {
        public Option<ScalarPoint> At { get; init; }
    }

    public sealed record State(WidgetPart Of) : Scalar {
        internal Option<WidgetStyleState> Test { get; init; }
    }

    public sealed record StateWeight(WidgetPart Of, params Seq<WidgetStyleState> States) : Scalar;

    public sealed record Seen(WidgetPart Of) : Scalar;

    public sealed record Taken(WidgetPart First, WidgetPart Second) : Scalar;

    public sealed record Applied : Scalar {
        internal Applied(rhino_operation_kind operation, Scalar left, Scalar right) => (Operation, Left, Right) = (operation, left, right);

        internal rhino_operation_kind Operation { get; }

        internal Scalar Left { get; }

        internal Scalar Right { get; }
    }

    public sealed record Uniform : Scalar {
        internal Uniform(rhino_operation_kind kind, KeyModifiers modifiers) => (Kind, Modifiers) = (kind, modifiers);

        internal rhino_operation_kind Kind { get; }

        internal KeyModifiers Modifiers { get; }
    }

    // --- [UNIFORMS]

    public static Scalar PointSize { get; } = new Uniform(rhino_operation_kind.point_size, KeyModifiers.None);

    public static Scalar Held(KeyModifiers modifiers) => new Uniform(rhino_operation_kind.modifier, modifiers);

    internal static uint Masked(KeyModifiers modifiers)
        => toSeq(Enum.GetValues<KeyModifiers>()).Filter(modifier => modifiers.HasFlag(modifier)).Fold(0u, static (mask, modifier) => mask | modifier switch {
            KeyModifiers.None => 0u,
            KeyModifiers.Primary => (uint)NSEventModifierMask.CommandKeyMask,
            KeyModifiers.Option => (uint)NSEventModifierMask.AlternateKeyMask,
            KeyModifiers.Shift => (uint)NSEventModifierMask.ShiftKeyMask,
            KeyModifiers.Control => (uint)NSEventModifierMask.ControlKeyMask,
        });

    // --- [CONVERSIONS]

    private static readonly Scalar s_zero = new Constant(0d);
    private static readonly Scalar s_one = new Constant(1d);

    public static implicit operator Scalar(double value)
        => value switch {
            0d when double.IsPositive(value) => s_zero,
            1d => s_one,
            _ => new Constant(value),
        };

    public static implicit operator Scalar(Bound<double> value) => new Read(value, 0);

    public static implicit operator Scalar(Bound<int> value) => new Read(value, 0);

    public static implicit operator Scalar(Bound<bool> value) => new Read(value, 0);

    // --- [OPERATORS]

    private static Scalar Folded(rhino_operation_kind operation, Scalar left, Scalar right)
        => (operation, left, right) switch {
            (_, Constant { Amount: var first }, Constant { Amount: var second }) when Evaluated(operation, first, second).Filter(double.IsFinite) is { IsSome: true } folded
                => folded.Map(static value => (Scalar)value).IfNone(s_zero),
            (rhino_operation_kind.add, Constant { Amount: 0d }, _) or (rhino_operation_kind.multiply, Constant { Amount: 1d }, _) => right,
            (rhino_operation_kind.add or rhino_operation_kind.subtract, _, Constant { Amount: 0d }) => left,
            (rhino_operation_kind.multiply or rhino_operation_kind.divide or rhino_operation_kind.power, _, Constant { Amount: 1d }) => left,
            (rhino_operation_kind.multiply, Constant { Amount: 0d }, _) or (rhino_operation_kind.multiply, _, Constant { Amount: 0d }) => s_zero,
            _ => new Applied(operation, left, right),
        };

    private static Option<double> Evaluated(rhino_operation_kind operation, double left, double right)
        => operation switch {
            rhino_operation_kind.add => left + right,
            rhino_operation_kind.subtract => left - right,
            rhino_operation_kind.multiply => left * right,
            rhino_operation_kind.divide => left / right,
            rhino_operation_kind.minimum => double.MinNumber(left, right),
            rhino_operation_kind.maximum => double.MaxNumber(left, right),
            rhino_operation_kind.less => left < right ? 1d : 0d,
            rhino_operation_kind.equal => left.Equals(right) ? 1d : 0d,
            rhino_operation_kind.power => double.Pow(left, right),
            rhino_operation_kind.logarithm => double.Log(left, right),
            rhino_operation_kind.cosine => left * double.Cos(right),
            rhino_operation_kind.sine => left * double.Sin(right),
            rhino_operation_kind.arctangent => double.Atan2(left, right),
            rhino_operation_kind.constant or rhino_operation_kind.component or rhino_operation_kind.initial or rhino_operation_kind.requested
                or rhino_operation_kind.screen or rhino_operation_kind.placed or rhino_operation_kind.point_at or rhino_operation_kind.proximity or rhino_operation_kind.taken
                or rhino_operation_kind.state or rhino_operation_kind.seen or rhino_operation_kind.modifier or rhino_operation_kind.projected
                or rhino_operation_kind.point_size or rhino_operation_kind.viewport_point or rhino_operation_kind.state_weight => None,
        };

    public static Scalar operator +(Scalar left, Scalar right) => Folded(rhino_operation_kind.add, left, right);

    public static Scalar operator -(Scalar left, Scalar right) => Folded(rhino_operation_kind.subtract, left, right);

    public static Scalar operator -(Scalar value) => 0d - value;

    public static Scalar operator *(Scalar left, Scalar right) => Folded(rhino_operation_kind.multiply, left, right);

    public static Scalar operator /(Scalar left, Scalar right) => Folded(rhino_operation_kind.divide, left, right);

    public static Scalar operator <(Scalar left, Scalar right) => Folded(rhino_operation_kind.less, left, right);

    public static Scalar operator >(Scalar left, Scalar right) => right < left;

    public static Scalar operator <=(Scalar left, Scalar right) => 1d - (right < left);

    public static Scalar operator >=(Scalar left, Scalar right) => right <= left;

    public Scalar Power(Scalar exponent) => Folded(rhino_operation_kind.power, this, exponent);

    public Scalar Logarithm(Scalar @base) => Folded(rhino_operation_kind.logarithm, this, @base);

    public Scalar Min(Scalar other) => Folded(rhino_operation_kind.minimum, this, other);

    public Scalar Max(Scalar other) => Folded(rhino_operation_kind.maximum, this, other);

    public Scalar Is(Scalar other) => Folded(rhino_operation_kind.equal, this, other);

    public Scalar Choose(Scalar then, Scalar otherwise) => this * then + (1d - this) * otherwise;

    public Scalar Cosine(Scalar angle) => Folded(rhino_operation_kind.cosine, this, angle);

    public Scalar Sine(Scalar angle) => Folded(rhino_operation_kind.sine, this, angle);

    public Scalar Arctangent(Scalar x) => Folded(rhino_operation_kind.arctangent, this, x);

    // --- [EVALUATION]

    public double Value(ScalarScope scope)
        => this switch {
            Constant { Amount: var value } => value,
            Read { Of: var bound, Component: var component } => scope.Component(bound, component),
            Pane pane => scope.Control(pane.Owner, pane.Control, pane.At)[pane.Axis],
            ViewportPoint point => scope.Viewport(point.At)[point.Axis],
            Placed { Of: var part, Axis: var axis } => scope.Placed(part, axis),
            Projected { Of: var part, Axis: var axis } => scope.Projected(part, axis),
            Proximity { Of: var part, At: var at } => at.Match(
                Some: point => scope.ProximityAt(part, point.Value(scope)),
                None: () => scope.Proximity(part)),
            PointAt { Of: var part } => scope.PointAt(part),
            State { Of: var part, Test: var test } => test.Map(state => scope.In(part, state) ? 1d : 0d)
                .IfNone(() => toSeq(WidgetStyleState.Items).Filter(state => scope.In(part, state)).Map(static state => (double)state.Lowered).Max(0d)),
            StateWeight { Of: var part, States: var states } => states.Exists(state => scope.In(part, state)) ? 1d : 0d,
            Seen { Of: var part } => scope.Seen(part),
            Taken { First: var first, Second: var second } => scope.Taken(first, second),
            Applied { Operation: var operation, Left: var left, Right: var right } => Evaluated(operation, left.Value(scope), right.Value(scope)).IfNone(double.NaN),
            Uniform { Kind: rhino_operation_kind.point_size } => scope.PointSize,
            Uniform { Modifiers: var modifiers } => scope.Held.HasFlag(modifiers) ? 1d : 0d,
        };
}

public sealed record ScalarPoint(Scalar X, Scalar Y, Scalar Z) {
    public static ScalarPoint AtPane(Key pane, Key control, UnitPoint at) => new(new Scalar.Pane(pane, control, at, 0), new Scalar.Pane(pane, control, at, 1), new Scalar.Pane(pane, control, at, 2));

    public static ScalarPoint AtViewport(UnitPoint at) => new(new Scalar.ViewportPoint(at, 0), new Scalar.ViewportPoint(at, 1), 0d);

    public static ScalarPoint Origin { get; } = Point3d.Origin;

    public static implicit operator ScalarPoint(Point3d at) => new(at.X, at.Y, at.Z);

    public static implicit operator ScalarPoint(Bound<Point3d> at) => new(new Scalar.Read(at, 0), new Scalar.Read(at, 1), new Scalar.Read(at, 2));

    public static ScalarPoint operator +(ScalarPoint place, Vector3d by) => new(place.X + by.X, place.Y + by.Y, place.Z + by.Z);

    public static ScalarPoint On(Plane plane, Scalar x, Scalar y) => On(plane, x, y, 0d);

    public static ScalarPoint On(Plane plane, Scalar x, Scalar y, Scalar z) => ((ScalarPoint)plane.Origin).Offset(plane, x, y, z);

    public static ScalarPoint Polar(Plane plane, Scalar radius, Scalar angle) => ((ScalarPoint)plane.Origin).Around(plane, radius, angle);

    public static ScalarPoint Of(WidgetPart part) => new(new Scalar.Placed(part, 0), new Scalar.Placed(part, 1), new Scalar.Placed(part, 2));

    public static ScalarPoint OnScreen(WidgetPart part) => new(new Scalar.Projected(part, 0), new Scalar.Projected(part, 1), 0d);

    public ScalarPoint Offset(Plane axes, Scalar x, Scalar y) => Offset(axes, x, y, 0d);

    public ScalarPoint Offset(Plane axes, Scalar x, Scalar y, Scalar z)
        => new(
            X + axes.XAxis.X * x + axes.YAxis.X * y + axes.ZAxis.X * z,
            Y + axes.XAxis.Y * x + axes.YAxis.Y * y + axes.ZAxis.Y * z,
            Z + axes.XAxis.Z * x + axes.YAxis.Z * y + axes.ZAxis.Z * z);

    public ScalarPoint Around(Plane axes, Scalar radius, Scalar angle) => Offset(axes, radius.Cosine(angle), radius.Sine(angle));

    public ScalarPoint Toward(ScalarPoint to, Scalar at) => new(X + (to.X - X) * at, Y + (to.Y - Y) * at, Z + (to.Z - Z) * at);

    public Scalar Distance(ScalarPoint other) => ((other.X - X).Power(2d) + (other.Y - Y).Power(2d) + (other.Z - Z).Power(2d)).Power(0.5d);

    public Point3d Value(ScalarScope scope) => new(X.Value(scope), Y.Value(scope), Z.Value(scope));
}

public sealed record ScalarScope(Func<Bound, int, double> Component, Func<WidgetPart, int, double> Placed,
    Func<WidgetPart, WidgetStyleState, bool> In, KeyModifiers Held, double PointSize) {
    public Func<Key, Key, UnitPoint, Point3d> Control { get; init; } = static (_, _, _) => Point3d.Unset;
    public Func<UnitPoint, Point2d> Viewport { get; init; } = static _ => Point2d.Unset;
    public Func<WidgetPart, double> Proximity { get; init; } = static _ => double.MaxValue;

    public Func<WidgetPart, Point3d, double> ProximityAt { get; init; } = static (_, _) => double.MaxValue;

    public Func<WidgetPart, double> PointAt { get; init; } = static _ => 0d;

    public Func<WidgetPart, int, double> Projected { get; init; } = static (_, _) => 0d;

    public Func<WidgetPart, double> Seen { get; init; } = static _ => 1d;

    public Func<WidgetPart, WidgetPart, double> Taken { get; init; } = static (_, _) => 0d;

    internal static ScalarScope Still { get; } = Resting(static (_, _) => false, KeyModifiers.None, 1d);

    internal static ScalarScope Resting(Func<WidgetPart, WidgetStyleState, bool> states, KeyModifiers held, double pointSize)
        => new(
            static (bound, index) => BoundComponents.For(bound).ToOption().Bind(codec => codec.Values(bound).At(index)).IfNone(double.NaN),
            (part, axis) => part.Placed(Resting(states, held, pointSize)).Map(moved => (moved * Point3d.Origin)[axis]).IfFail(double.NaN),
            states,
            held,
            pointSize);
}

// --- [CODECS] --------------------------------------------------------------------------

internal sealed record ComponentRow(Scale Scale, ReadoutFormat Format, Option<double> Resting, bool Settable) {
    internal Interval Range => new(Scale.Signed ? double.Max(0d, Scale.Low) : Scale.Low.At, Scale.High);

    internal Interval Soft => Scale.Usual.Map(static usual => new Interval(usual.Low, usual.High)).IfNone(Range);
}

public abstract record BoundComponents {
    internal abstract int Count { get; }

    internal abstract Fin<Seq<ComponentRow>> Rows(Bound bound);

    internal abstract Seq<double> Values(Bound bound);

    internal abstract Fin<IO<Unit>> Written(Bound bound, ReadOnlySpan<double> moved, EditPhase phase);

    internal abstract Seq<ReadoutFormat> Formats(Bound bound);

    public static Fin<Seq<double>> Of<T>(T value) where T : notnull
        => BoundComponents<T>.Typed.Filter(static codec => codec.Represents(new Domain<T>.Any()))
            .ToFin(Fault.Of(RhinoReason.Unsupported, typeof(T))).Map(codec => codec.Split(new Domain<T>.Any(), value));

    public static Fin<T> With<T>(T value, Seq<double> components) where T : notnull
        => BoundComponents<T>.Typed.Filter(static codec => codec.Represents(new Domain<T>.Any()))
            .ToFin(Fault.Of(RhinoReason.Unsupported, typeof(T))).Bind(codec => codec.Joined(new Domain<T>.Any(), Some(value), components));

    public static Fin<BoundComponents> For(Bound bound) => bound.Read(new Opened(bound)).ToFin(Fault.Of(RhinoReason.Unsupported, bound.GetType()));

    private sealed record Opened(Bound Bound) : IShapeReader<Option<BoundComponents>> {
        public Option<BoundComponents> Read<T>() where T : notnull
            => BoundComponents<T>.Typed.Filter(codec => Bound is Bound<T> typed && codec.Represents(typed.Domain)).Map(static codec => (BoundComponents)codec);
    }
}

internal sealed record BoundComponents<T>(
    int Width,
    Func<Domain<T>, T, Seq<double>> Split,
    Func<Domain<T>, Option<T>, Seq<double>, Fin<T>> Join,
    Func<Bound<T>, Seq<(Scale Scale, ReadoutFormat Format)>> Shapes) : BoundComponents where T : notnull {
    internal Func<Domain<T>, bool> Represents { get; init; } = static _ => true;

    // --- [TABLE]

    private static readonly (Scale Scale, ReadoutFormat Format) s_length = Stated(Scale.Length);
    private static readonly (Scale Scale, ReadoutFormat Format) s_unit = Stated(Scale.Percent with { Step = 0d });
    private static readonly (Scale Scale, ReadoutFormat Format) s_turn = Stated((Scale.Angle with { Step = 0d }).Within(0d, double.Tau));
    private static readonly (Scale Scale, ReadoutFormat Format) s_beyond = Stated(Scale.Percent.Within(-1d, 2d) with { Usual = Some((0d, 1d)) });

    private static (Scale Scale, ReadoutFormat Format) Stated(Scale scale) => (scale, scale.Notation);

    internal static Option<BoundComponents<T>> Typed { get; } = Chosen();

    private static Option<BoundComponents<T>> Chosen()
        => typeof(T) switch {
            var flag when flag == typeof(bool) => Indexed,
            { IsEnum: true } => Indexed,
            var span when span == typeof(Interval) => Spaced(2, static value => value is Interval held
                ? Seq(held.T0, held.T1) : [], static values => new Interval(values[0], values[1])),
            var point when point == typeof(Point3d) => Spaced(3, static value => value is Point3d held
                ? Seq(held.X, held.Y, held.Z) : [], static values => new Point3d(values[0], values[1], values[2])),
            var vector when vector == typeof(Vector3d) => Spaced(3, static value => value is Vector3d held
                ? Seq(held.X, held.Y, held.Z) : [], static values => new Vector3d(values[0], values[1], values[2])),
            var plane when plane == typeof(Plane) => Spaced(9,
                static value => value is Plane held ? Seq(held.Origin.X, held.Origin.Y, held.Origin.Z,
                    held.XAxis.X, held.XAxis.Y, held.XAxis.Z, held.YAxis.X, held.YAxis.Y, held.YAxis.Z) : [],
                static values => new Plane(new Point3d(values[0], values[1], values[2]),
                    new Vector3d(values[3], values[4], values[5]), new Vector3d(values[6], values[7], values[8]))),
            var color when color == typeof(Unicolour) => Some(new BoundComponents<T>(4,
                static (_, value) => value is Unicolour held ? Seq(double.DegreesToRadians(held.Hsb.H), held.Hsb.S, held.Hsb.B, held.Alpha.A) : [],
                static (_, _, values) => (T)(object)new Unicolour(ColourSpace.Hsb, double.RadiansToDegrees(values[0]), values[1], values[2], values[3]),
                static _ => [s_turn, s_unit, s_unit, s_unit])),
            var share when share == typeof(System.Numerics.Vector2) => Some(new BoundComponents<T>(2,
                static (_, value) => value is System.Numerics.Vector2 held ? Seq((double)held.X, held.Y) : [],
                static (_, _, values) => (T)(object)new System.Numerics.Vector2((float)values[0], (float)values[1]),
                static _ => [s_beyond, s_beyond])),
            var at when at == typeof(UnitPoint) => Fractions(2, static value => value is UnitPoint held ? Points(held) : [], static values => (T)(object)Point(values, 0)),
            var line when line == typeof(UnitLine) => Fractions(4, static value => value is UnitLine held ? Points(held.From) + Points(held.To) : [],
                static values => (T)(object)new UnitLine(Point(values, 0), Point(values, 2))),
            var area when area == typeof(UnitRect) => Fractions(4, static value => value is UnitRect held ? Points(held.Low) + Points(held.High) : [],
                static values => (T)(object)new UnitRect(Point(values, 0), Point(values, 2))),
            _ when Domain.Numbered<T>(None, 0d).IsSome => Some(new BoundComponents<T>(1,
                static (domain, value) => domain switch {
                    Domain<T>.Offered { Items: var items } => Index(items, value),
                    Domain<T>.Any or Domain<T>.Measured or Domain<T>.Text or Domain<T>.File => Domain.Number(value).ToSeq(),
                },
                static (domain, current, values) => domain switch {
                    Domain<T>.Offered { Items: var items } => Picked(items, values),
                    Domain<T>.Any or Domain<T>.Measured or Domain<T>.Text or Domain<T>.File
                        => Domain.Numbered(current, values[0]).IfNone(static () => Fault.Of(RhinoReason.Unsupported, typeof(T))),
                },
                static bound => Seq(bound.Domain switch {
                    Domain<T>.Measured { Scale: var scale } => Stated(scale),
                    Domain<T>.Offered { Items: var items } => Counted(bound, items),
                    Domain<T>.Any or Domain<T>.Text or Domain<T>.File => Stated(Scale.Free),
                }))),
            _ => Indexed,
        };

    private static Option<BoundComponents<T>> Indexed
        => Some(new BoundComponents<T>(1,
            static (domain, value) => Index(Offered(domain), value),
            static (domain, _, values) => Picked(Offered(domain), values),
            static bound => [Counted(bound, Offered(bound.Domain))]) { Represents = static domain => !Offered(domain).IsEmpty });

    private static Seq<T> Offered(Domain<T> domain)
        => (domain, typeof(T)) switch {
            (Domain<T>.Offered { Items: var items }, _) => items,
            (_, var flag) when flag == typeof(bool) => Seq((T)(object)false, (T)(object)true),
            (_, { IsEnum: true }) => toSeq(Enum.GetValues(typeof(T)).Cast<T>()),
            (Domain<T>.Any or Domain<T>.Measured or Domain<T>.Text or Domain<T>.File, _) => [],
        };

    private static Seq<double> Index(Seq<T> items, T value)
        => items.Map(static (item, index) => (Item: item, Index: (double)index))
            .Find(row => EqualityComparer<T>.Default.Equals(row.Item, value)).Map(static row => row.Index).ToSeq();

    private static Fin<T> Picked(Seq<T> items, Seq<double> values) => items.Nearest(values[0]).ToFin(Fault.Of(RhinoReason.OutOfRange, values[0]));

    private static (Scale Scale, ReadoutFormat Format) Counted(Bound<T> bound, Seq<T> items)
        => (Scale.Count.Within(0d, double.Max(0d, items.Count - 1d)), new ReadoutFormat.Named(items.Map(item => (bound with { Value = Some(item), Mixed = false }).Text).Somes()));

    private static Option<BoundComponents<T>> Spaced(int width, Func<T, Seq<double>> split, Func<Seq<double>, object> join)
        => Some(new BoundComponents<T>(width, (_, value) => split(value), (_, _, values) => (T)join(values), _ => toSeq(Enumerable.Repeat(s_length, width))));

    private static Option<BoundComponents<T>> Fractions(int width, Func<T, Seq<double>> split, Func<Seq<double>, T> join)
        => Some(new BoundComponents<T>(width, (_, value) => split(value),
            (_, _, values) => Fault.Unless(values.ForAll(static value => value is >= 0d and <= 1d), RhinoReason.OutOfRange, values).Map(_ => join(values)),
            _ => toSeq(Enumerable.Repeat(s_unit, width))));

    private static Seq<double> Points(UnitPoint at) => Seq((double)(float)at.X, (float)at.Y);

    private static UnitPoint Point(Seq<double> values, int first) => new(Fraction.Clamped((float)values[first]), Fraction.Clamped((float)values[first + 1]));

    // --- [ROWS]

    internal override int Count => Width;

    internal Fin<T> Joined(Domain<T> domain, Option<T> current, Seq<double> values)
        => values.Count == Width ? Join(domain, current, values) : Fault.Of(RhinoReason.Mismatched, (typeof(T), values.Count, Width));

    internal override Fin<Seq<ComponentRow>> Rows(Bound bound)
        => bound is Bound<T> typed
            ? Shapes(typed).Map((shape, index) => new ComponentRow(shape.Scale, shape.Format,
                typed.Default.Bind(rest => Split(typed.Domain, rest).At(index)), typed.Settable)).Strict()
            : Fault.Of(RhinoReason.Mismatched, (bound.GetType(), typeof(Bound<T>)));

    internal override Seq<double> Values(Bound bound)
        => (bound is Bound<T> { Mixed: false } typed ? typed.Value.Map(value => Split(typed.Domain, value)).IfNone([]) : Seq<double>()) switch {
            { Count: var count } values when count == Width => values,
            _ => toSeq(Enumerable.Repeat(RhinoMath.UnsetValue, Width)),
        };

    internal override Fin<IO<Unit>> Written(Bound bound, ReadOnlySpan<double> moved, EditPhase phase)
        => bound is Bound<T> typed
            ? Joined(typed.Domain, typed.Value, toSeq(moved.ToArray())).Map(value => typed.Write(phase, value))
            : Fault.Of(RhinoReason.Mismatched, (bound.Key, typeof(T)));

    internal override Seq<ReadoutFormat> Formats(Bound bound) => bound is Bound<T> typed ? Shapes(typed).Map(static shape => shape.Format) : [];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Scalars {
    extension(Bound value) {
        public Scalar Number(int component = 0) => new Scalar.Read(value, component);

        public Scalar Initial(int component = 0) => new Scalar.Read(value, component) { Kind = rhino_operation_kind.initial };

        public Scalar Requested(int component = 0) => new Scalar.Read(value, component) { Kind = rhino_operation_kind.requested };

        internal Fin<Seq<ComponentRow>> Rows => BoundComponents.For(value).Bind(codec => codec.Rows(value));
    }

    extension<T>(Seq<T> items) {
        internal Option<T> Nearest(double at) => double.Round(at, MidpointRounding.ToEven) is >= 0d and var index && index < items.Count ? items[(int)index] : None;
    }

    extension<T>(Bound<T> value) where T : notnull {
        public Scalar Is(T item)
            => BoundComponents<T>.Typed
                .Filter(codec => codec.Represents(value.Domain))
                .Map(codec => (codec.Width, Components: codec.Split(value.Domain, item)))
                .Filter(static split => split.Components.Count == split.Width)
                .Map(split => split.Components.Map((component, index) => value.Number(index).Is(component)).Fold((Scalar)1d, static (all, next) => all * next))
                .IfNone(0d);

        internal Bound<TPart> Part<TPart>(Key key, Func<T, TPart> read, Func<T, TPart, Fin<T>> write) where TPart : notnull
            => new(key.Under(value.Key), value.Name, value.Value.Map(read), edit => value.Edited(edit.In(held => Some(read(held)), write))) {
                Settable = value.Settable, Mixed = value.Mixed, Refused = value.Refused, Format = value.Format, Help = value.Help,
            };
    }

    extension<T>(Bound<T>) where T : notnull, System.Numerics.INumberBase<T> {
        public static Scalar operator -(Bound<T> value) => -value.Number();

        public static Scalar operator +(Bound<T> left, Bound<T> right) => left.Number() + right.Number();

        public static Scalar operator +(Bound<T> left, Scalar right) => left.Number() + right;

        public static Scalar operator +(Scalar left, Bound<T> right) => left + right.Number();

        public static Scalar operator -(Bound<T> left, Bound<T> right) => left.Number() - right.Number();

        public static Scalar operator -(Bound<T> left, Scalar right) => left.Number() - right;

        public static Scalar operator -(Scalar left, Bound<T> right) => left - right.Number();

        public static Scalar operator *(Bound<T> left, Bound<T> right) => left.Number() * right.Number();

        public static Scalar operator *(Bound<T> left, Scalar right) => left.Number() * right;

        public static Scalar operator *(Scalar left, Bound<T> right) => left * right.Number();

        public static Scalar operator /(Bound<T> left, Bound<T> right) => left.Number() / right.Number();

        public static Scalar operator /(Bound<T> left, Scalar right) => left.Number() / right;

        public static Scalar operator /(Scalar left, Bound<T> right) => left / right.Number();

        public static Scalar operator <(Bound<T> left, Bound<T> right) => left.Number() < right.Number();

        public static Scalar operator <(Bound<T> left, Scalar right) => left.Number() < right;

        public static Scalar operator <(Scalar left, Bound<T> right) => left < right.Number();

        public static Scalar operator >(Bound<T> left, Bound<T> right) => left.Number() > right.Number();

        public static Scalar operator >(Bound<T> left, Scalar right) => left.Number() > right;

        public static Scalar operator >(Scalar left, Bound<T> right) => left > right.Number();
    }
}
