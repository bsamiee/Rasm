using Rasm.Geometry.Curves;

namespace Rasm.Geometry.Fields;

// --- [MODELS] --------------------------------------------------------------------------

public closed partial record ScalarField {

    // --- [EVALUATION]

    internal virtual double Steepness => 0d;
    internal virtual double Lipschitz => 1d;
    public Option<Bounds> Bounds => BoundsAt(0d);
    public abstract double Distance(Vector3D<double> point);
    public virtual Option<Bounds> BoundsAt(double level) => None;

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

    public Fin<Unit> Sample(ReadOnlySpan<Vector3D<double>> points, Span<double> distances) {
        switch (points.Length == distances.Length) {
            case false:
                return new GeometryReason.Cardinality<(int, int)>((points.Length, distances.Length));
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
        => (guard<Error>(origin.IsFinite, () => new GeometryReason.Range<Vector3D<double>>(origin)).ToFin(),
            guard<Error>(direction.IsFinite && direction.IsNonZero, () => new GeometryReason.Degenerate<Vector3D<double>>(direction)).ToFin(),
            guard<Error>(stepFactor is > 0d and <= 1d, () => new GeometryReason.Range<double>(stepFactor)).ToFin(),
            Refinement(tolerance, maxSteps, gradientStep))
            .Apply((_, _, _, _) => {
                Vector3D<double> heading = direction.Unit;
                double scale = stepFactor / double.Max(1d, Lipschitz);
                return from window in Bounds.Match(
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
        => (guard<Error>(point.IsFinite, () => new GeometryReason.Range<Vector3D<double>>(point)).ToFin(),
            Refinement(tolerance, maxSteps, gradientStep))
            .Apply((_, _) => Range(0, maxSteps).FoldWhile((At: point, Done: false), (state, _) =>
                Distance(state.At) is var d && double.IsFinite(d) && double.Abs(d) > tolerance
                    && Gradient(state.At, gradientStep) is var g && g.Dot(in g) is > 0d and < double.PositiveInfinity and var squared
                        ? (state.At - d / squared * g, false)
                        : (state.At, true), static pair => !pair.State.Done).At).As()
            .Bind(settled => guard<Error>(settled.IsFinite, () => new GeometryReason.Range<Vector3D<double>>(point)).ToFin().Map(_ => settled));

    private static Fin<Unit> Refinement(double tolerance, int steps, double stride)
        => (guard<Error>(tolerance is > 0d and < double.PositiveInfinity, () => new GeometryReason.Range<double>(tolerance)).ToFin(),
            guard<Error>(steps >= 1, () => new GeometryReason.Cardinality<int>(steps)).ToFin(),
            guard<Error>(stride is > 0d and < double.PositiveInfinity, () => new GeometryReason.Range<double>(stride)).ToFin())
            .Apply(static (_, _, _) => unit).As();

    public sealed record Measured(Func<Vector3D<double>, double> Measure, Option<Bounds> Extent, double MinimumSlope = 0d) : ScalarField {
        public override double Distance(Vector3D<double> point) => Measure(point);
        internal override double Steepness => MinimumSlope is > 0d and < double.PositiveInfinity ? MinimumSlope : 0d;

        public override Option<Bounds> BoundsAt(double level) => level <= 0d ? Extent : Extent.Bind(extent => Steepness > 0d ? extent.Inflated(level / Steepness).ToOption() : None);
    }

    public sealed record Level(Func<Vector3D<DScalar3<double>>, DScalar3<double>> Field) : ScalarField {
        public override double Distance(Vector3D<double> point) => Evaluate(point) switch {
            (0d, _) => 0d,
            (var value, var gradient) => gradient.Norm is 0d ? value : value / gradient.Norm,
        };

        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d)
            => Evaluate(point).Gradient is var gradient && gradient.IsFinite && gradient.IsNonZero ? gradient.Unit : gradient;

        private (double Value, Vector3D<double> Gradient) Evaluate(Vector3D<double> point) {
            (DScalar3<double> x, DScalar3<double> y, DScalar3<double> z) = DScalar3<double>.Variables(point.X, point.Y, point.Z);
            DScalar3<double> level = Field(new(x, y, z));
            return (level.Value, new(level.G(0), level.G(1), level.G(2)));
        }
    }

    public sealed record Uniform : ScalarField {
        private Uniform(double value) => Value = value;
        public double Value { get; }
        internal override double Lipschitz => 0d;
        public override double Distance(Vector3D<double> point) => Value;
        public override Vector3D<double> Gradient(Vector3D<double> point, double step = 1e-6d) => default;

        [MethodShape]
        public static Fin<Uniform> Validated(double value) => guard<Error>(double.IsFinite(value), () => new GeometryReason.Range<double>(value)).ToFin().Map(_ => new Uniform(value));
    }
}
