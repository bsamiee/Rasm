namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Bounds {
    private Bounds(Vector3D<double> min, Vector3D<double> max) => (Min, Max) = (min, max);
    public Vector3D<double> Min { get; }
    public Vector3D<double> Max { get; }

    public Bounds Union(Bounds other) => new(Min.Each(other.Min, double.Min), Max.Each(other.Max, double.Max));
    public Option<Bounds> Intersection(Bounds other) => Validated(Min.Each(other.Min, double.Max), Max.Each(other.Max, double.Min)).ToOption();
    public Fin<Bounds> Inflated(double amount) => new Vector3D<double>(amount, amount, amount) switch { var margin => Validated(Min - margin, Max + margin) };

    public Fin<Bounds> Transformed(AffineMap map)
        => (map.X * Min.X, map.X * Max.X, map.Y * Min.Y, map.Y * Max.Y, map.Z * Min.Z, map.Z * Max.Z) switch {
            var (x0, x1, y0, y1, z0, z1) => Validated(
                x0.Each(x1, double.Min) + y0.Each(y1, double.Min) + z0.Each(z1, double.Min) + map.Translation,
                x0.Each(x1, double.Max) + y0.Each(y1, double.Max) + z0.Each(z1, double.Max) + map.Translation),
        };

    public static Fin<Bounds> Validated(Vector3D<double> min, Vector3D<double> max)
        => (Fault.Unless(min.IsFinite && max.IsFinite, GeometryRule.Range, (min, max)), Fault.Unless(min.X <= max.X && min.Y <= max.Y && min.Z <= max.Z, GeometryRule.Order, (min, max)))
            .Apply((_, _) => new Bounds(min, max)).As();
}

[SmartEnum]
public sealed partial class Combination {
    public static readonly Combination Union = new(double.PositiveInfinity, double.Min, static operands =>
        from found in operands.Traverse(static bounds => bounds).As()
        from head in found.Head
        select found.Tail.Fold(head, static (held, next) => held.Union(next)));
    public static readonly Combination Intersection = new(double.NegativeInfinity, double.Max, static operands =>
        from found in Some(operands.Somes())
        from head in found.Head
        let extent = found.Tail.Fold((Low: head.Min, High: head.Max), static (held, next) =>
            (held.Low.Each(next.Min, double.Max), held.High.Each(next.Max, double.Min)))
        let min = extent.Low.Each(extent.High, static (l, h) => l <= h ? l : (l / 2d) + (h / 2d))
        let max = extent.Low.Each(extent.High, static (l, h) => l <= h ? h : (l / 2d) + (h / 2d))
        from clamped in Bounds.Validated(min, max).ToOption()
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
            => (Fault.Unless(origin.IsFinite, GeometryRule.Range, origin), normal.Normalized().ToFin(Fault.Of(GeometryRule.Degenerate, normal)))
                .Apply((_, unitNormal) => new HalfSpace(origin, unitNormal)).As();
    }

    public sealed record Ball : ScalarField {
        private Ball(Vector3D<double> center, double radius) => (Center, Radius) = (center, radius);
        public Vector3D<double> Center { get; }
        public double Radius { get; }
        public override Option<Bounds> Bounds => Grown(Geometry.Bounds.Validated(Center, Center).ToOption(), Radius);
        public override double Distance(Vector3D<double> point) => (point - Center).Norm - Radius;

        public static Fin<Ball> Validated(Vector3D<double> center, double radius)
            => (Fault.Unless(center.IsFinite, GeometryRule.Range, center), Fault.Unless(double.IsFinite(radius) && radius > 0d, GeometryRule.Range, radius))
                .Apply((_, _) => new Ball(center, radius)).As();
    }

    public sealed record Box(Bounds Extent) : ScalarField {
        public override Option<Bounds> Bounds => Extent;
        public override double Distance(Vector3D<double> point)
            => (Extent.Min - point).Each(point - Extent.Max, double.Max) switch {
                var reach => reach.Each(default, double.Max).Norm + double.Min(double.Max(reach.X, double.Max(reach.Y, reach.Z)), 0d),
            };
    }

    public sealed record Measured : ScalarField {
        private readonly Func<Vector3D<double>, double> _sample;
        public Measured(Func<Vector3D<double>, double> sample, Option<Bounds> bounds) => (_sample, Bounds) = (sample, bounds);
        public override Option<Bounds> Bounds { get; }
        public override double Distance(Vector3D<double> point) => _sample(point);
    }

    public sealed record Level(Func<Vector3D<DScalar3<double>>, DScalar3<double>> Field) : ScalarField {
        public override double Distance(Vector3D<double> point)
            => DScalar3<double>.Variables(point.X, point.Y, point.Z) switch {
                var (x, y, z) => Field(new(x, y, z)) switch {
                    var f => (f.Value, new Vector3D<double>(f.G(0), f.G(1), f.G(2)).Norm) switch {
                        (0d, _) => 0d,
                        (var value, 0d) => value,
                        (var value, var gradient) => value / gradient,
                    },
                },
            };
    }

    public sealed record Uniform : ScalarField {
        private Uniform(double value) => Value = value;
        public double Value { get; }
        public override Option<double> Constant => Value;
        public override double Distance(Vector3D<double> point) => Value;

        public static Fin<Uniform> Validated(double value) => Fault.Unless(double.IsFinite(value), GeometryRule.Range, value).Map(_ => new Uniform(value));
    }

    // --- [COMBINATORS]

    public sealed record Combined(Seq<ScalarField> Operands, Combination Combination) : ScalarField {
        public override Option<Bounds> Bounds => Combination.Bounded(Operands.Map(static operand => operand.Bounds));
        public override double Distance(Vector3D<double> point) => Operands.Fold(Combination.Identity, (met, operand) => Combination.Meet(met, operand.Distance(point)));
    }

    public sealed record Difference(ScalarField Body, ScalarField Cutter) : ScalarField {
        public override Option<Bounds> Bounds => Body.Bounds;
        public override double Distance(Vector3D<double> point) => double.Max(Body.Distance(point), -Cutter.Distance(point));
    }

    public sealed record Blend : ScalarField {
        private Blend(ScalarField a, ScalarField b, double radius) => (A, B, Radius) = (a, b, radius);
        public ScalarField A { get; }
        public ScalarField B { get; }
        public double Radius { get; }
        public override Option<Bounds> Bounds => Grown(Combination.Union.Bounded([A.Bounds, B.Bounds]), Radius / 4d);
        public override double Distance(Vector3D<double> point)
            => (A.Distance(point), B.Distance(point)) switch {
                var (a, b) => double.Max(Radius - double.Abs(a - b), 0d) switch {
                    var overlap => double.FusedMultiplyAdd(overlap, -0.25d * (overlap / Radius), double.Min(a, b)),
                },
            };

        public static Fin<Blend> Validated(ScalarField a, ScalarField b, double radius) => Fault.Unless(double.IsFinite(radius) && radius > 0d, GeometryRule.Range, radius).Map(_ => new Blend(a, b, radius));
    }

    public sealed record Offset(ScalarField Field, ScalarField Amount) : ScalarField {
        public override Option<Bounds> Bounds => Grown(Field.Bounds, Amount.Constant);
        public override double Distance(Vector3D<double> point) => Field.Distance(point) - Amount.Distance(point);
    }

    public sealed record Shell(ScalarField Field, ScalarField Thickness) : ScalarField {
        public override Option<Bounds> Bounds => Grown(Field.Bounds, Thickness.Constant.Map(static thickness => thickness / 2d));
        public override double Distance(Vector3D<double> point) => double.Abs(Field.Distance(point)) - (Thickness.Distance(point) / 2d);
    }

    public sealed record Moved : ScalarField {
        private Moved(ScalarField field, AffineMap map, double scale) => (Field, Map, Scale, Inverse) = (field, map, scale, map.Inverse());
        public ScalarField Field { get; }
        public AffineMap Map { get; }
        private double Scale { get; }
        private AffineMap Inverse { get; }
        public override Option<Bounds> Bounds => Field.Bounds.Bind(bounds => bounds.Transformed(Map).ToOption());
        public override double Distance(Vector3D<double> point) => Scale * Field.Distance(Inverse.Apply(point));

        public static Fin<Moved> Of(ScalarField field, AffineMap map, double tolerance)
            => map.UniformScale(tolerance).ToFin(Fault.Of(GeometryRule.Distortion, map)).Map(scale => new Moved(field, map, scale));
    }
}
