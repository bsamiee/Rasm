using AppKit;
using Rhino.UI;

namespace Rasm.Rhino.Widgets;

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
        return values.Select((value, component) => this[component].Is(value)).Aggregate(static (all, next) => all * next);
    }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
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

        private ModifierKey Modifier { get; }

        internal NSEventModifierMask AppKitModifiers =>
            (Modifier.HasFlag(ModifierKey.MacCommand) ? NSEventModifierMask.CommandKeyMask : default)
            | (Modifier.HasFlag(ModifierKey.MacControl) ? NSEventModifierMask.ControlKeyMask : default)
            | (Modifier.HasFlag(ModifierKey.Shift) ? NSEventModifierMask.ShiftKeyMask : default)
            | (Modifier.HasFlag(ModifierKey.Alt) ? NSEventModifierMask.AlternateKeyMask : default);
    }

    // --- [UNIFORMS]

    public static Scalar PointSize { get; } = new Uniform(rasm_rhino_operation_kind.point_size, ModifierKey.None);

    public static Scalar Held(ModifierKey modifier) => new Uniform(rasm_rhino_operation_kind.modifier, modifier);

    // --- [CONVERSIONS]

    public static implicit operator Scalar(double value) => new Constant(value);

    public static implicit operator Scalar(Property<double> value) => value[0];

    public static implicit operator Scalar(Property<int> value) => value[0];

    public static implicit operator Scalar(Property<bool> value) => value[0];

    // --- [OPERATORS]

    public static Scalar operator +(Scalar left, Scalar right) => new Applied(rasm_rhino_operation_kind.add, left, right);

    public static Scalar operator -(Scalar left, Scalar right) => new Applied(rasm_rhino_operation_kind.subtract, left, right);

    public static Scalar operator -(Scalar value) => new Applied(rasm_rhino_operation_kind.subtract, 0d, value);

    public static Scalar operator *(Scalar left, Scalar right) => new Applied(rasm_rhino_operation_kind.multiply, left, right);

    public static Scalar operator /(Scalar left, Scalar right) => new Applied(rasm_rhino_operation_kind.divide, left, right);

    public static Scalar operator <(Scalar left, Scalar right) => new Applied(rasm_rhino_operation_kind.less, left, right);

    public static Scalar operator >(Scalar left, Scalar right) => right < left;

    public static Scalar operator <=(Scalar left, Scalar right) => 1d - (right < left);

    public static Scalar operator >=(Scalar left, Scalar right) => right <= left;

    public Scalar Power(Scalar exponent) => new Applied(rasm_rhino_operation_kind.power, this, exponent);

    public Scalar Logarithm(Scalar @base) => new Applied(rasm_rhino_operation_kind.logarithm, this, @base);

    public Scalar Min(Scalar other) => new Applied(rasm_rhino_operation_kind.minimum, this, other);

    public Scalar Max(Scalar other) => new Applied(rasm_rhino_operation_kind.maximum, this, other);

    public Scalar Is(Scalar other) => new Applied(rasm_rhino_operation_kind.equal, this, other);

    public Scalar Choose(Scalar then, Scalar otherwise) => (this * then) + ((1d - this) * otherwise);

    public Scalar Cosine(Scalar angle) => new Applied(rasm_rhino_operation_kind.cosine, this, angle);

    public Scalar Sine(Scalar angle) => new Applied(rasm_rhino_operation_kind.sine, this, angle);

    public Scalar Arctangent(Scalar x) => new Applied(rasm_rhino_operation_kind.arctangent, this, x);
}

public sealed record Place(Scalar X, Scalar Y, Scalar Z) {
    public static implicit operator Place(Point3d at) => new(at.X, at.Y, at.Z);

    public static implicit operator Place(Property<Point3d> at) => new(at[0], at[1], at[2]);

    public static Place operator +(Place place, Vector3d by) => new(place.X + by.X, place.Y + by.Y, place.Z + by.Z);

    public static Place On(Plane plane, Scalar x, Scalar y) => ((Place)plane.Origin).Offset(plane, x, y);

    public static Place On(Plane plane, Scalar x, Scalar y, Scalar z) =>
        On(plane, x, y) switch {
            var at => new(at.X + (plane.ZAxis.X * z), at.Y + (plane.ZAxis.Y * z), at.Z + (plane.ZAxis.Z * z)),
        };

    public static Place Polar(Plane plane, Scalar radius, Scalar angle) => On(plane, radius.Cosine(angle), radius.Sine(angle));

    public static Place Of(Part part) => new(new Scalar.Placed(part, 0), new Scalar.Placed(part, 1), new Scalar.Placed(part, 2));

    public Place Offset(Plane axes, Scalar x, Scalar y) =>
        new(X + (axes.XAxis.X * x) + (axes.YAxis.X * y), Y + (axes.XAxis.Y * x) + (axes.YAxis.Y * y), Z + (axes.XAxis.Z * x) + (axes.YAxis.Z * y));

    public Place Toward(Place to, Scalar at) => new(X + ((to.X - X) * at), Y + ((to.Y - Y) * at), Z + ((to.Z - Z) * at));

    public Scalar Distance(Place other) => ((other.X - X).Power(2d) + (other.Y - Y).Power(2d) + (other.Z - Z).Power(2d)).Power(0.5d);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Scalars {
    extension<T>(Property<T>) where T : System.Numerics.INumberBase<T> {
        public static Scalar operator +(Property<T> left, Scalar right) => left[0] + right;

        public static Scalar operator +(Scalar left, Property<T> right) => left + right[0];

        public static Scalar operator +(Property<T> left, Property<T> right) => left[0] + right[0];

        public static Scalar operator -(Property<T> left, Scalar right) => left[0] - right;

        public static Scalar operator -(Scalar left, Property<T> right) => left - right[0];

        public static Scalar operator -(Property<T> left, Property<T> right) => left[0] - right[0];

        public static Scalar operator -(Property<T> value) => -value[0];

        public static Scalar operator *(Property<T> left, Scalar right) => left[0] * right;

        public static Scalar operator *(Scalar left, Property<T> right) => left * right[0];

        public static Scalar operator *(Property<T> left, Property<T> right) => left[0] * right[0];

        public static Scalar operator /(Property<T> left, Scalar right) => left[0] / right;

        public static Scalar operator /(Scalar left, Property<T> right) => left / right[0];

        public static Scalar operator /(Property<T> left, Property<T> right) => left[0] / right[0];

        public static Scalar operator <(Property<T> left, Scalar right) => left[0] < right;

        public static Scalar operator <(Scalar left, Property<T> right) => left < right[0];

        public static Scalar operator <(Property<T> left, Property<T> right) => left[0] < right[0];

        public static Scalar operator >(Property<T> left, Scalar right) => left[0] > right;

        public static Scalar operator >(Scalar left, Property<T> right) => left > right[0];

        public static Scalar operator >(Property<T> left, Property<T> right) => left[0] > right[0];
    }
}
