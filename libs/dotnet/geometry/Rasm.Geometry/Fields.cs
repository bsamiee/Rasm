namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Bounds {
    private Bounds(Vector3D<double> min, Vector3D<double> max) => (Min, Max) = (min, max);
    public Vector3D<double> Min { get; }
    public Vector3D<double> Max { get; }

    public Bounds Union(Bounds other) => new(Min.Lower(other.Min), Max.Upper(other.Max));
    public Option<Bounds> Intersection(Bounds other) => Validated(Min.Upper(other.Min), Max.Lower(other.Max)).ToOption();
    public Fin<Bounds> Inflated(double amount) {
        Vector3D<double> margin = new(amount, amount, amount);
        return Validated(Min - margin, Max + margin);
    }

    internal Vector3D<double> Reach(Vector3D<double> point) => (Min - point).Upper(point - Max);

    public Fin<Bounds> Transformed(AffineMap map) {
        (Vector3D<double> low, Vector3D<double> high) = Seq((Start: map.X * Min.X, End: map.X * Max.X), (Start: map.Y * Min.Y, End: map.Y * Max.Y), (Start: map.Z * Min.Z, End: map.Z * Max.Z))
            .Fold((Low: map.Translation, High: map.Translation), static (swept, axis) => (swept.Low + axis.Start.Lower(axis.End), swept.High + axis.Start.Upper(axis.End)));
        return Validated(low, high);
    }

    [MethodShape]
    public static Fin<Bounds> Validated(Vector3D<double> min, Vector3D<double> max)
        => (guard<Error>(min.IsFinite && max.IsFinite, () => new GeometryError.Range<(Vector3D<double>, Vector3D<double>)>((min, max))).ToFin(),
            guard<Error>(min.X <= max.X && min.Y <= max.Y && min.Z <= max.Z, () => new GeometryError.Order<Vector3D<double>>(min, max)).ToFin())
            .Apply((_, _) => new Bounds(min, max)).As();
}

[SmartEnum]
public sealed partial class Combination {
    public static readonly Combination Union = new(double.PositiveInfinity, double.Min, static operands =>
        from found in operands.Traverse(static bounds => bounds).As()
        from head in found.Head
        select found.Tail.Fold(head, static (held, next) => held.Union(next)));
    public static readonly Combination Intersection = new(double.NegativeInfinity, double.Max, static operands => {
        Seq<Bounds> found = operands.Somes();
        return from head in found.Head
               let extent = found.Tail.Fold((Low: head.Min, High: head.Max), static (held, next) => (held.Low.Upper(next.Min), held.High.Lower(next.Max)))
               let middle = extent.Low / 2d + extent.High / 2d
               from clamped in Bounds.Validated(extent.Low.Lower(middle), extent.High.Upper(middle)).ToOption()
               select clamped;
    });

    internal double Identity { get; }

    [UseDelegateFromConstructor]
    internal partial double Meet(double held, double next);

    [UseDelegateFromConstructor]
    internal partial Option<Bounds> Bounded(Seq<Option<Bounds>> operands);
}

public closed record ScalarField {

    // --- [EVALUATION]

    internal virtual double Steepness => 0d;
    public Option<Bounds> Bounds => BoundsAt(0d);
    public abstract double Distance(Vector3D<double> point);
    public virtual Option<Bounds> BoundsAt(double level) => None;

    // --- [LEAVES]

    public sealed record HalfSpace : ScalarField {
        private HalfSpace(Vector3D<double> origin, Vector3D<double> normal) => (Origin, Normal) = (origin, normal);
        public Vector3D<double> Origin { get; }
        public Vector3D<double> Normal { get; }
        public override double Distance(Vector3D<double> point) => (point / 2d - Origin / 2d).Dot(Normal) * 2d;

        [MethodShape]
        public static Fin<HalfSpace> Validated(Vector3D<double> origin, Vector3D<double> normal)
            => (guard<Error>(origin.IsFinite, () => new GeometryError.Range<Vector3D<double>>(origin)).ToFin(),
                guard<Error>(normal.IsFinite && normal.IsNonZero, () => new GeometryError.Degenerate<Vector3D<double>>(normal)).ToFin())
                .Apply((_, _) => new HalfSpace(origin, (normal / normal.Extent).Normalize())).As();
    }

    public sealed record Ball : ScalarField {
        private Ball(Vector3D<double> center, double radius) => (Center, Radius) = (center, radius);
        public Vector3D<double> Center { get; }
        public double Radius { get; }
        public override double Distance(Vector3D<double> point) => (point - Center).Norm - Radius;
        internal override double Steepness => 1d;
        public override Option<Bounds> BoundsAt(double level) {
            double reach = Radius + double.Max(level, 0d);
            Vector3D<double> margin = new(reach, reach, reach);
            return Geometry.Bounds.Validated(Center - margin, Center + margin).ToOption();
        }

        [MethodShape]
        public static Fin<Ball> Validated(Vector3D<double> center, double radius)
            => (guard<Error>(center.IsFinite,
                () => new GeometryError.Range<Vector3D<double>>(center)).ToFin(),
                guard<Error>(double.IsFinite(radius) && radius > 0d, () => new GeometryError.Range<double>(radius)).ToFin())
                .Apply((_, _) => new Ball(center, radius)).As();
    }

    public sealed record Box(Bounds Extent) : ScalarField {
        public override double Distance(Vector3D<double> point) {
            Vector3D<double> reach = Extent.Reach(point);
            return reach.Upper(default).Norm + double.Min(double.Max(reach.X, double.Max(reach.Y, reach.Z)), 0d);
        }

        internal override double Steepness => 1d;
        public override Option<Bounds> BoundsAt(double level) => Extent.Inflated(double.Max(level, 0d)).ToOption();
    }

    public sealed record Measured(Func<Vector3D<double>, double> Sample, Option<Bounds> Extent, double MinimumSlope = 0d) : ScalarField {
        public override double Distance(Vector3D<double> point) => Sample(point);
        internal override double Steepness => MinimumSlope is > 0d and < double.PositiveInfinity ? MinimumSlope : 0d;

        public override Option<Bounds> BoundsAt(double level)
            => level <= 0d ? Extent : Extent.Bind(extent => Steepness > 0d ? extent.Inflated(level / Steepness).ToOption() : None);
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
        public override double Distance(Vector3D<double> point) => Value;

        [MethodShape]
        public static Fin<Uniform> Validated(double value)
            => guard<Error>(double.IsFinite(value), () => new GeometryError.Range<double>(value)).ToFin().Map(_ => new Uniform(value));
    }

    // --- [COMBINATORS]

    public sealed record Combined : ScalarField {
        private readonly Option<Cluster> _clustered;
        private readonly Seq<ScalarField> _scanned;
        public Combined(Seq<ScalarField> operands, Combination combination) {
            (Operands, Combination) = (operands.Strict(), combination);
            (_scanned, Seq<Cluster> leaves) = combination == Combination.Union
                ? Operands.Fold((Scan: Seq<ScalarField>(), Leaves: Seq<Cluster>()), static (parts, field) =>
                    field.Bounds.Filter(_ => field.Steepness > 0d).Match(
                        Some: extent => (parts.Scan, parts.Leaves.Add(new Cluster.Leaf(field, extent))),
                        None: () => (parts.Scan.Add(field), parts.Leaves)))
                : (Operands, Seq<Cluster>());
            _clustered = leaves.IsEmpty ? None : Some(Cluster.Joined([.. leaves]));
            Steepness = _scanned.IsEmpty ? _clustered.Match(Some: static tree => tree.Steepness, None: static () => 0d) : 0d;
        }
        public Seq<ScalarField> Operands { get; }
        public Combination Combination { get; }
        internal override double Steepness { get; }
        public override Option<Bounds> BoundsAt(double level) => Combination.Bounded(Operands.Map(operand => operand.BoundsAt(level)));
        public override double Distance(Vector3D<double> point) {
            double met = _scanned.Fold(Combination.Identity, (held, operand) => Combination.Meet(held, operand.Distance(point)));
            return _clustered.Match(Some: cluster => cluster.Nearest(point, met), None: () => met);
        }
    }

    public sealed record Difference(ScalarField Body, ScalarField Cutter) : ScalarField {
        public override double Distance(Vector3D<double> point) => double.Max(Body.Distance(point), -Cutter.Distance(point));
        public override Option<Bounds> BoundsAt(double level) => Body.BoundsAt(level);
    }

    public sealed record Blend : ScalarField {
        private Blend(ScalarField a, ScalarField b, double radius) => (A, B, Radius) = (a, b, radius);
        public ScalarField A { get; }
        public ScalarField B { get; }
        public double Radius { get; }
        public override double Distance(Vector3D<double> point) {
            (double a, double b) = (A.Distance(point), B.Distance(point));
            double overlap = a == b ? Radius : double.Max(Radius - double.Abs(a - b), 0d);
            return double.FusedMultiplyAdd(overlap, -0.25d * (overlap / Radius), double.Min(a, b));
        }

        public override Option<Bounds> BoundsAt(double level) => Combination.Union.Bounded([A.BoundsAt(level + Radius / 4d), B.BoundsAt(level + Radius / 4d)]);

        [MethodShape]
        public static Fin<Blend> Validated(ScalarField a, ScalarField b, double radius)
            => guard<Error>(double.IsFinite(radius) && radius > 0d, () => new GeometryError.Range<double>(radius)).ToFin().Map(_ => new Blend(a, b, radius));
    }

    public sealed record Offset(ScalarField Field, ScalarField Amount) : ScalarField {
        public override double Distance(Vector3D<double> point) => Field.Distance(point) - Amount.Distance(point);
        public override Option<Bounds> BoundsAt(double level) => Amount is Uniform amount ? Field.BoundsAt(level + amount.Value) : None;
    }

    public sealed record Shell(ScalarField Field, ScalarField Thickness) : ScalarField {
        public override double Distance(Vector3D<double> point) => double.Abs(Field.Distance(point)) - Thickness.Distance(point) / 2d;
        public override Option<Bounds> BoundsAt(double level) => Thickness is Uniform thickness ? Field.BoundsAt(level + thickness.Value / 2d) : None;
    }

    public sealed record Moved : ScalarField {
        private readonly AffineMap _inverse;
        private readonly double _scale;
        private Moved(ScalarField field, AffineMap map, (double Minimum, double Mean, double Maximum) stretch)
            => (Field, Map, Steepness, _scale, _inverse) = (field, map, field.Steepness * (stretch.Mean / stretch.Maximum), stretch.Mean, map.Inverse());
        public ScalarField Field { get; }
        public AffineMap Map { get; }
        public override double Distance(Vector3D<double> point) => _scale * Field.Distance(_inverse.Apply(point));
        internal override double Steepness { get; }
        public override Option<Bounds> BoundsAt(double level) => Field.BoundsAt(level / _scale).Bind(bounds => bounds.Transformed(Map).ToOption());

        public static Fin<Moved> Of(ScalarField field, AffineMap map, double tolerance)
            => map.Stretch(tolerance).ToFin(new GeometryError.Distortion(map, tolerance)).Map(stretch => new Moved(field, map, stretch));
    }
}

internal closed record Cluster(Bounds Extent, double Steepness) {
    private static readonly ImmutableArray<Func<Vector3D<double>, double>> s_axes = [static at => at.X, static at => at.Y, static at => at.Z];

    private double Floor(Vector3D<double> point) => Extent.Reach(point).Upper(default).Norm switch { 0d => double.NegativeInfinity, var away => Steepness * away };
    private protected abstract double Reached(Vector3D<double> point, double held);
    internal double Nearest(Vector3D<double> point, double held, double? floor = null) => (floor ?? Floor(point)) >= held ? held : Reached(point, held);

    internal sealed record Leaf(ScalarField Field, Bounds Extent) : Cluster(Extent, Field.Steepness) {
        private protected override double Reached(Vector3D<double> point, double held) => double.Min(held, Field.Distance(point));
    }

    internal static Cluster Joined(ImmutableArray<Cluster> parts) {
        if (parts is [var only]) return only;

        Bounds extent = parts.Select(static part => part.Extent).Aggregate(static (held, next) => held.Union(next));
        Vector3D<double> size = extent.Max / 2d - extent.Min / 2d;
        Func<Vector3D<double>, double> axis = s_axes.Select(along => (Along: along, Length: along(size))).MaxBy(static row => row.Length).Along;
        ImmutableArray<Cluster> sorted = parts.Sort((left, right) => axis(left.Extent.Min / 2d + left.Extent.Max / 2d).CompareTo(axis(right.Extent.Min / 2d + right.Extent.Max / 2d)));
        int middle = sorted.Length / 2;
        return new Pair(Joined(sorted[..middle]), Joined(sorted[middle..]), extent);
    }

    private sealed record Pair(Cluster Low, Cluster High, Bounds Extent) : Cluster(Extent, double.Min(Low.Steepness, High.Steepness)) {

        private protected override double Reached(Vector3D<double> point, double held) {
            (double low, double high) = (Low.Floor(point), High.Floor(point));
            return low <= high ? High.Nearest(point, Low.Nearest(point, held, low), high) : Low.Nearest(point, High.Nearest(point, held, high), low);
        }
    }
}
