using System.Collections.Generic;
using System.Numerics;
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

    public sealed record Constant(double Value) : Scalar;

    public sealed record Read(Bound Of, int Component) : Scalar {
        internal rasm_rhino_operation_kind Kind { get; init; } = rasm_rhino_operation_kind.component;
    }

    public sealed record Placed(WidgetPart Of, int Axis) : Scalar;

    public sealed record State(WidgetPart Of) : Scalar;

    public sealed record Applied : Scalar {
        internal Applied(rasm_rhino_operation_kind operation, Scalar left, Scalar right) => (Operation, Left, Right) = (operation, left, right);

        internal rasm_rhino_operation_kind Operation { get; }

        internal Scalar Left { get; }

        internal Scalar Right { get; }
    }

    public sealed record Uniform : Scalar {
        internal Uniform(rasm_rhino_operation_kind kind, KeyModifiers modifiers) => (Kind, Modifiers) = (kind, modifiers);

        internal rasm_rhino_operation_kind Kind { get; }

        internal KeyModifiers Modifiers { get; }
    }

    // --- [UNIFORMS]

    private static readonly Seq<(KeyModifiers Modifier, NSEventModifierMask Mask)> s_masks = [
        (KeyModifiers.Primary, NSEventModifierMask.CommandKeyMask),
        (KeyModifiers.Option, NSEventModifierMask.AlternateKeyMask),
        (KeyModifiers.Shift, NSEventModifierMask.ShiftKeyMask),
        (KeyModifiers.Control, NSEventModifierMask.ControlKeyMask),
    ];

    public static Scalar PointSize { get; } = new Uniform(rasm_rhino_operation_kind.point_size, KeyModifiers.None);

    public static Scalar Held(KeyModifiers modifiers) => new Uniform(rasm_rhino_operation_kind.modifier, modifiers);

    internal static uint Masked(KeyModifiers modifiers)
        => s_masks.Filter(row => modifiers.HasFlag(row.Modifier)).Fold(0u, static (mask, row) => mask | (uint)row.Mask);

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

    private static Scalar Folded(rasm_rhino_operation_kind operation, Scalar left, Scalar right)
        => (operation, left, right) switch {
            (_, Constant { Value: var first }, Constant { Value: var second }) when Evaluated(operation, first, second).Filter(double.IsFinite) is { IsSome: true } folded
                => folded.Map(static value => (Scalar)value).IfNone(s_zero),
            (rasm_rhino_operation_kind.add, Constant { Value: 0d }, _) or (rasm_rhino_operation_kind.multiply, Constant { Value: 1d }, _) => right,
            (rasm_rhino_operation_kind.add or rasm_rhino_operation_kind.subtract, _, Constant { Value: 0d }) => left,
            (rasm_rhino_operation_kind.multiply or rasm_rhino_operation_kind.divide or rasm_rhino_operation_kind.power, _, Constant { Value: 1d }) => left,
            (rasm_rhino_operation_kind.multiply, Constant { Value: 0d }, _) or (rasm_rhino_operation_kind.multiply, _, Constant { Value: 0d }) => s_zero,
            _ => new Applied(operation, left, right),
        };

    private static Option<double> Evaluated(rasm_rhino_operation_kind operation, double left, double right)
        => operation switch {
            rasm_rhino_operation_kind.add => left + right,
            rasm_rhino_operation_kind.subtract => left - right,
            rasm_rhino_operation_kind.multiply => left * right,
            rasm_rhino_operation_kind.divide => left / right,
            rasm_rhino_operation_kind.minimum => double.MinNumber(left, right),
            rasm_rhino_operation_kind.maximum => double.MaxNumber(left, right),
            rasm_rhino_operation_kind.less => left < right ? 1d : 0d,
            rasm_rhino_operation_kind.equal => left.Equals(right) ? 1d : 0d,
            rasm_rhino_operation_kind.power => double.Pow(left, right),
            rasm_rhino_operation_kind.logarithm => double.Log(left, right),
            rasm_rhino_operation_kind.cosine => left * double.Cos(right),
            rasm_rhino_operation_kind.sine => left * double.Sin(right),
            rasm_rhino_operation_kind.arctangent => double.Atan2(left, right),
            rasm_rhino_operation_kind.constant or rasm_rhino_operation_kind.component or rasm_rhino_operation_kind.initial or rasm_rhino_operation_kind.requested
                or rasm_rhino_operation_kind.placed or rasm_rhino_operation_kind.state or rasm_rhino_operation_kind.modifier or rasm_rhino_operation_kind.point_size => None,
        };

    public static Scalar operator +(Scalar left, Scalar right) => Folded(rasm_rhino_operation_kind.add, left, right);

    public static Scalar operator -(Scalar left, Scalar right) => Folded(rasm_rhino_operation_kind.subtract, left, right);

    public static Scalar operator -(Scalar value) => 0d - value;

    public static Scalar operator *(Scalar left, Scalar right) => Folded(rasm_rhino_operation_kind.multiply, left, right);

    public static Scalar operator /(Scalar left, Scalar right) => Folded(rasm_rhino_operation_kind.divide, left, right);

    public static Scalar operator <(Scalar left, Scalar right) => Folded(rasm_rhino_operation_kind.less, left, right);

    public static Scalar operator >(Scalar left, Scalar right) => right < left;

    public static Scalar operator <=(Scalar left, Scalar right) => 1d - (right < left);

    public static Scalar operator >=(Scalar left, Scalar right) => right <= left;

    public Scalar Power(Scalar exponent) => Folded(rasm_rhino_operation_kind.power, this, exponent);

    public Scalar Logarithm(Scalar @base) => Folded(rasm_rhino_operation_kind.logarithm, this, @base);

    public Scalar Min(Scalar other) => Folded(rasm_rhino_operation_kind.minimum, this, other);

    public Scalar Max(Scalar other) => Folded(rasm_rhino_operation_kind.maximum, this, other);

    public Scalar Is(Scalar other) => Folded(rasm_rhino_operation_kind.equal, this, other);

    public Scalar Choose(Scalar then, Scalar otherwise) => this * then + (1d - this) * otherwise;

    public Scalar Cosine(Scalar angle) => Folded(rasm_rhino_operation_kind.cosine, this, angle);

    public Scalar Sine(Scalar angle) => Folded(rasm_rhino_operation_kind.sine, this, angle);

    public Scalar Arctangent(Scalar x) => Folded(rasm_rhino_operation_kind.arctangent, this, x);

    // --- [EVALUATION]

    public double Value(ScalarScope scope)
        => this switch {
            Constant { Value: var value } => value,
            Read { Of: var bound, Component: var component } => scope.Component(bound, component),
            Placed { Of: var part, Axis: var axis } => scope.Placed(part, axis),
            State { Of: var part } => toSeq(WidgetStyleState.Items).Filter(state => scope.In(part, state)).Fold(0d, static (held, state) => double.Max(held, (double)state.Lowered)),
            Applied { Operation: var operation, Left: var left, Right: var right } => Evaluated(operation, left.Value(scope), right.Value(scope)).IfNone(double.NaN),
            Uniform { Kind: rasm_rhino_operation_kind.point_size } => scope.PointSize,
            Uniform { Modifiers: var modifiers } => (scope.Held & modifiers) == modifiers ? 1d : 0d,
        };
}

public sealed record ScalarPoint(Scalar X, Scalar Y, Scalar Z) {
    public static ScalarPoint Origin { get; } = Point3d.Origin;

    public static implicit operator ScalarPoint(Point3d at) => new(at.X, at.Y, at.Z);

    public static implicit operator ScalarPoint(Bound<Point3d> at) => new(new Scalar.Read(at, 0), new Scalar.Read(at, 1), new Scalar.Read(at, 2));

    public static ScalarPoint operator +(ScalarPoint place, Vector3d by) => new(place.X + by.X, place.Y + by.Y, place.Z + by.Z);

    public static ScalarPoint On(Plane plane, Scalar x, Scalar y) => On(plane, x, y, 0d);

    public static ScalarPoint On(Plane plane, Scalar x, Scalar y, Scalar z) => ((ScalarPoint)plane.Origin).Offset(plane, x, y, z);

    public static ScalarPoint Polar(Plane plane, Scalar radius, Scalar angle) => ((ScalarPoint)plane.Origin).Around(plane, radius, angle);

    public static ScalarPoint Of(WidgetPart part) => new(new Scalar.Placed(part, 0), new Scalar.Placed(part, 1), new Scalar.Placed(part, 2));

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

public sealed record ScalarScope(Func<Bound, int, double> Component, Func<WidgetPart, int, double> Placed, Func<WidgetPart, WidgetStyleState, bool> In, KeyModifiers Held, double PointSize) {
    internal static ScalarScope Resting(Func<WidgetPart, WidgetStyleState, bool> states, KeyModifiers held, double pointSize)
        => new(
            static (bound, index) => BoundComponents.For(bound).ToOption().Bind(codec => codec.Values(bound).At(index)).IfNone(RhinoMath.UnsetValue),
            (part, axis) => part.Placed(Resting(states, held, pointSize)).Map(moved => (moved * Point3d.Origin)[axis]).IfFail(double.NaN),
            states,
            held,
            pointSize);
}

// --- [CODECS] --------------------------------------------------------------------------

public abstract record BoundComponents {
    private static readonly Opened s_opened = new();

    internal abstract int Count { get; }

    internal abstract Fin<Seq<(Interval Range, Interval Soft, double Increment, double Origin, Option<double> Rest, ReadoutFormat Format, rasm_rhino_component_flags Flags)>> Rows(Bound bound);

    internal abstract Seq<double> Values(Bound bound);

    internal abstract Fin<IO<Unit>> Written(Bound bound, ReadOnlySpan<double> moved, EditPhase phase);

    internal abstract Seq<ReadoutFormat> Formats(Bound bound);

    public static Fin<Seq<double>> Of<T>(T value) where T : notnull
        => BoundComponents<T>.Typed.ToFin(Fault.Of(RhinoReason.Unsupported, typeof(T))).Map(codec => codec.Split(new Domain<T>.Any(), value));

    public static Fin<T> With<T>(T value, Seq<double> components) where T : notnull
        => BoundComponents<T>.Typed.ToFin(Fault.Of(RhinoReason.Unsupported, typeof(T))).Bind(codec => codec.Joined(new Domain<T>.Any(), Some(value), components));

    internal static Fin<BoundComponents> For(Bound bound)
        => (bound.GetType() is { IsConstructedGenericType: true } type && type.GetGenericTypeDefinition() == typeof(Bound<>)
                ? StateShape.Of(type.GenericTypeArguments[0]).Read(s_opened)
                : None)
            .ToFin(Fault.Of(RhinoReason.Unsupported, bound.GetType()));

    private sealed record Opened : IShapeReader<Option<BoundComponents>> {
        public Option<BoundComponents> Read<T>() where T : notnull => BoundComponents<T>.Typed.Map(static codec => (BoundComponents)codec);
    }
}

internal sealed record BoundComponents<T>(
    int Width,
    Func<Domain<T>, T, Seq<double>> Split,
    Func<Domain<T>, Option<T>, Seq<double>, Fin<T>> Join,
    Func<Bound<T>, Seq<(Interval Range, ReadoutFormat Format, Option<Scale> Scale)>> Shapes) : BoundComponents where T : notnull {

    // --- [TABLE]

    private static readonly ReadoutFormat s_length = new Rasm.UI.Editing.Quantities.Dimension.Length();
    private static readonly ReadoutFormat s_share = Scale.Percent.Dimension;
    private static readonly Interval s_open = new(double.MinValue, double.MaxValue);
    private static readonly Interval s_unit = new(0d, 1d);
    private static readonly Interval s_beyond = new(-1d, 2d);

    internal static Option<BoundComponents<T>> Typed { get; } = Chosen();

    private static Option<BoundComponents<T>> Chosen()
        => typeof(T) switch {
            var flag when flag == typeof(bool) => Indexed,
            { IsEnum: true } => Indexed,
            var span when span == typeof(Interval) => Spaced(2, static value => value is Interval held ? Seq(held.T0, held.T1) : [], static values => new Interval(values[0], values[1])),
            var point when point == typeof(Point3d) => Spaced(3, static value => value is Point3d held ? Seq(held.X, held.Y, held.Z) : [], static values => new Point3d(values[0], values[1], values[2])),
            var vector when vector == typeof(Vector3d) => Spaced(3, static value => value is Vector3d held ? Seq(held.X, held.Y, held.Z) : [], static values => new Vector3d(values[0], values[1], values[2])),
            var plane when plane == typeof(Plane) => Spaced(9,
                static value => value is Plane held ? Seq(held.Origin.X, held.Origin.Y, held.Origin.Z, held.XAxis.X, held.XAxis.Y, held.XAxis.Z, held.YAxis.X, held.YAxis.Y, held.YAxis.Z) : [],
                static values => new Plane(new Point3d(values[0], values[1], values[2]), new Vector3d(values[3], values[4], values[5]), new Vector3d(values[6], values[7], values[8]))),
            var color when color == typeof(Unicolour) => Some(new BoundComponents<T>(4,
                static (_, value) => value is Unicolour held ? Seq(double.DegreesToRadians(held.Hsb.H), held.Hsb.S, held.Hsb.B, held.Alpha.A) : [],
                static (_, _, values) => (T)(object)new Unicolour(ColourSpace.Hsb, double.RadiansToDegrees(values[0]), values[1], values[2], values[3]),
                static _ => Seq<(Interval, ReadoutFormat, Option<Scale>)>(
                    (new Interval(0d, double.Tau), Scale.Angle.Dimension, None), (s_unit, s_share, None), (s_unit, s_share, None), (s_unit, s_share, None)))),
            var share when share == typeof(Vector2) => Some(new BoundComponents<T>(2,
                static (_, value) => value is Vector2 held ? Seq((double)held.X, held.Y) : [],
                static (_, _, values) => (T)(object)new Vector2((float)values[0], (float)values[1]),
                static _ => Seq<(Interval, ReadoutFormat, Option<Scale>)>((s_beyond, s_share, Some(Shared)), (s_beyond, s_share, Some(Shared))))),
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
                        => Domain.Numbered(current, values[0]).IfNone(() => Fault.Of(RhinoReason.Unsupported, typeof(T))),
                },
                static bound => Seq(bound.Domain switch {
                    Domain<T>.Measured { Scale: var scale } => (new Interval(scale.Low, scale.High), (ReadoutFormat)scale.Dimension, Some(scale)),
                    Domain<T>.Offered { Items: var items } => (new Interval(0d, double.Max(0d, items.Count - 1d)), Labels(bound, items), Some(Scale.Count)),
                    Domain<T>.Any or Domain<T>.Text or Domain<T>.File => (s_open, Scale.Free.Dimension, Option<Scale>.None),
                }))),
            _ => Indexed,
        };

    private static Scale Shared { get; } = Scale.Percent with { Low = s_beyond.T0, High = s_beyond.T1, Usual = Some((s_unit.T0, s_unit.T1)) };

    private static Option<BoundComponents<T>> Indexed => Some(new BoundComponents<T>(1,
        static (domain, value) => Index(Offered(domain), value),
        static (domain, _, values) => Picked(Offered(domain), values),
        static bound => Seq((new Interval(0d, double.Max(0d, Offered(bound.Domain).Count - 1d)), Labels(bound, Offered(bound.Domain)), Some(Scale.Count)))));

    private static Seq<T> Offered(Domain<T> domain)
        => (domain, typeof(T)) switch {
            (Domain<T>.Offered { Items: var items }, _) => items,
            (_, var flag) when flag == typeof(bool) => Seq((T)(object)false, (T)(object)true),
            (_, { IsEnum: true }) => toSeq(Enum.GetValues(typeof(T)).Cast<T>()),
            _ => [],
        };

    private static Seq<double> Index(Seq<T> items, T value) => items.Map(static (item, index) => (Item: item, Index: (double)index)).Find(row => EqualityComparer<T>.Default.Equals(row.Item, value)).Map(static row => row.Index).ToSeq();

    private static Fin<T> Picked(Seq<T> items, Seq<double> values) => items.At((int)double.Round(values[0], MidpointRounding.ToEven)).ToFin(Fault.Of(RhinoReason.OutOfRange, values[0]));

    private static ReadoutFormat Labels(Bound<T> bound, Seq<T> items) => new ReadoutFormat.Named(items.Map(item => (bound with { Value = Some(item), Mixed = false }).Text));

    private static Option<BoundComponents<T>> Spaced(int width, Func<T, Seq<double>> split, Func<Seq<double>, object> join)
        => Some(new BoundComponents<T>(width, (_, value) => split(value), (_, _, values) => (T)join(values), _ => toSeq(Enumerable.Repeat((s_open, s_length, Option<Scale>.None), width))));

    private static Option<BoundComponents<T>> Fractions(int width, Func<T, Seq<double>> split, Func<Seq<double>, T> join)
        => Some(new BoundComponents<T>(width, (_, value) => split(value),
            (_, _, values) => Fault.Unless(values.ForAll(static value => value is >= 0d and <= 1d), RhinoReason.OutOfRange, values).Map(_ => join(values)),
            _ => toSeq(Enumerable.Repeat((s_unit, s_share, Option<Scale>.None), width))));

    private static Seq<double> Points(UnitPoint at) => Seq((double)(float)at.X, (float)at.Y);

    private static UnitPoint Point(Seq<double> values, int first) => new(Fraction.Clamped((float)values[first]), Fraction.Clamped((float)values[first + 1]));

    // --- [ROWS]

    internal override int Count => Width;

    internal Fin<T> Joined(Domain<T> domain, Option<T> current, Seq<double> values)
        => values.Count == Width ? Join(domain, current, values) : Fault.Of(RhinoReason.Mismatched, (typeof(T), values.Count, Width));

    internal override Fin<Seq<(Interval Range, Interval Soft, double Increment, double Origin, Option<double> Rest, ReadoutFormat Format, rasm_rhino_component_flags Flags)>> Rows(Bound bound)
        => bound is Bound<T> typed
            ? Shapes(typed).Map((shape, index) => shape.Scale.Traverse(Curved).As().Map(flags => (
                    Range: shape.Range,
                    Soft: shape.Scale.Bind(static scale => scale.Usual).Map(static usual => new Interval(usual.Low, usual.High)).IfNone(shape.Range),
                    Increment: shape.Scale.Map(static scale => scale.Step).IfNone(0d),
                    Origin: shape.Scale.Map(static scale => scale.Origin).IfNone(0d),
                    Rest: typed.Default.Bind(rest => Split(typed.Domain, rest).At(index)),
                    shape.Format,
                    Flags: flags.IfNone(rasm_rhino_component_flags.none) | (typed.Settable ? rasm_rhino_component_flags.none : rasm_rhino_component_flags.locked))))
                .Traverse(static row => row).As()
            : Fault.Of(RhinoReason.Mismatched, (bound.GetType(), typeof(Bound<T>)));

    private static Fin<rasm_rhino_component_flags> Curved(Scale scale)
        => scale.Curve switch {
            ScaleCurve.Linear or ScaleCurve.Periodic => rasm_rhino_component_flags.none,
            ScaleCurve.Log => rasm_rhino_component_flags.logarithmic,
            ScaleCurve.SymmetricLog or ScaleCurve.Power => Fault.Of(RhinoReason.Unsupported, scale.Curve),
        };

    internal override Seq<double> Values(Bound bound)
        => (bound is Bound<T> { Mixed: false, Value: { IsSome: true } held } typed ? held.Map(value => Split(typed.Domain, value)).IfNone([]) : Seq<double>()) switch {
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

        public Scalar Initial(int component = 0) => new Scalar.Read(value, component) { Kind = rasm_rhino_operation_kind.initial };

        public Scalar Requested(int component = 0) => new Scalar.Read(value, component) { Kind = rasm_rhino_operation_kind.requested };
    }

    extension<T>(Bound<T> value) where T : notnull {
        public Scalar Is(T item)
            => BoundComponents.Of(item)
                .Map(components => components.Map((component, index) => value.Number(index).Is(component)).Fold((Scalar)1d, static (all, next) => all * next))
                .IfFail(0d);

        internal Bound<TPart> Part<TPart>(Key key, Func<T, TPart> read, Func<T, TPart, Fin<T>> write) where TPart : notnull
            => new(key.Under(value.Key), value.Name, value.Value.Map(read), edit => value.Edited(edit.In<T>(held => Some(read(held)), write))) {
                Settable = value.Settable, Mixed = value.Mixed, Refused = value.Refused, Format = value.Format, Help = value.Help,
            };
    }

    extension<T>(Bound<T>) where T : notnull, INumberBase<T> {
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
