using Rhino.UI;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public record Property(Measure Measure, uint First, string Caption) {
    public Scalar this[int component] => new Scalar.Read(this, component);

    public Scalar Initial(int component = 0) => new Scalar.Read(this, component) { Kind = rasm_rhino_operation_kind.initial };

    public Scalar Requested(int component = 0) => new Scalar.Read(this, component) { Kind = rasm_rhino_operation_kind.requested };

    public Property Slice(int first, int count) => new(Measure with { Components = Measure.Components.Skip(first).Take(count) }, First + (uint)first, Caption);
}

public sealed record Property<T>(Measure<T> Of, uint First, string Caption) : Property(Of, First, Caption) {
    public Scalar Is(T item) {
        double[] values = new double[Of.Components.Count];
        Of.Write(item, values);
        return values.Select((value, at) => this[at].Is(value)).Aggregate((Scalar)1d, static (all, next) => all * next);
    }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, SwitchMethods = SwitchMapMethodsGeneration.DefaultWithPartialOverloads, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record Scalar {

    // --- [CASES]

    public sealed record Constant(double Value) : Scalar;

    public sealed record Read(Property Of, int At) : Scalar {
        internal rasm_rhino_operation_kind Kind { get; init; } = rasm_rhino_operation_kind.component;
    }

    public sealed record Placed(Part Of, int Axis) : Scalar;

    public sealed record State(Part Of) : Scalar;

    public sealed record Applied : Scalar {
        internal Applied(rasm_rhino_operation_kind operation, Scalar left, Scalar right) => (Operation, Left, Right) = (operation, left, right);

        internal rasm_rhino_operation_kind Operation { get; }

        internal Scalar Left { get; }

        internal Scalar Right { get; }
    }

    public sealed record Uniform : Scalar {
        internal Uniform(rasm_rhino_operation_kind kind, ModifierKey modifier) => (Kind, Modifier) = (kind, modifier);

        internal rasm_rhino_operation_kind Kind { get; }

        internal ModifierKey Modifier { get; }
    }

    // --- [UNIFORMS]

    public static Scalar PointSize { get; } = new Uniform(rasm_rhino_operation_kind.point_size, ModifierKey.None);

    public static Scalar Held(ModifierKey modifier) => new Uniform(rasm_rhino_operation_kind.modifier, modifier);

    // --- [CONVERSIONS]

    private static readonly Scalar s_zero = new Constant(0d);
    private static readonly Scalar s_one = new Constant(1d);

    public static implicit operator Scalar(double value)
        => value switch {
            0d when double.IsPositive(value) => s_zero,
            1d => s_one,
            _ => new Constant(value),
        };

    public static implicit operator Scalar(Property<double> value) => value[0];

    public static implicit operator Scalar(Property<int> value) => value[0];

    public static implicit operator Scalar(Property<bool> value) => value[0];

    // --- [OPERATORS]

    private static Scalar Folded(rasm_rhino_operation_kind operation, Scalar left, Scalar right)
        => (operation, Stated(left), Stated(right)) switch {
            (_, { } first, { } second) when Evaluated(operation, first, second) is { } value && double.IsFinite(value) => value,
            (rasm_rhino_operation_kind.add, 0d, _) or (rasm_rhino_operation_kind.multiply, 1d, _) => right,
            (rasm_rhino_operation_kind.add or rasm_rhino_operation_kind.subtract, _, 0d) => left,
            (rasm_rhino_operation_kind.multiply or rasm_rhino_operation_kind.divide or rasm_rhino_operation_kind.power, _, 1d) => left,
            (rasm_rhino_operation_kind.multiply, 0d, _) or (rasm_rhino_operation_kind.multiply, _, 0d) => s_zero,
            _ => new Applied(operation, left, right),
        };

    private static double? Evaluated(rasm_rhino_operation_kind operation, double left, double right)
        => operation switch {
            rasm_rhino_operation_kind.add => left + right,
            rasm_rhino_operation_kind.subtract => left - right,
            rasm_rhino_operation_kind.multiply => left * right,
            rasm_rhino_operation_kind.divide => left / right,
            rasm_rhino_operation_kind.minimum => double.MinNumber(left, right),
            rasm_rhino_operation_kind.maximum => double.MaxNumber(left, right),
            rasm_rhino_operation_kind.less => left < right ? 1d : 0d,
            rasm_rhino_operation_kind.equal when left.Equals(right) => 1d,
            rasm_rhino_operation_kind.power => Math.Pow(left, right),
            rasm_rhino_operation_kind.logarithm => Math.Log(left) / Math.Log(right),
            rasm_rhino_operation_kind.cosine => left * Math.Cos(right),
            rasm_rhino_operation_kind.sine => left * Math.Sin(right),
            rasm_rhino_operation_kind.arctangent => Math.Atan2(left, right),
            rasm_rhino_operation_kind.constant or rasm_rhino_operation_kind.component or rasm_rhino_operation_kind.initial
                or rasm_rhino_operation_kind.requested or rasm_rhino_operation_kind.placed or rasm_rhino_operation_kind.state
                or rasm_rhino_operation_kind.modifier or rasm_rhino_operation_kind.point_size or rasm_rhino_operation_kind.equal => null,
        };

    private static double? Stated(Scalar scalar) => scalar is Constant(var value) ? value : null;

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
}

public sealed record Place(Scalar X, Scalar Y, Scalar Z) {
    public static Place Origin { get; } = Point3d.Origin;

    public static implicit operator Place(Point3d at) => new(at.X, at.Y, at.Z);

    public static implicit operator Place(Property<Point3d> at) => new(at[0], at[1], at[2]);

    public static Place operator +(Place place, Vector3d by) => new(place.X + by.X, place.Y + by.Y, place.Z + by.Z);

    public static Place On(Plane plane, Scalar x, Scalar y) => On(plane, x, y, 0d);

    public static Place On(Plane plane, Scalar x, Scalar y, Scalar z) => ((Place)plane.Origin).Offset(plane, x, y, z);

    public static Place Polar(Plane plane, Scalar radius, Scalar angle) => ((Place)plane.Origin).Around(plane, radius, angle);

    public static Place Of(Part part) => new(new Scalar.Placed(part, 0), new Scalar.Placed(part, 1), new Scalar.Placed(part, 2));

    public Place Offset(Plane axes, Scalar x, Scalar y) => Offset(axes, x, y, 0d);

    public Place Offset(Plane axes, Scalar x, Scalar y, Scalar z)
        => new(
            X + axes.XAxis.X * x + axes.YAxis.X * y + axes.ZAxis.X * z,
            Y + axes.XAxis.Y * x + axes.YAxis.Y * y + axes.ZAxis.Y * z,
            Z + axes.XAxis.Z * x + axes.YAxis.Z * y + axes.ZAxis.Z * z);

    public Place Around(Plane axes, Scalar radius, Scalar angle) => Offset(axes, radius.Cosine(angle), radius.Sine(angle));

    public Place Toward(Place to, Scalar at) => new(X + (to.X - X) * at, Y + (to.Y - Y) * at, Z + (to.Z - Z) * at);

    public Scalar Distance(Place other) => ((other.X - X).Power(2d) + (other.Y - Y).Power(2d) + (other.Z - Z).Power(2d)).Power(0.5d);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Scalars {
    extension<T>(Property<T>) where T : System.Numerics.INumberBase<T> {
        public static Scalar operator -(Property<T> value) => -value[0];

        public static Scalar operator +(Property<T> left, Property<T> right) => left[0] + right[0];

        public static Scalar operator +(Property<T> left, Scalar right) => left[0] + right;

        public static Scalar operator +(Scalar left, Property<T> right) => left + right[0];

        public static Scalar operator -(Property<T> left, Property<T> right) => left[0] - right[0];

        public static Scalar operator -(Property<T> left, Scalar right) => left[0] - right;

        public static Scalar operator -(Scalar left, Property<T> right) => left - right[0];

        public static Scalar operator *(Property<T> left, Property<T> right) => left[0] * right[0];

        public static Scalar operator *(Property<T> left, Scalar right) => left[0] * right;

        public static Scalar operator *(Scalar left, Property<T> right) => left * right[0];

        public static Scalar operator /(Property<T> left, Property<T> right) => left[0] / right[0];

        public static Scalar operator /(Property<T> left, Scalar right) => left[0] / right;

        public static Scalar operator /(Scalar left, Property<T> right) => left / right[0];

        public static Scalar operator <(Property<T> left, Property<T> right) => left[0] < right[0];

        public static Scalar operator <(Property<T> left, Scalar right) => left[0] < right;

        public static Scalar operator <(Scalar left, Property<T> right) => left < right[0];

        public static Scalar operator >(Property<T> left, Property<T> right) => left[0] > right[0];

        public static Scalar operator >(Property<T> left, Scalar right) => left[0] > right;

        public static Scalar operator >(Scalar left, Property<T> right) => left > right[0];
    }
}
