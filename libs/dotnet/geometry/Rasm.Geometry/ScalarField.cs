using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Geometry.Curves;

namespace Rasm.Geometry;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class Combination {
    public static readonly Combination Union = new(1d, static operands =>
        from found in operands.Traverse(static bounds => bounds).As()
        from head in found.Head
        select found.Tail.Fold(head, static (held, next) => held.Union(next)));
    public static readonly Combination Intersection = new(-1d, static operands => {
        Seq<Bounds> found = operands.Somes();
        return from head in found.Head
               let extent = found.Tail.Fold((Low: head.Min, High: head.Max), static (held, next) => (held.Low.Upper(next.Min), held.High.Lower(next.Max)))
               let middle = extent.Low / 2d + extent.High / 2d
               from clamped in Bounds.Validated(extent.Low.Lower(middle), extent.High.Upper(middle)).ToOption()
               select clamped;
    });

    internal double Sign { get; }

    [UseDelegateFromConstructor]
    internal partial Option<Bounds> Bounded(Seq<Option<Bounds>> operands);
}

public closed record ScalarField {

    // --- [PRIMITIVES]

    public sealed record Function(Func<Vector3D<double>, double> Measure, Option<Bounds> Extent, double MinimumSlope = 0d) : ScalarField {
        internal override double Steepness => MinimumSlope is > 0d and < double.PositiveInfinity ? MinimumSlope : 0d;

        public override double Distance(Vector3D<double> point) => Measure(point);

        public override Option<Bounds> BoundsAt(double level = 0d)
            => level <= 0d ? Extent : Extent.Bind(extent => Steepness > 0d ? extent.Inflated(level / Steepness).ToOption() : None);
    }

    public sealed record Implicit(Func<Vector3D<DScalar3<double>>, DScalar3<double>> Formula) : ScalarField {
        public override double Distance(Vector3D<double> point) => Evaluate(point) switch {
            (0d, _) => 0d,
            (var value, var gradient) => gradient.Norm is 0d ? value : value / gradient.Norm,
        };

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d)
            => Evaluate(point).Gradient is var gradient && gradient.IsFinite && gradient.IsNonZero ? gradient.Unit : gradient;

        private (double Value, Vector3D<double> Gradient) Evaluate(Vector3D<double> point) {
            (DScalar3<double> x, DScalar3<double> y, DScalar3<double> z) = DScalar3<double>.Variables(point.X, point.Y, point.Z);
            DScalar3<double> level = Formula(new(x, y, z));
            return (level.Value, new(level.G(0), level.G(1), level.G(2)));
        }
    }

    public sealed record Constant : ScalarField {
        public double Value { get; }

        private Constant(double value) => Value = value;

        internal override double Lipschitz => 0d;

        public override double Distance(Vector3D<double> point) => Value;

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) => default;

        [MethodShape]
        public static Fin<Constant> Validated(double value) => Fault.Unless(double.IsFinite(value), GeometryReason.OutOfRange, value).Map(_ => new Constant(value));
    }

    public sealed record HalfSpace : ScalarField {
        public Vector3D<double> Origin { get; }

        public new Vector3D<double> Normal { get; }

        private HalfSpace(Vector3D<double> origin, Vector3D<double> normal) => (Origin, Normal) = (origin, normal);

        public override double Distance(Vector3D<double> point) => (point / 2d - Origin / 2d).Dot(Normal) * 2d;

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) => Normal;

        [MethodShape]
        public static Fin<HalfSpace> Validated(Vector3D<double> origin, Vector3D<double> normal)
            => (Fault.Unless(origin.IsFinite, GeometryReason.OutOfRange, origin), Fault.Unless(normal.IsFinite && normal.IsNonZero, GeometryReason.Degenerate, normal))
                .Apply((_, _) => new HalfSpace(origin, normal.Unit)).As();
    }

    public sealed record Sphere : ScalarField {
        public Vector3D<double> Center { get; }

        public double Radius { get; }

        private Sphere(Vector3D<double> center, double radius) => (Center, Radius) = (center, radius);

        internal override double Steepness => 1d;

        public override double Distance(Vector3D<double> point) => (point - Center).Norm - Radius;

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) => (point - Center).Direction;

        public override Option<Bounds> BoundsAt(double level = 0d) => Bounds.Of(Center, Center).Inflated(Radius + double.Max(level, 0d)).ToOption();

        [MethodShape]
        public static Fin<Sphere> Validated(Vector3D<double> center, double radius)
            => (Fault.Unless(center.IsFinite, GeometryReason.OutOfRange, center), Positive(radius)).Apply((_, _) => new Sphere(center, radius)).As();
    }

    public sealed record Box(Bounds Extent) : ScalarField {
        internal override double Steepness => 1d;

        public override double Distance(Vector3D<double> point) => Extent.SignedDistance(point);

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) {
            static double AxisSign(double coord, double max, double outside)
                => outside > 0d ? coord > max ? outside : -outside : 0d;

            Vector3D<double> reach = Extent.Reach(point);
            Vector3D<double> outside = reach.Upper(default);
            Vector3D<double> exterior = new(
                AxisSign(point.X, Extent.Max.X, outside.X),
                AxisSign(point.Y, Extent.Max.Y, outside.Y),
                AxisSign(point.Z, Extent.Max.Z, outside.Z));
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

        public override Option<Bounds> BoundsAt(double level = 0d) => Extent.Inflated(double.Max(level, 0d)).ToOption();
    }

    public sealed record Capsule : ScalarField {
        private readonly Vector3D<double> _segment;
        private readonly double _lengthSquared;

        public Vector3D<double> Start { get; }

        public Vector3D<double> End { get; }

        public double Radius { get; }

        private Capsule(Vector3D<double> start, Vector3D<double> end, double radius) {
            (Start, End, Radius) = (start, end, radius);
            _segment = end - start;
            _lengthSquared = _segment.Dot(in _segment);
        }

        internal override double Steepness => 1d;

        public override double Distance(Vector3D<double> point) => OffsetFromAxis(point).Norm - Radius;

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) => OffsetFromAxis(point).Direction;

        private Vector3D<double> OffsetFromAxis(Vector3D<double> point)
            => _lengthSquared is > 0d and < double.PositiveInfinity
                ? point - (Start + double.Clamp((point - Start).Dot(in _segment) / _lengthSquared, 0d, 1d) * _segment)
                : point - Start;

        public override Option<Bounds> BoundsAt(double level = 0d) => Bounds.Of(Start.Lower(End), Start.Upper(End)).Inflated(Radius + double.Max(level, 0d)).ToOption();

        [MethodShape]
        public static Fin<Capsule> Validated(Vector3D<double> start, Vector3D<double> end, double radius)
            => (Fault.Unless(start.IsFinite && end.IsFinite, GeometryReason.OutOfRange, (start, end)), Positive(radius)).Apply((_, _) => new Capsule(start, end, radius)).As();
    }

    public sealed record Cylinder : ScalarField {
        public Vector3D<double> Base { get; }

        public Vector3D<double> Axis { get; }

        public double Height { get; }

        public double Radius { get; }

        private Cylinder(Vector3D<double> basePoint, Vector3D<double> axis, double height, double radius)
            => (Base, Axis, Height, Radius) = (basePoint, axis, height, radius);

        internal override double Steepness => 1d;

        public override double Distance(Vector3D<double> point) {
            (_, double radial, double axial, _) = SectionAt(point - Base);
            return double.Hypot(double.Max(radial, 0d), double.Max(axial, 0d)) + double.Min(double.Max(radial, axial), 0d);
        }

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) {
            (Vector3D<double> offset, double radial, double axial, Vector3D<double> normal) = SectionAt(point - Base);
            Vector3D<double> radialDirection = offset.IsNonZero ? offset.Unit : default;
            return (radial > 0d && axial > 0d, radial >= axial) switch {
                (true, _) => (radial * radialDirection + axial * normal).Unit,
                (false, true) => radialDirection,
                (false, false) => normal,
            };
        }

        private (Vector3D<double> Offset, double Radial, double Axial, Vector3D<double> Normal) SectionAt(Vector3D<double> delta) {
            (Vector3D<double> radial, double axial) = AxialOffset(delta, Axis);
            return (radial, radial.Norm - Radius, double.Max(-axial, axial - Height), axial > Height / 2d ? Axis : -Axis);
        }

        public override Option<Bounds> BoundsAt(double level = 0d) => SweepBounds(Base, Base + Height * Axis, Axis, Radius, double.Max(level, 0d));

        [MethodShape]
        public static Fin<Cylinder> Validated(Vector3D<double> basePoint, Vector3D<double> axis, double height, double radius)
            => OnAxis(basePoint, axis, height, radius, unit => new Cylinder(basePoint, unit, height, radius));
    }

    public sealed record Torus : ScalarField {
        public Vector3D<double> Center { get; }

        public Vector3D<double> Axis { get; }

        public double Major { get; }

        public double Minor { get; }

        private Torus(Vector3D<double> center, Vector3D<double> axis, double major, double minor)
            => (Center, Axis, Major, Minor) = (center, axis, major, minor);

        internal override double Steepness => 1d;

        public override double Distance(Vector3D<double> point) {
            (Vector3D<double> radial, double axial) = AxialOffset(point - Center, Axis);
            return double.Hypot(radial.Norm - Major, axial) - Minor;
        }

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) {
            (Vector3D<double> radial, double axial) = AxialOffset(point - Center, Axis);
            return ((radial.IsNonZero ? (radial.Norm - Major) * radial.Unit : default) + axial * Axis).Direction;
        }

        public override Option<Bounds> BoundsAt(double level = 0d) => SweepBounds(Center, Center, Axis, Major, Minor + double.Max(level, 0d));

        [MethodShape]
        public static Fin<Torus> Validated(Vector3D<double> center, Vector3D<double> axis, double major, double minor)
            => OnAxis(center, axis, major, minor, unit => new Torus(center, unit, major, minor));
    }

    private static Fin<Unit> Positive(double value) => Fault.Unless(value is > 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, value);

    private static Fin<TField> OnAxis<TField>(Vector3D<double> origin, Vector3D<double> axis, double first, double second, Func<Vector3D<double>, TField> field)
        => (Fault.Unless(origin.IsFinite, GeometryReason.OutOfRange, origin), Fault.Unless(axis.IsFinite && axis.IsNonZero, GeometryReason.Degenerate, axis), Positive(first), Positive(second))
            .Apply((_, _, _, _) => field(axis.Unit)).As();

    private static (Vector3D<double> Radial, double Axial) AxialOffset(Vector3D<double> delta, Vector3D<double> axis) {
        double along = delta.Dot(in axis);
        return (delta - along * axis, along);
    }

    private static Option<Bounds> SweepBounds(Vector3D<double> start, Vector3D<double> end, Vector3D<double> axis, double radius, double expansion) {
        static double Reach(double component) => double.Sqrt(double.Max(0d, double.FusedMultiplyAdd(-component, component, 1d)));
        Vector3D<double> disk = radius * new Vector3D<double>(Reach(axis.X), Reach(axis.Y), Reach(axis.Z));
        return Bounds.Validated(start.Lower(end) - disk, start.Upper(end) + disk).Bind(box => box.Inflated(expansion)).ToOption();
    }

    // --- [COMPOSITION]

    public sealed record Complement(ScalarField Field) : ScalarField {
        internal override double Lipschitz => Field.Lipschitz;

        public override double Distance(Vector3D<double> point) => -Field.Distance(point);

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) => -Field.Gradient(point, step);
    }

    public sealed record Combined : ScalarField {
        private readonly FieldTree? _tree;
        private readonly ScalarField[] _scanned;

        public Seq<ScalarField> Operands { get; }

        public Combination Combination { get; }

        public double Blend { get; }

        internal override double Steepness { get; }

        internal override double Lipschitz { get; }

        private Combined(Seq<ScalarField> operands, Combination combination, double blend) {
            (Operands, Combination, Blend) = (operands, combination, blend);
            bool united = combination == Combination.Union;
            Seq<(ScalarField Field, Bounds Extent)> bounded = operands.Choose(static field => field.BoundsAt().Map(extent => (field, extent))).Strict();
            Seq<(ScalarField Field, Bounds Extent)> leaves = united ? bounded.Filter(static row => row.Field.Steepness > 0d).Strict() : [];
            _tree = leaves.IsEmpty ? null : new FieldTree([.. leaves]);
            _scanned = [.. united ? operands.Filter(static field => field.Steepness <= 0d || field.BoundsAt().IsNone) : operands];
            Steepness = united && bounded.Count < operands.Count ? 0d
                : bounded.Map(static row => row.Field.Steepness).Fold(bounded.IsEmpty ? 0d : double.PositiveInfinity, double.Min) / (united || bounded.Count < 2 ? 1d : double.Sqrt(3d));
            Lipschitz = operands.Map(static operand => operand.Lipschitz).Max(0d);
        }

        [MethodShape]
        public static Fin<Combined> Validated(Seq<ScalarField> operands, Combination combination, double blend = 0d)
            => Fault.Unless(blend is >= 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, blend).Map(_ => new Combined(operands.Strict(), combination, blend));

        public bool Equals([NotNullWhen(true)] Combined? other)
            => other is not null && Combination == other.Combination && Blend == other.Blend && Operands == other.Operands;

        public override int GetHashCode() => HashCode.Combine(Operands, Combination, Blend);

        public override Option<Bounds> BoundsAt(double level = 0d) {
            double reach = Combination == Combination.Union ? level + Blend / 4d : level;
            return Combination.Bounded(Operands.Map(operand => operand.BoundsAt(reach)));
        }

        public override double Distance(Vector3D<double> point) {
            Nearest found = Measured(point);
            double overlap = Overlap(found);
            return Combination.Sign * (overlap > 0d ? double.FusedMultiplyAdd(-0.25d * overlap, overlap / Blend, found.First) : found.First);
        }

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) {
            Nearest found = Measured(point);
            double share = Overlap(found) is > 0d and var overlap ? overlap / (2d * Blend) : 0d;
            Vector3D<double> near = found.Near?.Gradient(point, step) ?? default;
            return share > 0d && found.Next is { } next ? (1d - share) * near + share * next.Gradient(point, step) : near;
        }

        private double Overlap(Nearest found) => Blend > 0d ? found.First == found.Second ? Blend : double.Max(Blend - (found.Second - found.First), 0d) : 0d;

        private Nearest Measured(Vector3D<double> point) {
            Nearest found = new(double.PositiveInfinity, double.PositiveInfinity, null, null);
            foreach (ScalarField field in _scanned)
                found = found.Offered(Combination.Sign * field.Distance(point), field);
            return _tree is null ? found : _tree.Search(point, found, Blend);
        }
    }

    public sealed record Offset(ScalarField Field, ScalarField Amount) : ScalarField {
        internal override double Steepness => Amount is Constant ? Field.Steepness : 0d;

        internal override double Lipschitz => Field.Lipschitz + Amount.Lipschitz;

        public override double Distance(Vector3D<double> point) => Field.Distance(point) - Amount.Distance(point);

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) => Field.Gradient(point, step) - Amount.Gradient(point, step);

        public override Option<Bounds> BoundsAt(double level = 0d) => Amount is Constant amount ? Field.BoundsAt(level + amount.Value) : None;
    }

    public sealed record Shell(ScalarField Field, ScalarField Thickness) : ScalarField {
        internal override double Steepness => Thickness is Constant { Value: >= 0d } ? Field.Steepness : 0d;

        internal override double Lipschitz => Field.Lipschitz + 0.5d * Thickness.Lipschitz;

        public override double Distance(Vector3D<double> point) => double.Abs(Field.Distance(point)) - Thickness.Distance(point) / 2d;

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d)
            => (Field.Distance(point) >= 0d ? Field.Gradient(point, step) : -Field.Gradient(point, step)) - 0.5d * Thickness.Gradient(point, step);

        public override Option<Bounds> BoundsAt(double level = 0d) => Thickness is Constant thickness ? Field.BoundsAt(level + thickness.Value / 2d) : None;
    }

    public sealed record Transformed : ScalarField {
        private readonly AffineMap _inverse;
        private readonly double _scale;

        public ScalarField Field { get; }

        public AffineMap Map { get; }

        internal override double Steepness { get; }

        internal override double Lipschitz { get; }

        private Transformed(ScalarField field, AffineMap map, (double Minimum, double Mean, double Maximum) stretch)
            => (Field, Map, Steepness, Lipschitz, _scale, _inverse) = (
                field, map, field.Steepness * (stretch.Mean / stretch.Maximum),
                field.Lipschitz * (stretch.Mean / stretch.Minimum), stretch.Mean, map.Inverse());

        [MethodShape]
        public static Fin<Transformed> Validated(ScalarField field, AffineMap map, double tolerance)
            => map.Stretch(tolerance).ToFin(Fault.Of(GeometryReason.Distorted, map)).Map(stretch => new Transformed(field, map, stretch));

        public override double Distance(Vector3D<double> point) => _scale * Field.Distance(_inverse.Apply(point));

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d)
            => _scale * Map.ApplyNormal(Field.Gradient(_inverse.Apply(point), step / _scale));

        public override Option<Bounds> BoundsAt(double level = 0d) => Field.BoundsAt(level / _scale).Bind(bounds => bounds.Transformed(Map).ToOption());
    }

    public sealed record Repeated : ScalarField {
        public ScalarField Field { get; }

        public Vector3D<double> Spacing { get; }

        private Repeated(ScalarField field, Vector3D<double> spacing) => (Field, Spacing) = (field, spacing);

        internal override double Lipschitz => Field.Lipschitz;

        [MethodShape]
        public static Fin<Repeated> Validated(ScalarField field, Vector3D<double> spacing)
            => from positive in Fault.Unless(spacing.IsFinite && spacing.IsNonZero && double.Min(spacing.X, double.Min(spacing.Y, spacing.Z)) >= 0d, GeometryReason.OutOfRange, spacing)
               from extent in field.BoundsAt().ToFin(Fault.Of(GeometryReason.Shape, field))
               from held in Fault.Unless(Fits(extent.Min.X, extent.Max.X, spacing.X) && Fits(extent.Min.Y, extent.Max.Y, spacing.Y) && Fits(extent.Min.Z, extent.Max.Z, spacing.Z),
                   GeometryReason.OutOfRange, (extent, spacing))
               select new Repeated(field, spacing);

        private static bool Fits(double low, double high, double spacing) => spacing is 0d || (low >= -spacing / 2d && high <= spacing / 2d);

        public override double Distance(Vector3D<double> point) => Nearby(point).Distance;

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) => Field.Gradient(Nearby(point).At, step);

        private (double Distance, Vector3D<double> At) Nearby(Vector3D<double> point) {
            Vector3D<double> local = new(Wrapped(point.X, Spacing.X), Wrapped(point.Y, Spacing.Y), Wrapped(point.Z, Spacing.Z));
            Vector3D<double> beside = new(double.CopySign(Spacing.X, local.X), double.CopySign(Spacing.Y, local.Y), double.CopySign(Spacing.Z, local.Z));
            (double Distance, Vector3D<double> At) best = (double.PositiveInfinity, local);
            for (int corner = 0; corner < 8; corner++) {
                (bool x, bool y, bool z) = ((corner & 1) is not 0, (corner & 2) is not 0, (corner & 4) is not 0);
                if ((x && Spacing.X is 0d) || (y && Spacing.Y is 0d) || (z && Spacing.Z is 0d))
                    continue;
                Vector3D<double> at = local - new Vector3D<double>(x ? beside.X : 0d, y ? beside.Y : 0d, z ? beside.Z : 0d);
                double distance = Field.Distance(at);
                best = distance >= best.Distance ? best : (distance, at);
            }

            return best;

            static double Wrapped(double value, double spacing) => spacing > 0d ? double.Ieee754Remainder(value, spacing) : value;
        }
    }

    public static Fin<Combined> Along(ParametricCurve path, double radius, double chordTolerance)
        => from samples in path.Sample(chordTolerance)
           from links in samples.Zip(samples.Tail).Filter(static link => (link.Second.Position - link.First.Position).IsNonZero)
               .Traverse(link => Capsule.Validated(link.First.Position, link.Second.Position, radius).Map<ScalarField>(static capsule => capsule)).As()
           from tube in Combined.Validated(links, Combination.Union)
           select tube;

    // --- [SAMPLING]

    internal virtual double Steepness => 0d;

    internal virtual double Lipschitz => 1d;

    public abstract double Distance(Vector3D<double> point);

    public virtual Option<Bounds> BoundsAt(double level = 0d) => None;

    public virtual Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) {
        double extent = point.Extent;
        double stride = extent is > 0d and < double.PositiveInfinity && step is not 0d
            ? double.CopySign(double.Max(double.Abs(step), double.ScaleB(1d, double.ILogB(extent) - 52)), step)
            : step;
        Vector3D<double> k0 = new(1d, -1d, -1d);
        Vector3D<double> k1 = new(-1d, -1d, 1d);
        Vector3D<double> k2 = new(-1d, 1d, -1d);
        Vector3D<double> k3 = new(1d, 1d, 1d);
        return (k0 * Distance(point + stride * k0) + k1 * Distance(point + stride * k1)
            + k2 * Distance(point + stride * k2) + k3 * Distance(point + stride * k3)) / (4d * stride);
    }

    public Option<Vector3D<double>> Normal(Vector3D<double> point, double step = 1e-6d)
        => Gradient(point, step) is var gradient && gradient.Norm is > 0d and < double.PositiveInfinity and var length
            ? Some(gradient / length)
            : None;

    public Fin<Unit> Sample(ReadOnlyMemory<Vector3D<double>> points, Memory<double> distances, int bands = 1)
        => Vectors.Fill(points, distances, bands, (at, into) => {
            for (int index = 0; index < at.Length; index++)
                into[index] = Distance(at[index]);
        });

    // --- [PROJECTION]

    public Fin<Option<(double Distance, Vector3D<double> Point, Vector3D<double> Normal)>> Trace(
        Vector3D<double> origin, Vector3D<double> direction, ParameterSpan range,
        double tolerance = 1e-6d, int maxSteps = 256, double stepFactor = 1d, double gradientStep = 1e-6d)
        => (Fault.Unless(origin.IsFinite, GeometryReason.OutOfRange, origin),
            Fault.Unless(direction.IsFinite && direction.IsNonZero, GeometryReason.Degenerate, direction),
            Fault.Unless(stepFactor is > 0d and <= 1d, GeometryReason.OutOfRange, stepFactor),
            Refinement(tolerance, maxSteps, gradientStep))
            .Apply((_, _, _, _) => {
                Vector3D<double> heading = direction.Unit;
                double scale = stepFactor / double.Max(1d, Lipschitz);
                return from window in BoundsAt().Match(
                           Some: box => box.Slab(origin, heading, range),
                           None: () => Some((Enter: range.Start, Exit: range.End)))
                       from distance in Range(0, maxSteps).FoldWhile((At: Some(window.Enter), Hit: false),
                           (state, _) => state.At.Match(
                               Some: at => Distance(origin + at * heading) switch {
                                   var d when double.Abs(d) <= tolerance => (Some(at), true),
                                   var d when double.IsFinite(d) && at < window.Exit =>
                                       (Some(double.Min(window.Exit, at + double.Max(double.Abs(d) * scale, tolerance / 2d))), false),
                                   _ => (None, false),
                               },
                               None: static () => (None, false)),
                           static pair => pair.State.At.IsSome && !pair.State.Hit) is { Hit: true } found ? found.At : None
                       let point = origin + distance * heading
                       select (distance, point, Normal(point, gradientStep).IfNone(-heading));
            }).As();

    public Fin<Vector3D<double>> Project(Vector3D<double> point, double tolerance = 1e-9d, int maxSteps = 32, double gradientStep = 1e-6d)
        => (Fault.Unless(point.IsFinite, GeometryReason.OutOfRange, point), Refinement(tolerance, maxSteps, gradientStep))
            .Apply((_, _) => Range(0, maxSteps).FoldWhile((At: point, Done: false), (state, _) =>
                Distance(state.At) is var d && double.IsFinite(d) && double.Abs(d) > tolerance
                    && Gradient(state.At, gradientStep) is var g && g.Dot(in g) is > 0d and < double.PositiveInfinity and var squared
                        ? (state.At - d / squared * g, false)
                        : (state.At, true), static pair => !pair.State.Done).At).As()
            .Bind(static settled => Fault.Ensure(settled, static at => at.IsFinite, GeometryReason.OutOfRange));

    private static Fin<Unit> Refinement(double tolerance, int steps, double stride)
        => (Positive(tolerance), Fault.Unless(steps >= 1, GeometryReason.Count, steps), Positive(stride)).Apply(static (_, _, _) => unit).As();
}

internal readonly record struct Nearest(double First, double Second, ScalarField? Near, ScalarField? Next) {
    public Nearest Offered(double value, ScalarField field)
        => double.IsNaN(First) ? this
            : !(value >= First) ? new(value, First, field, Near)
            : value < Second ? this with { Second = value, Next = field }
            : this;
}

internal sealed class FieldTree {
    private readonly record struct Node(Vector3D<double> Min, Vector3D<double> Max, double Steepness, ScalarField? Field, int Right);

    private static readonly ImmutableArray<Func<Vector3D<double>, double>> s_axes = [static at => at.X, static at => at.Y, static at => at.Z];

    private readonly Node[] _nodes;

    public FieldTree((ScalarField Field, Bounds Extent)[] leaves) {
        List<Node> nodes = new(2 * leaves.Length);
        Grow(leaves, nodes);
        _nodes = [.. nodes];
    }

    public Nearest Search(Vector3D<double> point, Nearest held, double blend)
        => Floor(_nodes[0], point, Limit(held, blend)) >= Limit(held, blend) ? held : Visit(0, point, held, blend);

    private static double Limit(Nearest held, double blend) => double.Min(held.Second, held.First + blend);

    private Nearest Visit(int index, Vector3D<double> point, Nearest held, double blend) {
        ref readonly Node node = ref _nodes[index];
        if (node.Field is { } field)
            return held.Offered(field.Distance(point), field);
        double limit = Limit(held, blend);
        (double left, double right) = (Floor(_nodes[index + 1], point, limit), Floor(_nodes[node.Right], point, limit));
        (int near, double nearFloor, int far, double farFloor) = left <= right ? (index + 1, left, node.Right, right) : (node.Right, right, index + 1, left);
        Nearest closer = nearFloor >= limit ? held : Visit(near, point, held, blend);
        return farFloor >= Limit(closer, blend) ? closer : Visit(far, point, closer, blend);
    }

    private static double Floor(in Node node, Vector3D<double> point, double limit) {
        Vector3D<double> reach = (node.Min - point).Upper(point - node.Max).Upper(default);
        double peak = reach.Extent;
        return peak switch {
            0d => double.NegativeInfinity,
            _ when node.Steepness * peak >= limit => double.PositiveInfinity,
            > 0d and < double.PositiveInfinity => node.Steepness * reach.Norm,
            _ => double.PositiveInfinity,
        };
    }

    private static void Grow(Span<(ScalarField Field, Bounds Extent)> leaves, List<Node> nodes) {
        (Vector3D<double> low, Vector3D<double> high) = (leaves[0].Extent.Min, leaves[0].Extent.Max);
        (Vector3D<double> least, Vector3D<double> most, double steepness) = (leaves[0].Extent.Center, leaves[0].Extent.Center, leaves[0].Field.Steepness);
        foreach ((ScalarField field, Bounds extent) in leaves[1..]) {
            (low, high) = (low.Lower(extent.Min), high.Upper(extent.Max));
            (least, most, steepness) = (least.Lower(extent.Center), most.Upper(extent.Center), double.Min(steepness, field.Steepness));
        }

        if (leaves.Length is 1) {
            nodes.Add(new(low, high, steepness, leaves[0].Field, 0));
            return;
        }

        Vector3D<double> spread = most / 2d - least / 2d;
        Func<Vector3D<double>, double> axis = s_axes.Select(along => (Along: along, Length: along(spread))).MaxBy(static row => row.Length).Along;
        leaves.Sort((left, right) => axis(left.Extent.Center).CompareTo(axis(right.Extent.Center)));
        int split = Divided(leaves);
        int index = nodes.Count;
        nodes.Add(default);
        Grow(leaves[..split], nodes);
        nodes[index] = new(low, high, steepness, null, nodes.Count);
        Grow(leaves[split..], nodes);
    }

    private static int Divided(ReadOnlySpan<(ScalarField Field, Bounds Extent)> leaves) {
        using SpanOwner<double> after = SpanOwner<double>.Allocate(leaves.Length);
        (Vector3D<double> low, Vector3D<double> high) = (leaves[^1].Extent.Min, leaves[^1].Extent.Max);
        for (int index = leaves.Length - 1; index > 0; index--) {
            (low, high) = (low.Lower(leaves[index].Extent.Min), high.Upper(leaves[index].Extent.Max));
            after.Span[index] = (leaves.Length - index) * Bounds.Of(low, high).SurfaceArea;
        }

        (int middle, double cost, int split) = (leaves.Length / 2, double.PositiveInfinity, leaves.Length / 2);
        (low, high) = (leaves[0].Extent.Min, leaves[0].Extent.Max);
        for (int index = 1; index < leaves.Length; index++) {
            double total = index * Bounds.Of(low, high).SurfaceArea + after.Span[index];
            (cost, split) = total < cost || (total == cost && int.Abs(index - middle) < int.Abs(split - middle)) ? (total, index) : (cost, split);
            (low, high) = (low.Lower(leaves[index].Extent.Min), high.Upper(leaves[index].Extent.Max));
        }

        return split;
    }
}
