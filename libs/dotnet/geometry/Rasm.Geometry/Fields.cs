using System.Diagnostics.CodeAnalysis;
using System.Runtime.InteropServices;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Bounds {
    private Bounds(Vector3D<double> min, Vector3D<double> max) => (Min, Max) = (min, max);
    public Vector3D<double> Min { get; }
    public Vector3D<double> Max { get; }

    public Vector3D<double> Center => Min / 2d + Max / 2d;
    public Vector3D<double> HalfSize => Max / 2d - Min / 2d;
    public Vector3D<double> Size => Max - Min;

    public double SurfaceArea
        => Size is { IsFinite: true } size ? 2d * (size.X * size.Y + size.Y * size.Z + size.Z * size.X) : double.PositiveInfinity;

    public double Volume => Size is { IsFinite: true } size ? size.X * size.Y * size.Z : double.PositiveInfinity;

    public bool Contains(Vector3D<double> point)
        => point.X >= Min.X && point.X <= Max.X && point.Y >= Min.Y && point.Y <= Max.Y && point.Z >= Min.Z && point.Z <= Max.Z;

    public bool Intersects(Bounds other)
        => Min.X <= other.Max.X && Max.X >= other.Min.X && Min.Y <= other.Max.Y && Max.Y >= other.Min.Y && Min.Z <= other.Max.Z && Max.Z >= other.Min.Z;

    public Bounds Union(Bounds other) => new(Min.Lower(other.Min), Max.Upper(other.Max));
    public Option<Bounds> Intersection(Bounds other) => Validated(Min.Upper(other.Min), Max.Lower(other.Max)).ToOption();

    public Fin<Bounds> Inflated(double amount) {
        Vector3D<double> margin = new(amount, amount, amount);
        return Validated(Min - margin, Max + margin);
    }

    public Fin<Bounds> Include(Vector3D<double> point) => Validated(Min.Lower(point), Max.Upper(point));

    internal Vector3D<double> Reach(Vector3D<double> point) => (Min - point).Upper(point - Max);

    public double Distance(Vector3D<double> point) => Reach(point).Upper(default).Norm;

    public double SignedDistance(Vector3D<double> point) {
        Vector3D<double> reach = Reach(point);
        return reach.Upper(default).Norm + double.Min(double.Max(reach.X, double.Max(reach.Y, reach.Z)), 0d);
    }

    public Option<(double Enter, double Exit)> Slab(Vector3D<double> origin, Vector3D<double> direction, ParameterSpan range) {
        static (double Low, double High) Axis(double o, double d, double lo, double hi)
            => d is 0d
                ? o >= lo && o <= hi ? (double.NegativeInfinity, double.PositiveInfinity) : (double.PositiveInfinity, double.NegativeInfinity)
                : ((lo - o) / d, (hi - o) / d) switch {
                    var (t0, t1) => (double.Min(t0, t1), double.Max(t0, t1)),
                };

        (double lx, double hx) = Axis(origin.X, direction.X, Min.X, Max.X);
        (double ly, double hy) = Axis(origin.Y, direction.Y, Min.Y, Max.Y);
        (double lz, double hz) = Axis(origin.Z, direction.Z, Min.Z, Max.Z);
        double enter = double.Max(range.Start, double.Max(lx, double.Max(ly, lz)));
        double exit = double.Min(range.End, double.Min(hx, double.Min(hy, hz)));
        return enter <= exit && double.IsFinite(enter) && double.IsFinite(exit) ? Some((enter, exit)) : None;
    }

    public Fin<Bounds> Transformed(AffineMap map) {
        (Vector3D<double> low, Vector3D<double> high) = Seq((Start: map.X * Min.X, End: map.X * Max.X), (Start: map.Y * Min.Y, End: map.Y * Max.Y), (Start: map.Z * Min.Z, End: map.Z * Max.Z))
            .Fold((Low: map.Translation, High: map.Translation), static (swept, axis) => (swept.Low + axis.Start.Lower(axis.End), swept.High + axis.Start.Upper(axis.End)));
        return Validated(low, high);
    }

    public static Fin<Bounds> Enclosing(Seq<Vector3D<double>> points)
        => (guard<Error>(!points.IsEmpty, () => new GeometryError.Cardinality<int>(points.Count)).ToFin(),
            guard<Error>(points.ForAll(static point => point.IsFinite), () => new GeometryError.Range<Seq<Vector3D<double>>>(points)).ToFin())
            .Apply((_, _) => {
                (Vector3D<double> min, Vector3D<double> max) = points.Tail.Fold(
                    (Min: points[0], Max: points[0]),
                    static (box, point) => (box.Min.Lower(point), box.Max.Upper(point)));
                return new Bounds(min, max);
            }).As();

    internal static Bounds Of(Vector3D<double> min, Vector3D<double> max) => new(min, max);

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
    internal virtual double Lipschitz => 1d;
    public Option<Bounds> Bounds => BoundsAt(0d);
    public abstract double Distance(Vector3D<double> point);
    public virtual Option<Bounds> BoundsAt(double level) => None;

    public virtual Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) {
        Vector3D<double> k0 = new(1d, -1d, -1d);
        Vector3D<double> k1 = new(-1d, -1d, 1d);
        Vector3D<double> k2 = new(-1d, 1d, -1d);
        Vector3D<double> k3 = new(1d, 1d, 1d);
        return (k0 * Distance(point + step * k0)
            + k1 * Distance(point + step * k1)
            + k2 * Distance(point + step * k2)
            + k3 * Distance(point + step * k3)) / (4d * step);
    }

    public Option<Vector3D<double>> Normal(Vector3D<double> point, double step = 1e-6d)
        => Gradient(point, step) is var gradient && gradient.Norm is > 0d and < double.PositiveInfinity and var length
            ? Some(gradient / length)
            : None;

    public Fin<Unit> Sample(ReadOnlySpan<Vector3D<double>> points, Span<double> distances) {
        switch (points.Length == distances.Length) {
            case false:
                return new GeometryError.Cardinality<(int, int)>((points.Length, distances.Length));
            case true:
                SampleRange(points, distances, 0, points.Length);
                return unit;
        }
    }

    private void SampleRange(ReadOnlySpan<Vector3D<double>> points, Span<double> distances, int start, int count) {
        switch (count) {
            case <= 0:
                return;
            case 1:
                distances[start] = Distance(points[start]);
                return;
            default:
                int half = count / 2;
                SampleRange(points, distances, start, half);
                SampleRange(points, distances, start + half, count - half);
                return;
        }
    }

    public Fin<Option<(double Distance, Vector3D<double> Point, Vector3D<double> Normal)>> Trace(
        Vector3D<double> origin, Vector3D<double> direction, ParameterSpan range,
        double tolerance = 1e-6d, int maxSteps = 256, double stepFactor = 1d, double gradientStep = 1e-6d)
        => (guard<Error>(origin.IsFinite, () => new GeometryError.Range<Vector3D<double>>(origin)).ToFin(),
            guard<Error>(direction.IsFinite && direction.IsNonZero, () => new GeometryError.Degenerate<Vector3D<double>>(direction)).ToFin(),
            guard<Error>(tolerance is > 0d and < double.PositiveInfinity, () => new GeometryError.Range<double>(tolerance)).ToFin(),
            guard<Error>(maxSteps >= 1, () => new GeometryError.Cardinality<int>(maxSteps)).ToFin(),
            guard<Error>(stepFactor is > 0d and <= 1d, () => new GeometryError.Range<double>(stepFactor)).ToFin(),
            guard<Error>(gradientStep is > 0d and < double.PositiveInfinity, () => new GeometryError.Range<double>(gradientStep)).ToFin())
            .Apply(static (_, _, _, _, _, _) => unit).As()
            .Map(_ => {
                Vector3D<double> unitDir = direction.Unit;
                double scale = stepFactor / double.Max(1d, Lipschitz);
                Option<(double Enter, double Exit)> window = Bounds.Match(
                    Some: box => box.Slab(origin, unitDir, range),
                    None: () => Some((range.Start, range.End)));
                return window.Bind(span => {
                    (_, Option<double> hit, _) = Range(0, maxSteps).FoldWhile(
                        (T: span.Enter, Hit: Option<double>.None, Done: false),
                        (state, _) => {
                            double d = Distance(origin + state.T * unitDir);
                            return (!double.IsFinite(d), double.Abs(d) <= tolerance) switch {
                                (true, _) => (state.T, None, true),
                                (false, true) => (state.T, Some(state.T), true),
                                (false, false) => (state.T + double.Max(double.Abs(d) * scale, tolerance * 0.5d)) switch {
                                    var next when next > span.Exit => (next, None, true),
                                    var next => (next, None, false),
                                },
                            };
                        },
                        static pair => !pair.State.Done);
                    return hit.Map(distance => {
                        Vector3D<double> point = origin + distance * unitDir;
                        return (distance, point, Normal(point, gradientStep).IfNone(-unitDir));
                    });
                });
            });

    public Fin<Vector3D<double>> Project(Vector3D<double> point, double tolerance = 1e-9d, int maxSteps = 32, double gradientStep = 1e-6d)
        => (guard<Error>(point.IsFinite, () => new GeometryError.Range<Vector3D<double>>(point)).ToFin(),
            guard<Error>(tolerance is > 0d and < double.PositiveInfinity, () => new GeometryError.Range<double>(tolerance)).ToFin(),
            guard<Error>(maxSteps >= 1, () => new GeometryError.Cardinality<int>(maxSteps)).ToFin(),
            guard<Error>(gradientStep is > 0d and < double.PositiveInfinity, () => new GeometryError.Range<double>(gradientStep)).ToFin())
            .Apply(static (_, _, _, _) => unit).As()
            .Bind(_ => {
                (Vector3D<double> settled, _) = Range(0, maxSteps).FoldWhile(
                    (At: point, Done: false),
                    (state, _) => {
                        double d = Distance(state.At);
                        Vector3D<double> g = Gradient(state.At, gradientStep);
                        double g2 = g.Dot(g);
                        return (!double.IsFinite(d) || double.Abs(d) <= tolerance, g2 is > 0d and < double.PositiveInfinity) switch {
                            (true, _) => (state.At, true),
                            (false, true) => (state.At - d / g2 * g, false),
                            (false, false) => (state.At, true),
                        };
                    },
                    static pair => !pair.State.Done);
                return guard<Error>(settled.IsFinite, () => new GeometryError.Range<Vector3D<double>>(point)).ToFin().Map(_ => settled);
            });

    // --- [LEAVES]

    public sealed record HalfSpace : ScalarField {
        private HalfSpace(Vector3D<double> origin, Vector3D<double> normal) => (Origin, Normal) = (origin, normal);
        public Vector3D<double> Origin { get; }
        public new Vector3D<double> Normal { get; }
        public override double Distance(Vector3D<double> point) => (point / 2d - Origin / 2d).Dot(Normal) * 2d;
        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) => Normal;

        [MethodShape]
        public static Fin<HalfSpace> Validated(Vector3D<double> origin, Vector3D<double> normal)
            => (guard<Error>(origin.IsFinite, () => new GeometryError.Range<Vector3D<double>>(origin)).ToFin(),
                guard<Error>(normal.IsFinite && normal.IsNonZero, () => new GeometryError.Degenerate<Vector3D<double>>(normal)).ToFin())
                .Apply((_, _) => new HalfSpace(origin, normal.Unit)).As();
    }

    public sealed record Ball : ScalarField {
        private Ball(Vector3D<double> center, double radius) => (Center, Radius) = (center, radius);
        public Vector3D<double> Center { get; }
        public double Radius { get; }
        public override double Distance(Vector3D<double> point) => (point - Center).Norm - Radius;

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) {
            Vector3D<double> offset = point - Center;
            return offset.Norm is > 0d and < double.PositiveInfinity and var length ? offset / length : default;
        }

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
        public override double Distance(Vector3D<double> point) => Extent.SignedDistance(point);

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) {
            static double AxisSign(double coord, double min, double max, double outside)
                => outside > 0d ? coord > max ? outside : -outside : 0d;

            Vector3D<double> reach = Extent.Reach(point);
            Vector3D<double> outside = reach.Upper(default);
            Vector3D<double> exterior = new(
                AxisSign(point.X, Extent.Min.X, Extent.Max.X, outside.X),
                AxisSign(point.Y, Extent.Min.Y, Extent.Max.Y, outside.Y),
                AxisSign(point.Z, Extent.Min.Z, Extent.Max.Z, outside.Z));
            Vector3D<double> center = Extent.Center;
            return exterior.Norm switch {
                > 0d and < double.PositiveInfinity and var length => exterior / length,
                _ => (reach.X >= reach.Y && reach.X >= reach.Z, reach.Y >= reach.Z) switch {
                    (true, _) => new(point.X >= center.X ? 1d : -1d, 0d, 0d),
                    (false, true) => new(0d, point.Y >= center.Y ? 1d : -1d, 0d),
                    (false, false) => new(0d, 0d, point.Z >= center.Z ? 1d : -1d),
                },
            };
        }

        internal override double Steepness => 1d;
        public override Option<Bounds> BoundsAt(double level) => Extent.Inflated(double.Max(level, 0d)).ToOption();
    }

    public sealed record Capsule : ScalarField {
        private readonly Vector3D<double> _segment;
        private readonly double _lengthSquared;

        private Capsule(Vector3D<double> start, Vector3D<double> end, double radius) {
            (Start, End, Radius) = (start, end, radius);
            _segment = end - start;
            _lengthSquared = _segment.Dot(_segment);
        }

        public Vector3D<double> Start { get; }
        public Vector3D<double> End { get; }
        public double Radius { get; }
        internal override double Steepness => 1d;

        public override double Distance(Vector3D<double> point) {
            double projection = _lengthSquared is > 0d and < double.PositiveInfinity
                ? double.Clamp((point - Start).Dot(_segment) / _lengthSquared, 0d, 1d)
                : 0d;
            return (point - (Start + projection * _segment)).Norm - Radius;
        }

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) {
            double projection = _lengthSquared is > 0d and < double.PositiveInfinity
                ? double.Clamp((point - Start).Dot(_segment) / _lengthSquared, 0d, 1d)
                : 0d;
            Vector3D<double> offset = point - (Start + projection * _segment);
            return offset.Norm is > 0d and < double.PositiveInfinity and var length ? offset / length : default;
        }

        public override Option<Bounds> BoundsAt(double level)
            => Geometry.Bounds.Of(Start.Lower(End), Start.Upper(End)).Inflated(Radius + double.Max(level, 0d)).ToOption();

        [MethodShape]
        public static Fin<Capsule> Validated(Vector3D<double> start, Vector3D<double> end, double radius)
            => (guard<Error>(start.IsFinite && end.IsFinite, () => new GeometryError.Range<(Vector3D<double>, Vector3D<double>)>((start, end))).ToFin(),
                guard<Error>(radius is > 0d and < double.PositiveInfinity, () => new GeometryError.Range<double>(radius)).ToFin())
                .Apply((_, _) => new Capsule(start, end, radius)).As();
    }

    public sealed record Cylinder : ScalarField {
        private Cylinder(Vector3D<double> basePoint, Vector3D<double> axis, double height, double radius)
            => (Base, Axis, Height, Radius) = (basePoint, axis, height, radius);

        public Vector3D<double> Base { get; }
        public Vector3D<double> Axis { get; }
        public double Height { get; }
        public double Radius { get; }
        internal override double Steepness => 1d;

        public override double Distance(Vector3D<double> point) {
            Vector3D<double> delta = point - Base;
            double along = delta.Dot(Axis);
            double dRadial = (delta - along * Axis).Norm - Radius;
            double dAxial = double.Max(-along, along - Height);
            return double.Hypot(double.Max(dRadial, 0d), double.Max(dAxial, 0d)) + double.Min(double.Max(dRadial, dAxial), 0d);
        }

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) {
            Vector3D<double> delta = point - Base;
            double along = delta.Dot(Axis);
            Vector3D<double> radialVec = delta - along * Axis;
            double radial = radialVec.Norm;
            double dRadial = radial - Radius;
            double dAxial = double.Max(-along, along - Height);
            Vector3D<double> axialDir = along > Height / 2d ? Axis : -Axis;
            Vector3D<double> radialDir = radial > 0d ? radialVec / radial : default;
            return (dRadial > 0d, dAxial > 0d) switch {
                (true, true) => (dRadial * radialDir + dAxial * axialDir).Unit,
                (true, false) => radialDir,
                (false, true) => axialDir,
                (false, false) => dRadial >= dAxial ? radialDir : axialDir,
            };
        }

        public override Option<Bounds> BoundsAt(double level) {
            Vector3D<double> top = Base + Height * Axis;
            Vector3D<double> disk = new Vector3D<double>(
                double.Sqrt(double.Max(0d, 1d - Axis.X * Axis.X)),
                double.Sqrt(double.Max(0d, 1d - Axis.Y * Axis.Y)),
                double.Sqrt(double.Max(0d, 1d - Axis.Z * Axis.Z))) * Radius;
            return Geometry.Bounds.Validated(Base.Lower(top) - disk, Base.Upper(top) + disk).ToOption()
                .Bind(box => box.Inflated(double.Max(level, 0d)).ToOption());
        }

        [MethodShape]
        public static Fin<Cylinder> Validated(Vector3D<double> basePoint, Vector3D<double> axis, double height, double radius)
            => (guard<Error>(basePoint.IsFinite, () => new GeometryError.Range<Vector3D<double>>(basePoint)).ToFin(),
                guard<Error>(axis.IsFinite && axis.IsNonZero, () => new GeometryError.Degenerate<Vector3D<double>>(axis)).ToFin(),
                guard<Error>(height is > 0d and < double.PositiveInfinity, () => new GeometryError.Range<double>(height)).ToFin(),
                guard<Error>(radius is > 0d and < double.PositiveInfinity, () => new GeometryError.Range<double>(radius)).ToFin())
                .Apply((_, _, _, _) => new Cylinder(basePoint, axis.Unit, height, radius)).As();
    }

    public sealed record Torus : ScalarField {
        private Torus(Vector3D<double> center, Vector3D<double> axis, double major, double minor)
            => (Center, Axis, Major, Minor) = (center, axis, major, minor);

        public Vector3D<double> Center { get; }
        public Vector3D<double> Axis { get; }
        public double Major { get; }
        public double Minor { get; }
        internal override double Steepness => 1d;

        public override double Distance(Vector3D<double> point) {
            Vector3D<double> delta = point - Center;
            double axial = delta.Dot(Axis);
            double radial = (delta - axial * Axis).Norm;
            return double.Hypot(radial - Major, axial) - Minor;
        }

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) {
            Vector3D<double> delta = point - Center;
            double axial = delta.Dot(Axis);
            Vector3D<double> radialVec = delta - axial * Axis;
            double radial = radialVec.Norm;
            Vector3D<double> offset = (radial > 0d ? (radial - Major) / radial * radialVec : default) + axial * Axis;
            return offset.Norm is > 0d and < double.PositiveInfinity and var length ? offset / length : default;
        }

        public override Option<Bounds> BoundsAt(double level) {
            Vector3D<double> ring = new Vector3D<double>(
                double.Sqrt(double.Max(0d, 1d - Axis.X * Axis.X)),
                double.Sqrt(double.Max(0d, 1d - Axis.Y * Axis.Y)),
                double.Sqrt(double.Max(0d, 1d - Axis.Z * Axis.Z))) * Major;
            return Geometry.Bounds.Validated(Center - ring, Center + ring).ToOption()
                .Bind(box => box.Inflated(Minor + double.Max(level, 0d)).ToOption());
        }

        [MethodShape]
        public static Fin<Torus> Validated(Vector3D<double> center, Vector3D<double> axis, double major, double minor)
            => (guard<Error>(center.IsFinite, () => new GeometryError.Range<Vector3D<double>>(center)).ToFin(),
                guard<Error>(axis.IsFinite && axis.IsNonZero, () => new GeometryError.Degenerate<Vector3D<double>>(axis)).ToFin(),
                guard<Error>(major is > 0d and < double.PositiveInfinity, () => new GeometryError.Range<double>(major)).ToFin(),
                guard<Error>(minor is > 0d and < double.PositiveInfinity, () => new GeometryError.Range<double>(minor)).ToFin())
                .Apply((_, _, _, _) => new Torus(center, axis.Unit, major, minor)).As();
    }

    public sealed record Measured(Func<Vector3D<double>, double> Sample, Option<Bounds> Extent, double MinimumSlope = 0d) : ScalarField {
        public override double Distance(Vector3D<double> point) => Sample(point);
        internal override double Steepness => MinimumSlope is > 0d and < double.PositiveInfinity ? MinimumSlope : 0d;

        public override Option<Bounds> BoundsAt(double level) => level <= 0d ? Extent : Extent.Bind(extent => Steepness > 0d ? extent.Inflated(level / Steepness).ToOption() : None);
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

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) {
            (DScalar3<double> x, DScalar3<double> y, DScalar3<double> z) = DScalar3<double>.Variables(point.X, point.Y, point.Z);
            DScalar3<double> level = Field(new(x, y, z));
            Vector3D<double> gradient = new(level.G(0), level.G(1), level.G(2));
            return gradient.Norm is > 0d and < double.PositiveInfinity and var length ? gradient / length : gradient;
        }
    }

    public sealed record Uniform : ScalarField {
        private Uniform(double value) => Value = value;
        public double Value { get; }
        internal override double Lipschitz => 0d;
        public override double Distance(Vector3D<double> point) => Value;
        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) => default;

        [MethodShape]
        public static Fin<Uniform> Validated(double value) => guard<Error>(double.IsFinite(value), () => new GeometryError.Range<double>(value)).ToFin().Map(_ => new Uniform(value));
    }

    // --- [COMBINATORS]

    public sealed record Complement(ScalarField Field) : ScalarField {
        internal override double Lipschitz => Field.Lipschitz;
        public override double Distance(Vector3D<double> point) => -Field.Distance(point);
        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) => -Field.Gradient(point, step);
    }

    public sealed record Combined : ScalarField {
        private readonly Option<FieldTree> _tree;
        private readonly Seq<ScalarField> _scanned;

        public Combined(Seq<ScalarField> operands, Combination combination) {
            (Operands, Combination) = (operands.Strict(), combination);
            (_scanned, Seq<(ScalarField Field, Bounds Extent)> leaves) = combination == Combination.Union
                ? Operands.Fold((Scan: Seq<ScalarField>(), Leaves: Seq<(ScalarField, Bounds)>()), static (parts, field) =>
                    field.Bounds.Filter(_ => field.Steepness > 0d).Match(
                        Some: extent => (parts.Scan, parts.Leaves.Add((field, extent))),
                        None: () => (parts.Scan.Add(field), parts.Leaves)))
                : (Operands, Seq<(ScalarField, Bounds)>());
            _tree = leaves.IsEmpty ? None : Some(FieldTree.Build(leaves));
            Steepness = combination == Combination.Union
                ? _scanned.IsEmpty ? _tree.Match(Some: static tree => tree.Steepness, None: static () => 0d) : 0d
                : Operands.IsEmpty ? 0d : Operands.Map(static operand => operand.Steepness).Min(double.PositiveInfinity) / double.Sqrt(3d);
            Lipschitz = Operands.IsEmpty ? 0d : Operands.Map(static operand => operand.Lipschitz).Max(0d);
        }

        public Seq<ScalarField> Operands { get; }
        public Combination Combination { get; }
        internal override double Steepness { get; }
        internal override double Lipschitz { get; }

        public bool Equals([NotNullWhen(true)] Combined? other) => other is not null && Combination == other.Combination && Operands == other.Operands;

        public override int GetHashCode() => HashCode.Combine(Operands, Combination);

        public override Option<Bounds> BoundsAt(double level) => Combination.Bounded(Operands.Map(operand => operand.BoundsAt(level)));

        public override double Distance(Vector3D<double> point) {
            double met = _scanned.Fold(Combination.Identity, (held, operand) => Combination.Meet(held, operand.Distance(point)));
            return _tree.Match(Some: tree => tree.Nearest(point, met), None: () => met);
        }

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) {
            (double best, Option<ScalarField> winner) = _scanned.Fold((Distance: Combination.Identity, Field: Option<ScalarField>.None), (held, operand) => {
                double distance = operand.Distance(point);
                return Combination.Meet(held.Distance, distance) == distance && held.Distance != distance
                    ? (distance, Some(operand))
                    : held.Field.IsNone ? (distance, Some(operand)) : held;
            });
            Option<ScalarField> chosen = _tree.Match(
                Some: tree => tree.NearestField(point, best, winner).Field,
                None: () => winner);
            return chosen.Match(Some: field => field.Gradient(point, step), None: static () => default);
        }
    }

    public sealed record Difference(ScalarField Body, ScalarField Cutter) : ScalarField {
        internal override double Steepness => Body.Steepness;
        internal override double Lipschitz => double.Max(Body.Lipschitz, Cutter.Lipschitz);
        public override double Distance(Vector3D<double> point) => double.Max(Body.Distance(point), -Cutter.Distance(point));

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d)
            => Body.Distance(point) >= -Cutter.Distance(point) ? Body.Gradient(point, step) : -Cutter.Gradient(point, step);

        public override Option<Bounds> BoundsAt(double level) => Body.BoundsAt(level);
    }

    public sealed record Blend : ScalarField {
        private Blend(ScalarField a, ScalarField b, double radius, Combination combination) => (A, B, Radius, Combination) = (a, b, radius, combination);
        public ScalarField A { get; }
        public ScalarField B { get; }
        public double Radius { get; }
        public Combination Combination { get; }

        internal override double Steepness
            => Combination == Combination.Union
                ? double.Min(A.Steepness, B.Steepness)
                : double.Min(A.Steepness, B.Steepness) / double.Sqrt(3d);

        internal override double Lipschitz => double.Max(A.Lipschitz, B.Lipschitz);

        public override double Distance(Vector3D<double> point) {
            (double a, double b) = (A.Distance(point), B.Distance(point));
            double overlap = a == b ? Radius : double.Max(Radius - double.Abs(a - b), 0d);
            return Combination == Combination.Union
                ? double.FusedMultiplyAdd(overlap, -0.25d * (overlap / Radius), double.Min(a, b))
                : double.FusedMultiplyAdd(overlap, 0.25d * (overlap / Radius), double.Max(a, b));
        }

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) {
            (double a, double b) = (A.Distance(point), B.Distance(point));
            double weight = Combination == Combination.Union
                ? double.Clamp(0.5d + 0.5d * (b - a) / Radius, 0d, 1d)
                : double.Clamp(0.5d + 0.5d * (a - b) / Radius, 0d, 1d);
            return weight switch {
                1d => A.Gradient(point, step),
                0d => B.Gradient(point, step),
                _ => weight * A.Gradient(point, step) + (1d - weight) * B.Gradient(point, step),
            };
        }

        public override Option<Bounds> BoundsAt(double level)
            => Combination == Combination.Union
                ? Combination.Union.Bounded([A.BoundsAt(level + Radius / 4d), B.BoundsAt(level + Radius / 4d)])
                : Combination.Intersection.Bounded([A.BoundsAt(level), B.BoundsAt(level)]);

        [MethodShape]
        public static Fin<Blend> Validated(ScalarField a, ScalarField b, double radius, Option<Combination> combination = default)
            => guard<Error>(double.IsFinite(radius) && radius > 0d, () => new GeometryError.Range<double>(radius)).ToFin()
                .Map(_ => new Blend(a, b, radius, combination.IfNone(Combination.Union)));
    }

    public sealed record Offset(ScalarField Field, ScalarField Amount) : ScalarField {
        internal override double Steepness => Amount is Uniform ? Field.Steepness : 0d;
        internal override double Lipschitz => Field.Lipschitz + Amount.Lipschitz;
        public override double Distance(Vector3D<double> point) => Field.Distance(point) - Amount.Distance(point);
        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) => Field.Gradient(point, step) - Amount.Gradient(point, step);
        public override Option<Bounds> BoundsAt(double level) => Amount is Uniform amount ? Field.BoundsAt(level + amount.Value) : None;
    }

    public sealed record Shell(ScalarField Field, ScalarField Thickness) : ScalarField {
        internal override double Steepness => Thickness is Uniform { Value: >= 0d } ? Field.Steepness : 0d;
        internal override double Lipschitz => Field.Lipschitz + 0.5d * Thickness.Lipschitz;
        public override double Distance(Vector3D<double> point) => double.Abs(Field.Distance(point)) - Thickness.Distance(point) / 2d;

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d)
            => (Field.Distance(point) >= 0d ? Field.Gradient(point, step) : -Field.Gradient(point, step)) - 0.5d * Thickness.Gradient(point, step);

        public override Option<Bounds> BoundsAt(double level) => Thickness is Uniform thickness ? Field.BoundsAt(level + thickness.Value / 2d) : None;
    }

    public sealed record Moved : ScalarField {
        private readonly AffineMap _inverse;
        private readonly double _scale;

        private Moved(ScalarField field, AffineMap map, (double Minimum, double Mean, double Maximum) stretch)
            => (Field, Map, Steepness, Lipschitz, _scale, _inverse) = (
                field, map, field.Steepness * (stretch.Mean / stretch.Maximum),
                field.Lipschitz * (stretch.Mean / stretch.Minimum), stretch.Mean, map.Inverse());

        public ScalarField Field { get; }
        public AffineMap Map { get; }
        internal override double Steepness { get; }
        internal override double Lipschitz { get; }
        public override double Distance(Vector3D<double> point) => _scale * Field.Distance(_inverse.Apply(point));

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d)
            => _scale * Map.ApplyNormal(Field.Gradient(_inverse.Apply(point), step / _scale));

        public override Option<Bounds> BoundsAt(double level) => Field.BoundsAt(level / _scale).Bind(bounds => bounds.Transformed(Map).ToOption());

        public static Fin<Moved> Of(ScalarField field, AffineMap map, double tolerance)
            => map.Stretch(tolerance).ToFin(new GeometryError.Distortion(map, tolerance)).Map(stretch => new Moved(field, map, stretch));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file readonly record struct BvhNode(Vector3D<double> Min, Vector3D<double> Max, double Steepness, int Payload);

file closed record BuildTree(Bounds Extent, double Steepness, int NodeCount) {
    public sealed record Leaf(ScalarField Field, Bounds Extent) : BuildTree(Extent, Field.Steepness, 1);

    public sealed record Branch(BuildTree Left, BuildTree Right, Bounds Extent)
        : BuildTree(Extent, double.Min(Left.Steepness, Right.Steepness), 1 + Left.NodeCount + Right.NodeCount);
}

file sealed class FieldTree {
    private static readonly ImmutableArray<Func<Vector3D<double>, double>> s_axes = [static at => at.X, static at => at.Y, static at => at.Z];

    private readonly ImmutableArray<BvhNode> _nodes;
    private readonly ImmutableArray<ScalarField> _leaves;

    private FieldTree(ImmutableArray<BvhNode> nodes, ImmutableArray<ScalarField> leaves, double steepness)
        => (_nodes, _leaves, Steepness) = (nodes, leaves, steepness);

    internal double Steepness { get; }

    internal static FieldTree Build(Seq<(ScalarField Field, Bounds Extent)> items) {
        ImmutableArray<(ScalarField Field, Bounds Extent, Vector3D<double> Center)> prepared =
            [.. items.Map(static item => (item.Field, item.Extent, item.Extent.Center))];
        BuildTree root = Split(prepared);
        BvhNode[] nodes = new BvhNode[root.NodeCount];
        ScalarField[] leaves = new ScalarField[prepared.Length];
        _ = Write(root, nodes, leaves, 0, 0);
        return new(ImmutableCollectionsMarshal.AsImmutableArray(nodes), ImmutableCollectionsMarshal.AsImmutableArray(leaves), root.Steepness);
    }

    internal double Nearest(Vector3D<double> point, double held) {
        ReadOnlySpan<BvhNode> nodes = _nodes.AsSpan();
        return Floor(in nodes[0], point, held) >= held ? held : Traverse(nodes, _leaves.AsSpan(), 0, point, held);
    }

    internal (double Distance, Option<ScalarField> Field) NearestField(Vector3D<double> point, double held, Option<ScalarField> current) {
        ReadOnlySpan<BvhNode> nodes = _nodes.AsSpan();
        return Floor(in nodes[0], point, held) >= held ? (held, current) : TraverseField(nodes, _leaves.AsSpan(), 0, point, held, current);
    }

    private static double Floor(in BvhNode node, Vector3D<double> point, double held) {
        double dx = double.Max(0d, double.Max(node.Min.X - point.X, point.X - node.Max.X));
        double dy = double.Max(0d, double.Max(node.Min.Y - point.Y, point.Y - node.Max.Y));
        double dz = double.Max(0d, double.Max(node.Min.Z - point.Z, point.Z - node.Max.Z));
        double peak = double.Max(dx, double.Max(dy, dz));
        return peak switch {
            0d => double.NegativeInfinity,
            _ when node.Steepness * peak >= held => double.PositiveInfinity,
            >= 1e-150d and <= 1e150d => node.Steepness * double.Sqrt(dx * dx + dy * dy + dz * dz),
            > 0d and < double.PositiveInfinity => node.Steepness * (peak * (new Vector3D<double>(dx, dy, dz) / peak).Length()),
            _ => double.PositiveInfinity,
        };
    }

    private static double Traverse(ReadOnlySpan<BvhNode> nodes, ReadOnlySpan<ScalarField> leaves, int index, Vector3D<double> point, double held) {
        BvhNode node = nodes[index];
        switch (node.Payload) {
            case >= 0 and var leaf:
                return double.Min(held, leaves[leaf].Distance(point));
            case var encoded:
                int left = index + 1;
                int right = ~encoded;
                double leftFloor = Floor(in nodes[left], point, held);
                double rightFloor = Floor(in nodes[right], point, held);
                (int near, double nearFloor, int far, double farFloor) = leftFloor <= rightFloor
                    ? (left, leftFloor, right, rightFloor)
                    : (right, rightFloor, left, leftFloor);
                double afterNear = nearFloor >= held ? held : Traverse(nodes, leaves, near, point, held);
                return farFloor >= afterNear ? afterNear : Traverse(nodes, leaves, far, point, afterNear);
        }
    }

    private static (double Distance, Option<ScalarField> Field) TraverseField(
        ReadOnlySpan<BvhNode> nodes, ReadOnlySpan<ScalarField> leaves, int index, Vector3D<double> point, double held, Option<ScalarField> current) {
        BvhNode node = nodes[index];
        switch (node.Payload) {
            case >= 0 and var leaf:
                ScalarField field = leaves[leaf];
                double distance = field.Distance(point);
                return distance < held ? (distance, Some(field)) : (held, current);
            case var encoded:
                int left = index + 1;
                int right = ~encoded;
                double leftFloor = Floor(in nodes[left], point, held);
                double rightFloor = Floor(in nodes[right], point, held);
                (int near, double nearFloor, int far, double farFloor) = leftFloor <= rightFloor
                    ? (left, leftFloor, right, rightFloor)
                    : (right, rightFloor, left, leftFloor);
                (double afterNear, Option<ScalarField> nearField) = nearFloor >= held ? (held, current) : TraverseField(nodes, leaves, near, point, held, current);
                return farFloor >= afterNear ? (afterNear, nearField) : TraverseField(nodes, leaves, far, point, afterNear, nearField);
        }
    }

    private static BuildTree Split(ImmutableArray<(ScalarField Field, Bounds Extent, Vector3D<double> Center)> parts)
        => parts switch {
            [var only] => new BuildTree.Leaf(only.Field, only.Extent),
            _ => parts.Select(static part => part.Extent).Aggregate(static (held, next) => held.Union(next)) switch {
                var extent when parts.Length <= 8 || !double.IsFinite(extent.SurfaceArea) => MedianSplit(parts, extent),
                var extent => SahSplit(parts, extent),
            },
        };

    private static BuildTree MedianSplit(ImmutableArray<(ScalarField Field, Bounds Extent, Vector3D<double> Center)> parts, Bounds extent) {
        Vector3D<double> half = extent.HalfSize;
        Func<Vector3D<double>, double> axis = s_axes.Select(along => (Along: along, Length: along(half))).MaxBy(static row => row.Length).Along;
        ImmutableArray<(ScalarField Field, Bounds Extent, Vector3D<double> Center)> sorted = parts.Sort((left, right) => axis(left.Center).CompareTo(axis(right.Center)));
        int middle = sorted.Length / 2;
        return new BuildTree.Branch(Split(sorted[..middle]), Split(sorted[middle..]), extent);
    }

    private static BuildTree SahSplit(ImmutableArray<(ScalarField Field, Bounds Extent, Vector3D<double> Center)> parts, Bounds extent) {
        (ImmutableArray<(ScalarField Field, Bounds Extent, Vector3D<double> Center)> Sorted, int Index, double Cost) best = s_axes
            .Select(axis => {
                ImmutableArray<(ScalarField Field, Bounds Extent, Vector3D<double> Center)> sorted = parts.Sort((left, right) => axis(left.Center).CompareTo(axis(right.Center)));
                Seq<Bounds> leftBoxes = toSeq(sorted.Take(sorted.Length - 1)).Tail
                    .Scan(sorted[0].Extent, static (box, item) => box.Union(item.Extent)).Strict();
                Seq<Bounds> rightBoxes = toSeq(sorted.Skip(1).Reverse()).Tail
                    .Scan(sorted[^1].Extent, static (box, item) => box.Union(item.Extent)).Rev().Strict();
                (int Index, double Cost) cut = Enumerable.Range(1, sorted.Length - 1)
                    .Select(index => (Index: index, Cost: index * leftBoxes[index - 1].SurfaceArea + (sorted.Length - index) * rightBoxes[index - 1].SurfaceArea))
                    .MinBy(static row => row.Cost);
                return (Sorted: sorted, cut.Index, cut.Cost);
            })
            .MinBy(static candidate => candidate.Cost);
        int middle = best.Index is > 0 && best.Index < parts.Length ? best.Index : parts.Length / 2;
        return new BuildTree.Branch(Split(best.Sorted[..middle]), Split(best.Sorted[middle..]), extent);
    }

    private static (int NextNode, int NextLeaf) Write(BuildTree tree, Span<BvhNode> nodes, Span<ScalarField> leaves, int nodeIndex, int leafIndex) {
        switch (tree) {
            case BuildTree.Leaf leaf:
                leaves[leafIndex] = leaf.Field;
                nodes[nodeIndex] = new(leaf.Extent.Min, leaf.Extent.Max, leaf.Steepness, leafIndex);
                return (nodeIndex + 1, leafIndex + 1);
            case BuildTree.Branch branch:
                (int rightIndex, int midLeaf) = Write(branch.Left, nodes, leaves, nodeIndex + 1, leafIndex);
                nodes[nodeIndex] = new(branch.Extent.Min, branch.Extent.Max, branch.Steepness, ~rightIndex);
                return Write(branch.Right, nodes, leaves, rightIndex, midLeaf);
        }
    }
}
