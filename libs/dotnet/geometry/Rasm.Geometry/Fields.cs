using System.Diagnostics.CodeAnalysis;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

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

    public Option<Bounds> Bounds => Bounded(static operand => operand.Bounds);
    internal Option<Bounds> Enclosure => IsMetric ? Bounded(static operand => operand.Enclosure) : None;
    public virtual Option<double> Constant => None;
    private protected virtual bool IsMetric => true;
    public abstract double Distance(Vector3D<double> point);
    private protected virtual Option<Bounds> Bounded(Func<ScalarField, Option<Bounds>> operand) => None;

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
        private protected override Option<Bounds> Bounded(Func<ScalarField, Option<Bounds>> operand) => Grown(Geometry.Bounds.Validated(Center, Center).ToOption(), Radius);

        public static Fin<Ball> Validated(Vector3D<double> center, double radius)
            => (Fault.Unless(center.IsFinite, GeometryReason.Range, center), Fault.Unless(double.IsFinite(radius) && radius > 0d, GeometryReason.Range, radius))
                .Apply((_, _) => new Ball(center, radius)).As();
    }

    public sealed record Box(Bounds Extent) : ScalarField {
        public override double Distance(Vector3D<double> point) {
            Vector3D<double> reach = (Extent.Min - point).Upper(point - Extent.Max);
            return reach.Upper(default).Norm + double.Min(double.Max(reach.X, double.Max(reach.Y, reach.Z)), 0d);
        }

        private protected override Option<Bounds> Bounded(Func<ScalarField, Option<Bounds>> operand) => Extent;
    }

    public sealed record Measured(Func<Vector3D<double>, double> Sample, Option<Bounds> Extent) : ScalarField {
        private protected override bool IsMetric => false;
        public override double Distance(Vector3D<double> point) => Sample(point);
        private protected override Option<Bounds> Bounded(Func<ScalarField, Option<Bounds>> operand) => Extent;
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

    public sealed record Combined : ScalarField {
        private readonly ImmutableArray<ScalarField> _enclosed;
        private readonly ImmutableArray<ScalarField> _open;
        private readonly BoundsTree _tree;
        public Combined(Seq<ScalarField> operands, Combination combination) {
            (Operands, Combination) = (operands.Strict(), combination);
            (Seq<(ScalarField Field, Option<Bounds> Bounds)> enclosed, Seq<(ScalarField Field, Option<Bounds> Bounds)> open) =
                Operands.Map(operand => (Field: operand, Bounds: IsMetric ? operand.Enclosure : None)).Partition(static operand => operand.Bounds.IsSome);
            _enclosed = [.. enclosed.Map(static operand => operand.Field)];
            _open = [.. open.Map(static operand => operand.Field)];
            _tree = new BoundsTree(enclosed.Choose(static operand => operand.Bounds));
        }
        public Seq<ScalarField> Operands { get; }
        public Combination Combination { get; }
        private protected override bool IsMetric => Combination == Combination.Union;
        public override double Distance(Vector3D<double> point)
            => _tree.Least(
                point,
                _open.Aggregate((Point: point, Combination, Met: Combination.Identity), static (state, operand) => state with { Met = state.Combination.Meet(state.Met, operand.Distance(state.Point)) }).Met,
                new Enclosed(_enclosed));
        public bool Equals([NotNullWhen(true)] Combined? other) => other is not null && Combination == other.Combination && Operands == other.Operands;
        public override int GetHashCode() => HashCode.Combine(Operands, Combination);
        private protected override Option<Bounds> Bounded(Func<ScalarField, Option<Bounds>> operand) => Combination.Bounded(Operands.Map(operand));

        private readonly struct Enclosed(ImmutableArray<ScalarField> fields) : IBoundsMeasure {
            public double At(int item, Vector3D<double> point) => fields[item].Distance(point);
        }
    }

    public sealed record Difference(ScalarField Body, ScalarField Cutter) : ScalarField {
        public override double Distance(Vector3D<double> point) => double.Max(Body.Distance(point), -Cutter.Distance(point));
        private protected override Option<Bounds> Bounded(Func<ScalarField, Option<Bounds>> operand) => operand(Body);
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

        private protected override Option<Bounds> Bounded(Func<ScalarField, Option<Bounds>> operand) => Grown(Combination.Union.Bounded([operand(A), operand(B)]), Radius / 4d);

        public static Fin<Blend> Validated(ScalarField a, ScalarField b, double radius) => Fault.Unless(double.IsFinite(radius) && radius > 0d, GeometryReason.Range, radius).Map(_ => new Blend(a, b, radius));
    }

    public sealed record Offset(ScalarField Field, ScalarField Amount) : ScalarField {
        public override double Distance(Vector3D<double> point) => Field.Distance(point) - Amount.Distance(point);
        private protected override Option<Bounds> Bounded(Func<ScalarField, Option<Bounds>> operand) => Grown(operand(Field), Amount.Constant);
    }

    public sealed record Shell(ScalarField Field, ScalarField Thickness) : ScalarField {
        public override double Distance(Vector3D<double> point) => double.Abs(Field.Distance(point)) - (Thickness.Distance(point) / 2d);
        private protected override Option<Bounds> Bounded(Func<ScalarField, Option<Bounds>> operand) => Grown(operand(Field), Thickness.Constant.Map(static thickness => thickness / 2d));
    }

    public sealed record Moved : ScalarField {
        private const double Rounding = 1e-12;
        private readonly AffineMap _inverse;
        private readonly double _scale;
        private Moved(ScalarField field, AffineMap map, double scale) => (Field, Map, _scale, _inverse) = (field, map, scale, map.Inverse());
        public ScalarField Field { get; }
        public AffineMap Map { get; }
        private protected override bool IsMetric => Map.UniformScale(Rounding).IsSome;
        public override double Distance(Vector3D<double> point) => _scale * Field.Distance(_inverse.Apply(point));
        private protected override Option<Bounds> Bounded(Func<ScalarField, Option<Bounds>> operand) => operand(Field).Bind(bounds => bounds.Transformed(Map).ToOption());

        public static Fin<Moved> Of(ScalarField field, AffineMap map, double tolerance)
            => map.UniformScale(tolerance).ToFin(Fault.Of(GeometryReason.Distortion, map)).Map(scale => new Moved(field, map, scale));
    }
}
