namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Bounds {
    private Bounds(Vector3D<double> min, Vector3D<double> max) => (Min, Max) = (min, max);
    public Vector3D<double> Min { get; }
    public Vector3D<double> Max { get; }

    public Bounds Union(Bounds other) => new(Min.Lower(other.Min), Max.Upper(other.Max));
    public Option<Bounds> Intersection(Bounds other) => Validated(Min.Upper(other.Min), Max.Lower(other.Max)).ToOption();
    public Fin<Bounds> Inflated(double amount) => Validated(Min - new Vector3D<double>(amount, amount, amount), Max + new Vector3D<double>(amount, amount, amount));

    public Fin<Bounds> Transformed(AffineMap map) {
        (Vector3D<double> low, Vector3D<double> high) = Seq((Start: map.X * Min.X, End: map.X * Max.X), (Start: map.Y * Min.Y, End: map.Y * Max.Y), (Start: map.Z * Min.Z, End: map.Z * Max.Z))
            .Fold((Low: map.Translation, High: map.Translation), static (swept, axis) => (swept.Low + axis.Start.Lower(axis.End), swept.High + axis.Start.Upper(axis.End)));
        return Validated(low, high);
    }

    public static Fin<Bounds> Validated(Vector3D<double> min, Vector3D<double> max)
        => (Fault.Unless(min.IsFinite && max.IsFinite, GeometryReason.Range, (min, max)), Fault.Unless(min.X <= max.X && min.Y <= max.Y && min.Z <= max.Z, GeometryReason.Order, (min, max)))
            .Apply((_, _) => new Bounds(min, max)).As();
}

[SmartEnum]
public sealed partial class Combination {
    public static readonly Combination Union = new(double.PositiveInfinity, double.Min, static operands =>
        from found in operands.Traverse(static bounds => bounds).As()
        from head in found.Head
        select found.Tail.Fold(head, static (held, next) => held.Union(next)));
    public static readonly Combination Intersection = new(double.NegativeInfinity, double.Max, static operands =>
        from head in operands.Somes().Head
        let extent = operands.Somes().Fold((Low: head.Min, High: head.Max), static (held, next) => (held.Low.Upper(next.Min), held.High.Lower(next.Max)))
        let middle = (extent.Low / 2d) + (extent.High / 2d)
        from clamped in Bounds.Validated(extent.Low.Lower(middle), extent.High.Upper(middle)).ToOption()
        select clamped);

    public double Identity { get; }

    [UseDelegateFromConstructor]
    public partial double Meet(double held, double next);

    [UseDelegateFromConstructor]
    public partial Option<Bounds> Bounded(Seq<Option<Bounds>> operands);
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record ScalarField {

    // --- [EVALUATION]

    public virtual Option<Bounds> Bounds => None;
    public virtual Option<double> Constant => None;
    public abstract double Distance(Vector3D<double> point);

    private static Option<Bounds> Grown(Option<Bounds> bounds, Option<double> amount)
        => from held in bounds
           from outward in amount
           from inflated in held.Inflated(double.Max(outward, 0d)).ToOption()
           select inflated;

    // --- [LEAVES]

    public sealed record HalfSpace : ScalarField {
        private HalfSpace(Vector3D<double> origin, Vector3D<double> normal) => (Origin, Normal) = (origin, normal);
        public Vector3D<double> Origin { get; }
        public Vector3D<double> Normal { get; }
        public override double Distance(Vector3D<double> point) => (point - Origin).Dot(Normal);

        public static Fin<HalfSpace> Validated(Vector3D<double> origin, Vector3D<double> normal)
            => (Fault.Unless(origin.IsFinite, GeometryReason.Range, origin), normal.Normalized().ToFin(Fault.Of(GeometryReason.Degenerate, normal)))
                .Apply((_, unitNormal) => new HalfSpace(origin, unitNormal)).As();
    }

    public sealed record Ball : ScalarField {
        private Ball(Vector3D<double> center, double radius) => (Center, Radius) = (center, radius);
        public Vector3D<double> Center { get; }
        public double Radius { get; }
        public override double Distance(Vector3D<double> point) => (point - Center).Norm - Radius;
        public override Option<Bounds> Bounds => Grown(Geometry.Bounds.Validated(Center, Center).ToOption(), Radius);

        public static Fin<Ball> Validated(Vector3D<double> center, double radius)
            => (Fault.Unless(center.IsFinite, GeometryReason.Range, center), Fault.Unless(double.IsFinite(radius) && radius > 0d, GeometryReason.Range, radius))
                .Apply((_, _) => new Ball(center, radius)).As();
    }

    public sealed record Box(Bounds Extent) : ScalarField {
        public override double Distance(Vector3D<double> point) {
            Vector3D<double> reach = (Extent.Min - point).Upper(point - Extent.Max);
            return reach.Upper(default).Norm + double.Min(double.Max(reach.X, double.Max(reach.Y, reach.Z)), 0d);
        }

        public override Option<Bounds> Bounds => Extent;
    }

    public sealed record Measured(Func<Vector3D<double>, double> Sample, Option<Bounds> Extent) : ScalarField {
        public override double Distance(Vector3D<double> point) => Sample(point);
        public override Option<Bounds> Bounds => Extent;
    }

    public sealed record Level(Func<Vector3D<DScalar3<double>>, DScalar3<double>> Field) : ScalarField {
        public override double Distance(Vector3D<double> point) {
            (DScalar3<double> x, DScalar3<double> y, DScalar3<double> z) = DScalar3<double>.Variables(point.X, point.Y, point.Z);
            DScalar3<double> level = Field(new(x, y, z));
            return (level.Value, Gradient: new Vector3D<double>(level.G(0), level.G(1), level.G(2)).Norm) switch {
                (0d, _) => 0d,
                (var value, 0d) => value,
                var (value, gradient) => value / gradient,
            };
        }
    }

    public sealed record Uniform : ScalarField {
        private Uniform(double value) => Value = value;
        public double Value { get; }
        public override Option<double> Constant => Value;
        public override double Distance(Vector3D<double> point) => Value;

        public static Fin<Uniform> Validated(double value) => Fault.Unless(double.IsFinite(value), GeometryReason.Range, value).Map(_ => new Uniform(value));
    }

    // --- [COMBINATORS]

    public sealed record Combined(Seq<ScalarField> Operands, Combination Combination) : ScalarField {
        public Seq<ScalarField> Operands { get; } = Operands.Strict();
        public override Option<Bounds> Bounds => Combination.Bounded(Operands.Map(static operand => operand.Bounds));
        public override double Distance(Vector3D<double> point) => Operands.AsSpan().Reduced(point, Combination.Identity, static (at, operand) => operand.Distance(at), Combination.Meet);
    }

    public sealed record Difference(ScalarField Body, ScalarField Cutter) : ScalarField {
        public override double Distance(Vector3D<double> point) => double.Max(Body.Distance(point), -Cutter.Distance(point));
        public override Option<Bounds> Bounds => Body.Bounds;
    }

    public sealed record Blend : ScalarField {
        private Blend(ScalarField a, ScalarField b, double radius) => (A, B, Radius) = (a, b, radius);
        public ScalarField A { get; }
        public ScalarField B { get; }
        public double Radius { get; }
        public override double Distance(Vector3D<double> point) {
            (double a, double b) = (A.Distance(point), B.Distance(point));
            double overlap = double.Max(Radius - double.Abs(a - b), 0d);
            return double.FusedMultiplyAdd(overlap, -0.25d * (overlap / Radius), double.Min(a, b));
        }

        public override Option<Bounds> Bounds => Grown(Combination.Union.Bounded([A.Bounds, B.Bounds]), Radius / 4d);

        public static Fin<Blend> Validated(ScalarField a, ScalarField b, double radius) => Fault.Unless(double.IsFinite(radius) && radius > 0d, GeometryReason.Range, radius).Map(_ => new Blend(a, b, radius));
    }

    public sealed record Offset(ScalarField Field, ScalarField Amount) : ScalarField {
        public override double Distance(Vector3D<double> point) => Field.Distance(point) - Amount.Distance(point);
        public override Option<Bounds> Bounds => Grown(Field.Bounds, Amount.Constant);
    }

    public sealed record Shell(ScalarField Field, ScalarField Thickness) : ScalarField {
        public override double Distance(Vector3D<double> point) => double.Abs(Field.Distance(point)) - (Thickness.Distance(point) / 2d);
        public override Option<Bounds> Bounds => Grown(Field.Bounds, Thickness.Constant.Map(static thickness => thickness / 2d));
    }

    public sealed record Moved : ScalarField {
        private readonly AffineMap _inverse;
        private readonly double _scale;
        private Moved(ScalarField field, AffineMap map, double scale) => (Field, Map, _scale, _inverse) = (field, map, scale, map.Inverse());
        public ScalarField Field { get; }
        public AffineMap Map { get; }
        public override double Distance(Vector3D<double> point) => _scale * Field.Distance(_inverse.Apply(point));
        public override Option<Bounds> Bounds => Field.Bounds.Bind(bounds => bounds.Transformed(Map).ToOption());

        public static Fin<Moved> Of(ScalarField field, AffineMap map, double tolerance)
            => map.UniformScale(tolerance).ToFin(Fault.Of(GeometryReason.Distortion, map)).Map(scale => new Moved(field, map, scale));
    }
}
