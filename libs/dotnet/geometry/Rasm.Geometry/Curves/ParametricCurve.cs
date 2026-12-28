using System.ComponentModel;
using System.Numerics;
using System.Runtime.Intrinsics;
using CommunityToolkit.HighPerformance.Buffers;
using MathNet.Numerics;
using MathNet.Numerics.Integration;
using MathNet.Numerics.Interpolation;
using MathNet.Numerics.RootFinding;
using NetTopologySuite.Geometries;
using NetTopologySuite.Index.Strtree;

namespace Rasm.Geometry.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct CurvePoint(double Parameter, Vector3D<double> Position, Vector3D<double> Velocity, Vector3D<double> Acceleration) {
    public double Speed => Velocity.Norm;

    public Option<Vector3D<double>> Tangent => Speed is > 0d and < double.PositiveInfinity and var speed ? Some(Velocity / speed) : None;

    public double Curvature => Turning.Norm;

    public double SignedCurvature(Vector3D<double> axis) => Turning.Dot(axis.Unit);

    private Vector3D<double> Turning => Speed switch {
        > 0d and < double.PositiveInfinity and var speed => (Velocity / speed).CrossExact(Acceleration / speed) / speed,
        _ => default,
    };
}

public closed record ParametricCurve {
    private const double Beside = 1e-9d;

    private readonly record struct Meeting(int First, double FirstAt, int Second, double SecondAt);

    public ParameterSpan Domain { get; }

    public Seq<double> Joins { get; }

    private ParametricCurve(ParameterSpan domain, Seq<double> breaks)
        => (Domain, Joins) = (domain, domain.Start.Cons(breaks.Filter(at => at > domain.Start && at < domain.End)).Add(domain.End).Strict());

    // --- [CASES]

    public sealed record Harmonic : ParametricCurve {
        private readonly Vector3D<double> _constant;
        private readonly Seq<(Vector3D<double> Cosine, Vector3D<double> Sine)> _dense;

        public Seq<(int Frequency, Vector3D<double> Cosine, Vector3D<double> Sine)> Terms { get; }

        public Vector3D<double> Drift { get; }

        private Harmonic(Seq<(int Frequency, Vector3D<double> Cosine, Vector3D<double> Sine)> terms, Vector3D<double> drift, ParameterSpan domain, Seq<double> cusps = default)
            : base(domain, cusps) {
            (Terms, Drift) = (terms, drift);
            _constant = terms.Find(static term => term.Frequency is 0).Map(static term => term.Cosine).IfNone(default(Vector3D<double>));
            Seq<(int Frequency, Vector3D<double> Cosine, Vector3D<double> Sine)> moving = terms.Filter(static term => term.Frequency > 0).Strict();
            int peak = moving.Map(static term => term.Frequency).Max(0);
            HashMap<int, (Vector3D<double> Cosine, Vector3D<double> Sine)> byFrequency = peak >= 2 && peak <= 2 * moving.Count && peak <= 65_536
                ? toHashMap(moving.Map(static term => (term.Frequency, (term.Cosine, term.Sine))))
                : HashMap<int, (Vector3D<double>, Vector3D<double>)>();
            _dense = byFrequency.IsEmpty
                ? []
                : toSeq(Enumerable.Range(0, peak).Select(offset =>
                    byFrequency.Find(peak - offset).IfNone((default(Vector3D<double>), default(Vector3D<double>))))).Strict();
        }

        [MethodShape]
        public static Fin<Harmonic> Validated(
            Seq<(int Frequency, Vector3D<double> Cosine, Vector3D<double> Sine)> terms, Vector3D<double> drift = default, Option<ParameterSpan> domain = default)
            => from valid in terms.Map(static (term, index) =>
                   Fault.Unless(term.Frequency >= 0 && term.Cosine.IsFinite && term.Sine.IsFinite, GeometryReason.OutOfRange, term, index)).Traverse(identity).As()
               from steady in Fault.Unless(drift.IsFinite, GeometryReason.OutOfRange, drift)
               let spectrum = toSeq(terms.AggregateBy(static term => term.Frequency,
                       (Cosine: default(Vector3D<double>), Sine: default(Vector3D<double>)),
                       static (sum, term) => (Cosine: sum.Cosine + term.Cosine, Sine: term.Frequency is 0 ? default : sum.Sine + term.Sine))
                   .Select(static pair => (Frequency: pair.Key, pair.Value.Cosine, pair.Value.Sine))
                   .Where(static term => term.Cosine.IsNonZero || term.Sine.IsNonZero)).Strict()
               from finite in Fault.Unless(spectrum.ForAll(static term => term.Cosine.IsFinite && term.Sine.IsFinite), GeometryReason.OutOfRange, spectrum)
               let divisor = spectrum.Fold(0L, static (gcd, term) => Euclid.GreatestCommonDivisor(gcd, term.Frequency))
               from moving in Fault.Unless(divisor > 0L || (drift.IsNonZero && domain.IsSome), GeometryReason.Degenerate, terms)
               select new Harmonic(spectrum, drift, domain.IfNone(() => ParameterSpan.Of(0d, double.Tau / divisor)));

        [Description("Path of a point at the length of an arm from the center of a circle that rolls along a line")]
        public static Fin<Harmonic> Cycloid(int arches, double rollingRadius, double arm)
            => Rolling((arches, 1), rollingRadius, arm).Bind(_ => Cusped(
                [(0, new(0d, rollingRadius, 0d), default), (1, new(0d, -arm, 0d), new(-arm, 0d, 0d))], new(rollingRadius, 0d, 0d), arches, turns: arches));

        [Description("The same around the outside of another circle, both with as many teeth as stated")]
        public static Fin<Harmonic> Epitrochoid((int Fixed, int Rolling) teeth, double rollingRadius, double arm) => Orbiting(teeth, rollingRadius, arm, sense: -1);

        [Description("The same around the inside of another circle")]
        public static Fin<Harmonic> Hypotrochoid((int Fixed, int Rolling) teeth, double rollingRadius, double arm) => Orbiting(teeth, rollingRadius, arm, sense: 1);

        private static Fin<Unit> Rolling((int Fixed, int Rolling) teeth, double rollingRadius, double arm)
            => (Fault.Unless(teeth is ( >= 1, >= 1) && teeth.Fixed < System.Array.MaxLength, GeometryReason.Count, teeth),
                Fault.Unless(rollingRadius is > 0d and < double.PositiveInfinity && arm is >= 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, (rollingRadius, arm)))
                .Apply(static (_, _) => unit).As();

        private static Fin<Harmonic> Orbiting((int Fixed, int Rolling) teeth, double rollingRadius, double arm, int sense)
            => from rolls in Rolling(teeth, rollingRadius, arm)
               let divisor = Euclid.GreatestCommonDivisor(teeth.Fixed, teeth.Rolling)
               let arches = teeth.Fixed / divisor
               let wheel = teeth.Rolling / divisor
               let spin = wheel - sense * arches
               let orbit = rollingRadius * ((double)arches / wheel - sense)
               from fits in Fault.Unless(spin <= int.MaxValue, GeometryReason.Count, teeth)
               from moves in Fault.Unless(spin is not 0L && !(spin == -wheel && arm == rollingRadius), GeometryReason.Degenerate, teeth)
               from made in Cusped([
                   ((int)wheel, new(orbit, 0d, 0d), new(0d, orbit, 0d)),
                   ((int)long.Abs(spin), new(sense * arm, 0d, 0d), new(0d, sense * arm * long.Sign(spin), 0d)),
               ], default, (int)arches, turns: 1)
               select made;

        private static Fin<Harmonic> Cusped(Seq<(int Frequency, Vector3D<double> Cosine, Vector3D<double> Sine)> terms, Vector3D<double> drift, int arches, int turns) {
            ParameterSpan domain = ParameterSpan.Of(0d, double.Tau * turns);
            return Validated(terms, drift, domain).Map(valid => new Harmonic(valid.Terms, drift, domain, toSeq(Generate.LinearSpaced(arches + 1, domain.Start, domain.End))));
        }

        public override Vector3D<T> At<T>(T parameter) => (_dense.IsEmpty ? Summed(parameter) : Recurred(parameter)) + parameter * Drift.To<T>();

        private Vector3D<T> Summed<T>(T angle) where T : unmanaged, IFloatingPointIeee754<T> {
            Vector3D<T> total = default;
            foreach ((int frequency, Vector3D<double> cosine, Vector3D<double> sine) in Terms.AsSpan()) {
                (T sin, T cos) = T.SinCos(T.CreateChecked(frequency) * angle);
                total += cos * cosine.To<T>() + sin * sine.To<T>();
            }

            return total;
        }

        private Vector3D<T> Recurred<T>(T angle) where T : unmanaged, IFloatingPointIeee754<T> {
            T two = T.One + T.One;
            (T halfSine, T halfCosine) = T.SinCos(angle / two);
            bool ahead = T.Abs(halfCosine) >= T.Abs(halfSine);
            T sign = ahead ? T.One : -T.One;
            T lambda = ahead ? -(two * halfSine * (two * halfSine)) : two * halfCosine * (two * halfCosine);
            Vector3D<T> cosineStep = default;
            Vector3D<T> cosineSum = default;
            Vector3D<T> sineStep = default;
            Vector3D<T> sineSum = default;
            foreach ((Vector3D<double> cosine, Vector3D<double> sine) in _dense.AsSpan()) {
                cosineStep = cosine.To<T>() + sign * cosineStep + lambda * cosineSum;
                sineStep = sine.To<T>() + sign * sineStep + lambda * sineSum;
                cosineSum = cosineStep + sign * cosineSum;
                sineSum = sineStep + sign * sineSum;
            }

            return _constant.To<T>() + sign * cosineStep + lambda / two * cosineSum + two * halfSine * halfCosine * sineSum;
        }
    }

    public sealed record Superformula : ParametricCurve {
        public (int Numerator, int Denominator) Symmetry { get; }

        public (double N1, double N2, double N3) Exponents { get; }

        public (double A, double B) Radii { get; }

        private Superformula((int, int) symmetry, (double, double, double) exponents, (double, double) radii, ParameterSpan domain, Seq<double> corners) : base(domain, corners)
            => (Symmetry, Exponents, Radii) = (symmetry, exponents, radii);

        [MethodShape]
        public static Fin<Superformula> Validated((int Numerator, int Denominator) symmetry, (double N1, double N2, double N3) exponents, (double A, double B) radii)
            => from valid in (Fault.Unless(symmetry is ( >= 1, >= 1), GeometryReason.Count, symmetry),
                       Fault.Unless(double.IsFinite(exponents.N1) && exponents is (not 0d, > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity),
                           GeometryReason.OutOfRange, exponents),
                       Fault.Unless(radii is ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity), GeometryReason.OutOfRange, radii),
                       Fault.Unless(Seq(
                           double.Min(double.Pow(double.Sqrt(0.5d) / radii.A, exponents.N2), double.Pow(double.Sqrt(0.5d) / radii.B, exponents.N3)),
                           double.Pow(radii.A, -exponents.N2) + double.Pow(radii.B, -exponents.N3))
                           .ForAll(reach => double.IsFinite(double.Pow(reach, -1d / exponents.N1))), GeometryReason.OutOfRange, (exponents, radii)))
                   .Apply(static (_, _, _, _) => unit).As()
               let step = double.Tau * symmetry.Denominator / symmetry.Numerator
               let count = 2L * symmetry.Numerator / Euclid.GreatestCommonDivisor(symmetry.Numerator, 2L * symmetry.Denominator)
               let odd = exponents.N2 <= 1d
               let even = exponents.N3 <= 1d
               let corners = (odd ? count / 2 : 0L) + (even ? count / 2 - 1 : 0L)
               from fits in Fault.Unless(corners <= System.Array.MaxLength - 2, GeometryReason.Count, corners)
               select new Superformula(symmetry, exponents, radii, ParameterSpan.Of(0d, step * count),
                   toSeq(Range(odd ? 1L : 2L, corners, odd && even ? 1L : 2L)).Map(zero => step * zero));

        public override Vector3D<T> At<T>(T parameter) {
            (T sin, T cos) = T.SinCos(T.CreateChecked(Symmetry.Numerator / (4d * Symmetry.Denominator)) * parameter);
            T radius = T.Pow(Power(cos / T.CreateChecked(Radii.A), Exponents.N2) + Power(sin / T.CreateChecked(Radii.B), Exponents.N3), T.CreateChecked(-1d / Exponents.N1));
            (T y, T x) = T.SinCos(parameter);
            return new(radius * x, radius * y, T.Zero);

            static T Power(T value, double exponent) => exponent switch {
                2d => value * value,
                _ when T.IsZero(value) => T.Zero,
                1d => T.Abs(value),
                _ => T.Pow(T.Abs(value), T.CreateChecked(exponent)),
            };
        }
    }

    public sealed record Intrinsic : ParametricCurve {
        private static readonly GaussLegendreRule s_rule = new(0d, 1d, 16);
        private static readonly ImmutableArray<(double At, double Weight)> s_nodes =
            [.. Enumerable.Range(0, s_rule.Order).Select(static node => (s_rule.GetAbscissa(node), s_rule.GetWeight(node)))];

        private readonly Polynomial _curvature;
        private readonly Seq<double> _turning;
        private readonly Seq<Complex> _anchors;
        private readonly double _first;
        private readonly double _step;
        private readonly Complex _origin;

        public Polynomial Curvature => Copied(_curvature);

        private Intrinsic(Polynomial curvature, ParameterSpan domain, double first, double step, int panels) : base(domain, []) {
            (_curvature, _first, _step) = (Copied(curvature), first, step);
            _turning = toSeq(_curvature.Integrate().Coefficients).Strict();
            _anchors = toSeq(Enumerable.Range(0, panels)).Map(panel => Swept(first + step * panel, first + step * (panel + 1)))
                .Scan(Complex.Zero, static (sum, chord) => sum + new Complex(chord.X, chord.Y)).Strict();
            (double x, double y, _) = Reached(0d);
            _origin = new(x, y);
        }

        [MethodShape]
        public static Fin<Intrinsic> Validated(Polynomial curvature, ParameterSpan domain)
            => from finite in Fault.Unless(curvature.Coefficients.All(double.IsFinite), GeometryReason.OutOfRange, curvature)
               let first = double.Min(domain.Start, 0d)
               let reach = double.Max(domain.End, 0d) - first
               let bend = Polynomial.Evaluate(double.Max(-first, domain.End), [.. curvature.Coefficients.Select(double.Abs)])
               let panels = double.Max(double.Ceiling(bend * reach / double.Pi), 1d)
               from fits in Fault.Unless(panels <= 1 << 20, GeometryReason.Count, panels)
               select new Intrinsic(curvature, domain, first, reach / panels, (int)panels);

        public override double Length(Option<ParameterSpan> within = default, double relativeAccuracy = 1e-10d) => within.IfNone(Domain).Length;

        public override Vector3D<T> At<T>(T parameter) {
            (T x, T y, _) = Reached(parameter);
            return new(x - T.CreateChecked(_origin.Real), y - T.CreateChecked(_origin.Imaginary), T.Zero);
        }

        private (T X, T Y, int Anchor) Reached<T>(T parameter) where T : unmanaged, IFloatingPointIeee754<T> {
            int anchor = int.Clamp(int.CreateSaturating(double.Round((double.CreateChecked(parameter) - _first) / _step, MidpointRounding.ToEven)), 0, _anchors.Count - 1);
            (T x, T y) = Swept(T.CreateChecked(_first + _step * anchor), parameter);
            return (x + T.CreateChecked(_anchors[anchor].Real), y + T.CreateChecked(_anchors[anchor].Imaginary), anchor);
        }

        private (T X, T Y) Swept<T>(T start, T end) where T : unmanaged, IFloatingPointIeee754<T> {
            (T x, T y, T reach) = (T.Zero, T.Zero, end - start);
            foreach ((double at, double weight) in s_nodes) {
                (T station, T turning) = (start + T.CreateChecked(at) * reach, T.Zero);
                for (int power = _turning.Count - 1; power >= 0; power--)
                    turning = turning * station + T.CreateChecked(_turning[power]);
                (T sine, T cosine) = T.SinCos(turning);
                x += T.CreateChecked(weight) * cosine;
                y += T.CreateChecked(weight) * sine;
            }

            return (x * reach, y * reach);
        }

        private static Polynomial Copied(Polynomial source) => new(source.Coefficients.AsEnumerable()) { VariableName = source.VariableName };
    }

    public sealed record Function(Func<DDScalar1<double>, Vector3D<DDScalar1<double>>> Formula, ParameterSpan Domain, Seq<double> Breaks = default) : ParametricCurve(Domain, Breaks) {
        public override Vector3D<T> At<T>(T parameter) {
            double at = double.CreateChecked(parameter);
            Vector3D<DDScalar1<double>> jet = Formula(DDScalar1<double>.Variables(at));
            T step = parameter - T.CreateChecked(at);
            Vector3D<double> third = typeof(T) == typeof(double) || typeof(T) == typeof(DScalar1<double>) || typeof(T) == typeof(DDScalar1<double>) ? default : Third(at);
            return typeof(T) == typeof(double)
                ? new(T.CreateChecked(jet.X.Value), T.CreateChecked(jet.Y.Value), T.CreateChecked(jet.Z.Value))
                : new(Lifted(jet.X, third.X), Lifted(jet.Y, third.Y), Lifted(jet.Z, third.Z));

            T Lifted(DDScalar1<double> value, double cubic) => T.CreateChecked(value.Value)
                + step * (T.CreateChecked(value.G(0)) + step * (T.CreateChecked(value.H(0, 0) / 2d) + step * T.CreateChecked(cubic / 6d)));
        }

        private Vector3D<double> Third(double at) {
            int panel = int.Clamp(Joins.Count(join => join <= at) - 1, 0, Joins.Count - 2);
            (double start, double end, double inset) = (Joins[panel], Joins[panel + 1], Beside * (Joins[panel + 1] - Joins[panel]));
            double reach = double.Min(1e-5d * Domain.Length, (end - start) / 4d);
            double before = double.Clamp(at - reach, start + inset, end - reach);
            double after = double.Clamp(at + reach, start + reach, end - inset);
            return (Bend(after) - Bend(before)) / (after - before);

            Vector3D<double> Bend(double station) {
                Vector3D<DDScalar1<double>> jet = Formula(DDScalar1<double>.Variables(station));
                return new(jet.X.H(0, 0), jet.Y.H(0, 0), jet.Z.H(0, 0));
            }
        }
    }

    public sealed record Spline : ParametricCurve {
        private const int Pocket = 16;

        private readonly bool _rational;

        public ControlNet Net { get; }

        private Spline(ControlNet net) : base(net.Axes[0].Domain, net.Axes[0].Breaks) => (Net, _rational) = (net, net.IsRational);

        [MethodShape]
        public static Fin<Spline> Validated(ControlNet net) => Fault.Unless(net.Axes.Count is 1, GeometryReason.Shape, net.Axes.Count).Map(_ => new Spline(net));

        public override Vector3D<T> At<T>(T parameter) {
            KnotVector axis = Net.Axes[0];
            int order = axis.Degree + 1;
            using SpanOwner<T> rented = order > Pocket ? SpanOwner<T>.Allocate(order) : SpanOwner<T>.Empty;
            Span<T> weights = order > Pocket ? rented.Span : stackalloc T[order];
            int first = axis.Basis(parameter, weights, default);
            ReadOnlySpan<Vector256<double>> controls = Net.Controls.AsSpan().Slice(first, order);
            Vector3D<T> sum = default;
            T total = T.Zero;
            for (int index = 0; index < controls.Length; index++) {
                Vector256<double> control = controls[index];
                sum += weights[index] * new Vector3D<double>(control[0], control[1], control[2]).To<T>();
                total += weights[index] * T.CreateChecked(control[3]);
            }

            return _rational ? sum / total : sum;
        }

        public Fin<(Spline First, Spline Second)> Split(double at)
            => from inside in Fault.Unless(at > Domain.Start && at < Domain.End, GeometryReason.OutOfRange, at)
               let axis = Net.Axes[0]
               from refined in Net.Refined(0, at, axis.Degree - axis.Multiplicity(at))
               let joint = toSeq(Enumerable.Repeat(at, axis.Degree + 1)).Strict()
               from before in KnotVector.Validated(axis.Degree, (refined.Axes[0].Knots.Filter(knot => knot < at) + joint).Strict())
               from after in KnotVector.Validated(axis.Degree, (joint + refined.Axes[0].Knots.Filter(knot => knot > at)).Strict())
               from first in ControlNet.Validated([before], refined.Controls.Take(before.Count).Strict())
               from second in ControlNet.Validated([after], refined.Controls.Skip(refined.Controls.Count - after.Count).Strict())
               select (First: new Spline(first), Second: new Spline(second));

        // --- [INTERPOLATION]

        public static Fin<Spline> Polyline(Seq<Vector3D<double>> points)
            => from finite in Fault.Unless(points.ForAll(static point => point.IsFinite), GeometryReason.OutOfRange, points)
               let distinct = (points.Head.ToSeq() + points.Zip(points.Tail)
                   .Choose(static pair => (pair.Second - pair.First).IsNonZero ? Some(pair.Second) : None)).Strict()
               from enough in Fault.Unless(distinct.Count >= 2, GeometryReason.Count, distinct.Count)
               from axis in KnotVector.Clamped(1, distinct.Zip(distinct.Tail).Scan(0d, static (at, pair) => at + (pair.Second - pair.First).Norm).Strict())
               from net in ControlNet.Of([axis], distinct)
               select new Spline(net);

        public static Fin<Spline> Hermite(Seq<(Vector3D<double> Point, Vector3D<double> In, Vector3D<double> Out)> stations, Seq<double> parameters = default)
            => from counted in (Fault.Unless(stations.Count >= 2, GeometryReason.Count, stations.Count),
                       Fault.Unless(parameters.IsEmpty || parameters.Count == stations.Count, GeometryReason.Count, parameters.Count))
                   .Apply(static (_, _) => unit).As()
               let held = stations.Strict()
               let at = (parameters.IsEmpty ? held.Map(static (_, index) => (double)index) : parameters).Strict()
               from axis in KnotVector.Clamped(3, at, multiplicity: 3)
               let controls = held.Zip(held.Tail).Map((span, index) => Seq(
                   span.First.Point + (at[index + 1] - at[index]) / 3d * span.First.Out, span.Second.Point - (at[index + 1] - at[index]) / 3d * span.Second.In, span.Second.Point)).Flatten()
               from net in ControlNet.Of([axis], held[0].Point.Cons(controls))
               select new Spline(net);

        public static Fin<Spline> KochanekBartels(Seq<Vector3D<double>> points, double tension, double continuity, double bias,
            Option<(Vector3D<double> Before, Vector3D<double> After)> neighbors = default) {
            double left = (1d - tension) * (1d + bias) / 2d;
            double right = (1d - tension) * (1d - bias) / 2d;
            return Fault.Unless(double.IsFinite(tension) && double.IsFinite(continuity) && double.IsFinite(bias), GeometryReason.OutOfRange, (tension, continuity, bias))
                .Bind(_ => Tangented(points, neighbors, static _ => 1d, (before, after) => (
                    (1d - continuity) * left * before.Chord + (1d + continuity) * right * after.Chord,
                    (1d + continuity) * left * before.Chord + (1d - continuity) * right * after.Chord)));
        }

        public static Fin<Spline> CatmullRom(Seq<Vector3D<double>> points, double alpha = 0.5d, Option<(Vector3D<double> Before, Vector3D<double> After)> neighbors = default)
            => Fault.Unless(alpha is >= 0d and <= 1d, GeometryReason.OutOfRange, alpha)
                .Bind(_ => Tangented(points, neighbors, chord => double.Pow(chord.Norm, alpha), static (before, after) => {
                    Vector3D<double> velocity = before.Interval > 0d && after.Interval > 0d
                        ? before.Chord / before.Interval + after.Chord / after.Interval - (before.Chord + after.Chord) / (before.Interval + after.Interval)
                        : default;
                    return (velocity, velocity);
                }));

        public static Fin<Spline> Interpolating(Seq<Vector3D<double>> points, Option<(Vector3D<double> Start, Vector3D<double> End)> velocities = default, double alpha = 1d) {
            Seq<Vector3D<double>> held = points.Strict();
            double[] at = [.. held.Zip(held.Tail).Scan(0d, (sum, pair) => sum + double.Pow((pair.Second - pair.First).Norm, alpha))];
            return (Fault.Unless(held.Count >= 2, GeometryReason.Count, held.Count),
                    Fault.Unless(alpha is >= 0d and <= 1d, GeometryReason.OutOfRange, alpha),
                    Fault.Unless(held.ForAll(static point => point.IsFinite) && double.IsFinite(at[^1]), GeometryReason.OutOfRange, points),
                    Fault.Unless(at.Zip(at.Skip(1)).All(static pair => pair.First < pair.Second), GeometryReason.Degenerate, points))
                .Apply(static (_, _, _, _) => unit).As()
                .Bind(_ => {
                    (CubicSpline x, CubicSpline y, CubicSpline z) = (Along(static point => point.X), Along(static point => point.Y), Along(static point => point.Z));
                    return Hermite(held.Map((point, index) => {
                        Vector3D<double> velocity = new(x.Differentiate(at[index]), y.Differentiate(at[index]), z.Differentiate(at[index]));
                        return (Point: point, In: velocity, Out: velocity);
                    }).Strict(), toSeq(at));
                });

            CubicSpline Along(Func<Vector3D<double>, double> read) => velocities.Match(
                Some: ends => CubicSpline.InterpolateBoundariesSorted(at, [.. held.Map(read)],
                    SplineBoundaryCondition.FirstDerivative, read(ends.Start), SplineBoundaryCondition.FirstDerivative, read(ends.End)),
                None: () => CubicSpline.InterpolateNaturalSorted(at, [.. held.Map(read)]));
        }

        private static Fin<Spline> Tangented(Seq<Vector3D<double>> points, Option<(Vector3D<double> Before, Vector3D<double> After)> neighbors, Func<Vector3D<double>, double> interval,
            Func<(Vector3D<double> Chord, double Interval), (Vector3D<double> Chord, double Interval), (Vector3D<double> In, Vector3D<double> Out)> velocities)
            => Fault.Unless(points.Count >= 2, GeometryReason.Count, points.Count).Bind(_ => {
                Seq<Vector3D<double>> held = points.Strict();
                (Vector3D<double> before, Vector3D<double> after) = neighbors.IfNone(() => !(held[0] - held[^1]).IsNonZero
                    ? (held[^2], held[1])
                    : (held[0] + (held[0] - held[1]), held[^1] + (held[^1] - held[^2])));
                Seq<Vector3D<double>> padded = before.Cons(held).Add(after).Strict();
                Seq<(Vector3D<double> Chord, double Interval)> chords = padded.Zip(padded.Tail).Map(pair => (Chord: pair.Second - pair.First, Interval: interval(pair.Second - pair.First))).Strict();
                return Hermite(held.Map((point, index) => {
                    (Vector3D<double> enter, Vector3D<double> exit) = velocities(chords[index], chords[index + 1]);
                    return (Point: point, In: enter, Out: exit);
                }).Strict(), chords.Tail.Init.Scan(0d, static (at, chord) => at + chord.Interval).Strict());
            });

        // --- [CONICS]

        public static Fin<Spline> Conic(Vector3D<double> start, Vector3D<double> apex, Vector3D<double> end, double rho)
            => Fault.Unless(rho is > 0d and < 1d, GeometryReason.OutOfRange, rho)
                .Bind(_ => Quadratic(0d, start, [(1d, ControlNet.Homogeneous(apex, rho / (1d - rho)), end)]));

        public static Fin<Spline> Ellipse(Vector3D<double> center, Vector3D<double> x, Vector3D<double> y, ParameterSpan angle)
            => Fault.Unless(x.CrossExact(y).IsNonZero, GeometryReason.Degenerate, (x, y))
                .Bind(_ => Quadratic(angle.Start, center + double.Cos(angle.Start) * x + double.Sin(angle.Start) * y, Swept(center, x, y, angle, Quarters(angle.Length), double.SinCos)));

        public static Fin<Spline> Hyperbola(Vector3D<double> center, Vector3D<double> x, Vector3D<double> y, ParameterSpan angle)
            => Fault.Unless(x.CrossExact(y).IsNonZero, GeometryReason.Degenerate, (x, y))
                .Bind(_ => Quadratic(angle.Start, center + double.Cosh(angle.Start) * x + double.Sinh(angle.Start) * y,
                    Swept(center, x, y, angle, 1, static at => (double.Sinh(at), double.Cosh(at)))));

        public static Fin<Spline> Arcs(ArcChain chain)
            => Quadratic(0d, chain.Start.Raised, chain.Arcs.Zip(0d.Cons(chain.Stations).Zip(chain.Stations)).Bind(static row => {
                (CircularArc arc, (double from, double to)) = row;
                Complex radial = arc.Start - arc.Center;
                double sweep = double.Abs(arc.Sweep);
                return arc.IsLine ? Seq((to, ControlNet.Homogeneous(((arc.Start + arc.End) / 2d).Raised), arc.End.Raised))
                    : Swept(arc.Center.Raised, radial.Raised, (Complex.ImaginaryOne * double.Sign(arc.Sweep) * radial).Raised, ParameterSpan.Of(0d, sweep), Quarters(sweep), double.SinCos)
                        .Map(piece => (double.Lerp(from, to, piece.At / sweep), piece.Apex, piece.End));
            }).Strict());

        private static int Quarters(double sweep) => int.Max(1, int.CreateSaturating(double.Ceiling(sweep / (double.Pi / 2d) - Beside)));

        private static Seq<(double At, Vector256<double> Apex, Vector3D<double> End)> Swept(
            Vector3D<double> center, Vector3D<double> x, Vector3D<double> y, ParameterSpan span, int pieces, Func<double, (double Sine, double Cosine)> turned) {
            double weight = turned(span.Length / (2d * pieces)).Cosine;
            return toSeq(Enumerable.Range(1, pieces)).Map(piece => {
                double end = span.At((double)piece / pieces);
                (double sine, double cosine) = turned(span.At((piece - 0.5d) / pieces));
                (double lastSine, double lastCosine) = turned(end);
                return (end, ControlNet.Homogeneous(center + (cosine * x + sine * y) / weight, weight), center + lastCosine * x + lastSine * y);
            }).Strict();
        }

        private static Fin<Spline> Quadratic(double first, Vector3D<double> start, Seq<(double At, Vector256<double> Apex, Vector3D<double> End)> pieces)
            => from axis in KnotVector.Clamped(2, first.Cons(pieces.Map(static piece => piece.At)).Strict(), multiplicity: 2)
               from net in ControlNet.Validated([axis], ControlNet.Homogeneous(start).Cons(pieces.Bind(static piece => Seq(piece.Apex, ControlNet.Homogeneous(piece.End)))).Strict())
               select new Spline(net);
    }

    public sealed record Offset : ParametricCurve {
        public ParametricCurve Curve { get; }

        public double Distance { get; }

        public Vector3D<double> Axis { get; }

        private Offset(ParametricCurve curve, double distance, Vector3D<double> axis) : base(curve.Domain, curve.Joins) => (Curve, Distance, Axis) = (curve, distance, axis);

        [MethodShape]
        public static Fin<Offset> Validated(ParametricCurve curve, double distance, Option<Vector3D<double>> axis = default) {
            Vector3D<double> up = axis.IfNone(new Vector3D<double>(0d, 0d, 1d));
            return (Fault.Unless(double.IsFinite(distance), GeometryReason.OutOfRange, distance),
                    Fault.Unless(up.IsFinite && up.IsNonZero, GeometryReason.Degenerate, up),
                    curve.Joins.Tail.Init.Map((join, index) => Fault.Unless(!curve.Turns(join), GeometryReason.Shape, join, index)).Traverse(identity).As())
                .Apply((_, _, _) => new Offset(curve, distance, up.Unit)).As();
        }

        public override Vector3D<T> At<T>(T parameter) {
            Vector3D<DScalar1<T>> jet = Curve.At(DScalar1<T>.Variables(parameter));
            Vector3D<T> left = Axis.To<T>().Cross(new Vector3D<T>(jet.X.G(0), jet.Y.G(0), jet.Z.G(0)));
            return new Vector3D<T>(jet.X.Value, jet.Y.Value, jet.Z.Value) + T.CreateChecked(Distance) / left.Length() * left;
        }
    }

    public sealed record Transformed(ParametricCurve Curve, AffineMap Map) : ParametricCurve(Curve.Domain, Curve.Joins) {
        public override Vector3D<T> At<T>(T parameter) => Map.Apply(Curve.At(parameter));
    }

    public sealed record Trimmed : ParametricCurve {
        public ParametricCurve Curve { get; }

        public bool Reversed { get; }

        private Trimmed(ParametricCurve curve, ParameterSpan domain, bool reversed)
            : base(domain, reversed ? curve.Joins.Rev().Map(join => domain.Start + (domain.End - join)) : curve.Joins) => (Curve, Reversed) = (curve, reversed);

        [MethodShape]
        public static Fin<Trimmed> Validated(ParametricCurve curve, ParameterSpan domain, bool reversed = false)
            => Fault.Unless(curve.Domain.Contains(domain.Start) && curve.Domain.Contains(domain.End), GeometryReason.OutOfRange, domain)
                .Map(_ => new Trimmed(curve, domain, reversed));

        public override Vector3D<T> At<T>(T parameter)
            => Curve.At(Reversed ? T.CreateChecked(Domain.Start) + (T.CreateChecked(Domain.End) - parameter) : parameter);
    }

    public sealed record Joined : ParametricCurve {
        private readonly Seq<double> _starts;

        public Seq<ParametricCurve> Pieces { get; }

        private Joined(Seq<ParametricCurve> pieces, Seq<double> starts)
            : base(ParameterSpan.Of(0d, starts[^1]), pieces.Zip(starts).Bind(static row => row.First.Joins.Map(join => row.Second + (join - row.First.Domain.Start))))
            => (Pieces, _starts) = (pieces, starts);

        [MethodShape]
        public static Fin<Joined> Validated(Seq<ParametricCurve> pieces, double tolerance)
            => from valid in (Fault.Unless(!pieces.IsEmpty, GeometryReason.Count, pieces.Count),
                       Fault.Unless(tolerance is > 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, tolerance),
                       pieces.Zip(pieces.Tail).Map((pair, index) => Fault.Unless(
                           (pair.First.At(pair.First.Domain.End) - pair.Second.At(pair.Second.Domain.Start)).Norm <= tolerance, GeometryReason.Shape, index + 1, index + 1)).Traverse(identity).As())
                   .Apply(static (_, _, _) => unit).As()
               select new Joined(pieces.Strict(), pieces.Scan(0d, static (at, piece) => at + piece.Domain.Length).Strict());

        public override Vector3D<T> At<T>(T parameter) {
            int found = _starts.AsSpan().BinarySearch(double.CreateChecked(parameter));
            int index = int.Clamp(found < 0 ? ~found - 1 : found, 0, Pieces.Count - 1);
            return Pieces[index].At(parameter - T.CreateChecked(_starts[index]) + T.CreateChecked(Pieces[index].Domain.Start));
        }
    }

    // --- [EVALUATION]

    public abstract Vector3D<T> At<T>(T parameter) where T : unmanaged, IFloatingPointIeee754<T>;

    public CurvePoint Evaluate(double parameter) {
        Vector3D<DDScalar1<double>> jet = At(DDScalar1<double>.Variables(parameter));
        return new(parameter, new(jet.X.Value, jet.Y.Value, jet.Z.Value), new(jet.X.G(0), jet.Y.G(0), jet.Z.G(0)), new(jet.X.H(0, 0), jet.Y.H(0, 0), jet.Z.H(0, 0)));
    }

    private bool Turns(double corner) {
        double beside = Beside * Domain.Length;
        return !(from before in Evaluate(corner - beside).Tangent
                 from after in Evaluate(corner + beside).Tangent
                 select before.Dot(after)).Exists(static cosine => cosine >= 1d - Beside);
    }

    public Fin<Joined> Symmetric(Vector3D<double> through, Vector3D<double> normal, double tolerance)
        => from mirror in AffineMap.FromReflection(through, normal)
           from opposite in Trimmed.Validated(new Transformed(this, mirror), Domain, reversed: true)
           from whole in Joined.Validated([this, opposite], tolerance)
           select whole;

    // --- [LENGTH]

    public virtual double Length(Option<ParameterSpan> within = default, double relativeAccuracy = 1e-10d) {
        ParameterSpan span = within.IfNone(Domain);
        Seq<double> stops = span.Start.Cons(Joins.Filter(join => join > span.Start && join < span.End)).Add(span.End).Strict();
        return stops.Zip(stops.Tail).Sum(panel => Integrate.GaussKronrod(Speed, panel.First, panel.Second, relativeAccuracy));

        double Speed(double at) {
            Vector3D<DScalar1<double>> jet = At(DScalar1<double>.Variables(at));
            return new Vector3D<double>(jet.X.G(0), jet.Y.G(0), jet.Z.G(0)).Norm;
        }
    }

    public Fin<Seq<CurvePoint>> AtLengths(Seq<double> lengths, double relativeAccuracy = 1e-10d)
        => lengths.Map(static (length, index) => Fault.Unless(double.IsFinite(length), GeometryReason.OutOfRange, length, index)).Traverse(identity).As()
            .Map(_ => {
                Seq<double> reached = Joins.Zip(Joins.Tail).Scan(0d, (sum, panel) => sum + Length(ParameterSpan.Of(panel.First, panel.Second), relativeAccuracy)).Strict();
                return lengths.Map(length => Evaluate(Located(reached, length, relativeAccuracy))).Strict();
            });

    private double Located(Seq<double> reached, double length, double relativeAccuracy) {
        int found = reached.AsSpan().BinarySearch(length);
        int panel = int.Clamp(found < 0 ? ~found - 1 : found, 0, reached.Count - 2);
        (double start, double end) = (Joins[panel], Joins[panel + 1]);
        double rest = length - reached[panel];
        double whole = reached[panel + 1] - reached[panel];
        return rest <= 0d ? start
            : rest >= whole ? end
            : Brent.TryFindRoot(Missed, 0d, 1d, 1e-13d, 64, out double share) ? double.Lerp(start, end, share)
            : double.Lerp(start, end, rest / whole);

        double Missed(double guess) => guess <= 0d ? -rest : (Length(ParameterSpan.Of(start, double.Lerp(start, end, guess)), relativeAccuracy) - rest) / whole;
    }

    // --- [SAMPLING]

    public Fin<Seq<CurvePoint>> Sample(double chordTolerance, double angularTolerance = double.Pi / 12d, int maxDepth = 16)
        => (Fault.Unless(chordTolerance is > 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, chordTolerance),
            Fault.Unless(angularTolerance is > 0d and <= double.Pi, GeometryReason.OutOfRange, angularTolerance),
            Fault.Unless(maxDepth is >= 0 and <= 20, GeometryReason.OutOfRange, maxDepth))
            .Apply(static (_, _, _) => unit).As()
            .Map(_ => {
                ImmutableArray<CurvePoint>.Builder points = ImmutableArray.CreateBuilder<CurvePoint>(Joins.Count);
                points.Add(Evaluate(Joins[0]));
                foreach ((double start, double end) in Joins.Zip(Joins.Tail)) {
                    Refine(points, Evaluate(double.Lerp(start, end, Beside)), Evaluate(double.Lerp(start, end, 1d - Beside)), (chordTolerance, double.Cos(angularTolerance)), maxDepth);
                    points.Add(Evaluate(end));
                }

                return toSeq(points.DrainToImmutable());
            });

    private void Refine(ImmutableArray<CurvePoint>.Builder points, CurvePoint first, CurvePoint last, (double Chord, double Cosine) tolerance, int depth) {
        double middle = double.Lerp(first.Parameter, last.Parameter, 0.5d);
        if (depth is 0 || middle <= first.Parameter || middle >= last.Parameter)
            return;
        CurvePoint between = Evaluate(middle);
        if (IsStraight(first, between, last, tolerance))
            return;
        Refine(points, first, between, tolerance, depth - 1);
        points.Add(between);
        Refine(points, between, last, tolerance, depth - 1);
    }

    private static bool IsStraight(CurvePoint first, CurvePoint between, CurvePoint last, (double Chord, double Cosine) tolerance) {
        double step = last.Parameter - first.Parameter;
        Vector3D<double> chord = last.Position - first.Position;
        double Sagitta(CurvePoint at) {
            Vector3D<double> bend = step * step / 8d * at.Acceleration;
            return chord.IsNonZero && chord.IsFinite ? bend.CrossExact(chord.Unit).Norm : bend.Norm;
        }

        bool Aligned(CurvePoint a, CurvePoint b) => (from start in a.Tangent from end in b.Tangent select start.Dot(end)).ForAll(cosine => cosine >= tolerance.Cosine);

        return (between.Position - Nearest(between.Position, first.Position, last.Position)).Norm <= tolerance.Chord
            && Sagitta(first) <= tolerance.Chord && Sagitta(between) <= tolerance.Chord && Sagitta(last) <= tolerance.Chord
            && Aligned(first, between) && Aligned(between, last);
    }

    private static Vector3D<double> Nearest(Vector3D<double> point, Vector3D<double> start, Vector3D<double> end) {
        Vector3D<double> chord = end - start;
        return chord.Norm is > 0d and < double.PositiveInfinity and var length
            ? start + double.Clamp(((point - start) / length).Dot(chord / length), 0d, 1d) * chord
            : start;
    }

    // --- [QUERIES]

    public Fin<Bounds> Extent(double chordTolerance)
        => Sample(chordTolerance).Map(samples => Bounds.FiniteExtent((samples.Map(static at => at.Position)
            + samples.Zip(samples.Tail).Bind(panel => Seq<Func<Vector3D<double>, double>>(static at => at.X, static at => at.Y, static at => at.Z)
                .Choose(along => Root(panel.First, panel.Second, at => along(at.Velocity)).Map(root => At(root))))).Strict()));

    private Option<double> Root(CurvePoint first, CurvePoint last, Func<CurvePoint, double> measure)
        => measure(first) * measure(last) < 0d
            && Brent.TryFindRoot(at => measure(Evaluate(at)), first.Parameter, last.Parameter, 1e-14d * Domain.Length, 64, out double root)
                ? Some(root) : None;

    public Fin<CurvePoint> Closest(Vector3D<double> point, double tolerance)
        => from finite in Fault.Unless(point.IsFinite, GeometryReason.OutOfRange, point)
           from samples in Sample(tolerance)
           let panels = samples.Zip(samples.Tail)
               .Map(panel => (panel.First, panel.Second, Distance: (point - Nearest(point, panel.First.Position, panel.Second.Position)).Norm)).Strict()
           let reach = panels.Min(static panel => panel.Distance) + 2d * tolerance
           select panels.Filter(panel => panel.Distance <= reach)
               .Bind(panel => Seq(panel.First, panel.Second) + Root(panel.First, panel.Second, at => (at.Position - point).Dot(at.Velocity)).Map(Evaluate).ToSeq())
               .MinBy(at => (at.Position - point).Norm);

    public Fin<Seq<(CurvePoint First, CurvePoint Second)>> Crossings(double tolerance)
        => Sample(tolerance).Map(samples => Crossed(this, samples, samples, tolerance, own: true));

    public Fin<Seq<(CurvePoint First, CurvePoint Second)>> Crossings(ParametricCurve other, double tolerance)
        => from first in Sample(tolerance)
           from second in other.Sample(tolerance)
           select Crossed(other, first, second, tolerance, own: false);

    private static bool Leaves(Seq<CurvePoint> samples, CurvePoint first, CurvePoint second, double reach) {
        (double from, double to) = (double.Min(first.Parameter, second.Parameter), double.Max(first.Parameter, second.Parameter));
        bool Away(CurvePoint at) => (at.Position - first.Position).Norm > reach;
        return samples.Exists(at => at.Parameter > from && at.Parameter < to && Away(at))
            && ((samples[0].Position - samples[^1].Position).Norm > reach || samples.Exists(at => (at.Parameter < from || at.Parameter > to) && Away(at)));
    }

    private Seq<(CurvePoint First, CurvePoint Second)> Crossed(ParametricCurve other, Seq<CurvePoint> first, Seq<CurvePoint> second, double tolerance, bool own) {
        double reach = 2d * tolerance;
        STRtree<(CurvePoint Start, CurvePoint End, int Index)> tree = new();
        Panels(second).Iter(panel => tree.Insert(Around(panel.Start, panel.End), panel));
        Seq<(CurvePoint First, CurvePoint Second)> met = Panels(first).Bind(near => toSeq(tree.Query(Around(near.Start, near.End)))
                .Filter(far => !own || far.Index > near.Index + 1).Choose(far => Met((near.Start, near.End), (far.Start, far.End))))
            .Filter(pair => !own || Leaves(first, pair.First, pair.Second, reach));
        return toSeq(met.OrderBy(static pair => pair.First.Parameter))
            .Fold(Seq<(CurvePoint First, CurvePoint Second)>(), (held, pair) => held.Exists(prior => Same(prior, pair)) ? held : held.Add(pair));

        bool Same((CurvePoint First, CurvePoint Second) prior, (CurvePoint First, CurvePoint Second) met)
            => (prior.First.Position - met.First.Position).Norm <= reach
                && ((!Leaves(first, prior.First, met.First, reach) && !Leaves(second, prior.Second, met.Second, reach))
                    || (own && !Leaves(first, prior.First, met.Second, reach) && !Leaves(first, prior.Second, met.First, reach)));

        static Seq<(CurvePoint Start, CurvePoint End, int Index)> Panels(Seq<CurvePoint> samples)
            => samples.Zip(samples.Tail).Map(static (panel, index) => (Start: panel.First, End: panel.Second, Index: index)).Strict();

        Envelope Around(CurvePoint start, CurvePoint end) {
            Envelope box = new(start.Position.X, end.Position.X, start.Position.Y, end.Position.Y);
            box.ExpandBy(reach);
            return box;
        }

        Option<(CurvePoint First, CurvePoint Second)> Met((CurvePoint Start, CurvePoint End) near, (CurvePoint Start, CurvePoint End) far) {
            (CurvePoint at, CurvePoint to) = (Evaluate(double.Lerp(near.Start.Parameter, near.End.Parameter, 0.5d)), other.Evaluate(double.Lerp(far.Start.Parameter, far.End.Parameter, 0.5d)));
            (double nearStride, double farStride) = (near.End.Parameter - near.Start.Parameter, far.End.Parameter - far.Start.Parameter);
            for (int step = 0; step < 24; step++) {
                Vector3D<double> gap = at.Position - to.Position;
                (double a, double b, double c) = (at.Velocity.Dot(at.Velocity), at.Velocity.Dot(to.Velocity), to.Velocity.Dot(to.Velocity));
                (double d, double e, double determinant) = (at.Velocity.Dot(in gap), to.Velocity.Dot(in gap), a * c - b * b);
                (double along, double across) = determinant > 0d ? ((b * e - c * d) / determinant, (a * e - b * d) / determinant) : (0d, 0d);
                (double next, double facing) = (Domain.Clamp(at.Parameter + double.Clamp(along, -nearStride, nearStride)), other.Domain.Clamp(to.Parameter + double.Clamp(across, -farStride, farStride)));
                if (next == at.Parameter && facing == to.Parameter)
                    break;
                (at, to) = (Evaluate(next), other.Evaluate(facing));
            }

            return (at.Position - to.Position).Norm <= tolerance ? Some((at, to)) : None;
        }
    }

    // --- [INTERLACING]

    [Description("Curves in the plane cut into strands that pass over and under one another in turn, each cut halfway between two crossings. Refused where no such order exists")]
    public static Fin<Seq<(ParametricCurve Strand, bool Over)>> Interlaced(Seq<ParametricCurve> curves, double tolerance) {
        return from extents in curves.Traverse(curve => curve.Extent(tolerance).Bind(box => box.Inflated(tolerance))).As()
               from found in toSeq(from first in Enumerable.Range(0, curves.Count)
                                   from second in Enumerable.Range(first, curves.Count - first)
                                   where extents[first].Intersects(extents[second])
                                   select (First: first, Second: second)).Strict().Traverse(pair => Met(pair.First, pair.Second)).As()
               let meetings = found.Flatten().Strict()
               let visits = curves.Map((_, curve) => Visits(meetings, curve)).Strict()
               let ranks = toHashMap(visits.Bind(static along => along.Map(static (visit, rank) => ((visit.Meeting, visit.Second), rank))))
               let turns = meetings.Map((met, index) => (met.First, met.Second, Turned: int.IsEvenInteger(ranks[(index, false)] + ranks[(index, true)]))).Strict()
               let flipped = Enumerable.Range(0, curves.Count).Aggregate(HashMap<int, bool>(), (held, curve) => held.ContainsKey(curve) ? held : Spread(turns, held.Add(curve, valueToAdd: false), [curve]))
               from woven in turns.Map((turn, index) => Fault.Unless(flipped[turn.First] != flipped[turn.Second] == turn.Turned, GeometryReason.Shape, (meetings[index].FirstAt, meetings[index].SecondAt), index)).Traverse(identity).As()
               from strands in curves.Map((curve, index) => curve.Cut(visits[index].Map(static visit => visit.At).Strict(), tolerance)
                   .Map(cut => cut.Map((strand, rank) => (Strand: strand, Over: int.IsOddInteger(rank) != flipped[index])))).Traverse(identity).As()
               select strands.Flatten().Strict();

        Fin<Seq<Meeting>> Met(int first, int second)
            => (first == second ? curves[first].Crossings(tolerance) : curves[first].Crossings(curves[second], tolerance)).Map(crossings => crossings
                .Filter(static hit => (from one in hit.First.Tangent from other in hit.Second.Tangent select double.Abs(one.Dot(other))).Exists(static cosine => cosine < 1d - 1e-6d))
                .Map(hit => new Meeting(first, hit.First.Parameter, second, hit.Second.Parameter)).Strict());
    }

    private static Seq<(double At, int Meeting, bool Second)> Visits(Seq<Meeting> meetings, int curve)
        => toSeq(meetings.Map((met, index) => (met.First == curve ? Seq((At: met.FirstAt, Meeting: index, Second: false)) : [])
            + (met.Second == curve ? Seq((At: met.SecondAt, Meeting: index, Second: true)) : [])).Flatten().OrderBy(static visit => visit.At)).Strict();

    private static HashMap<int, bool> Spread(Seq<(int First, int Second, bool Turned)> turns, HashMap<int, bool> flipped, Seq<int> edge) {
        HashMap<int, bool> reached = edge.Fold(flipped, (held, curve) => turns.Fold(held, (seen, turn) =>
            turn.First == curve ? seen.TryAdd(turn.Second, seen[curve] != turn.Turned)
            : turn.Second == curve ? seen.TryAdd(turn.First, seen[curve] != turn.Turned)
            : seen));
        return reached.Count == flipped.Count ? reached : Spread(turns, reached, toSeq(reached.Keys.Where(curve => !flipped.ContainsKey(curve))).Strict());
    }

    private Fin<Seq<ParametricCurve>> Cut(Seq<double> visits, double tolerance) {
        (double start, double end, double period) = (Domain.Start, Domain.End, Domain.Length);
        Seq<double> inner = visits.Zip(visits.Tail).Map(pair => Between(pair.First, pair.Second)).Strict();
        return inner.IsEmpty ? Seq(this)
            : (At(start) - At(end)).Norm <= tolerance ? Pieces(Between(visits[^1], visits[0] + period) switch {
                var seam when seam > end => seam - period,
                var seam => seam,
            })
            : Strands(start.Cons(inner).Add(end).Strict());

        Fin<Seq<ParametricCurve>> Pieces(double seam) => Strands(seam.Cons(inner).Add(seam).Strict());

        Fin<Seq<ParametricCurve>> Strands(Seq<double> stops) => stops.Zip(stops.Tail).Map(span => Piece(span.First, span.Second)).Traverse(identity).As();

        double Between(double from, double to) {
            Seq<double> stops = from.Cons((Joins + Joins.Map(join => join + period)).Filter(join => join > from && join < to)).Add(to).Strict();
            (double low, double high) = stops.Zip(stops.Tail).MaxBy(static smooth => smooth.Second - smooth.First);
            return double.Lerp(low, high, 0.5d);
        }

        Fin<ParametricCurve> Piece(double first, double last)
            => first < last
                ? Trimmed.Validated(this, ParameterSpan.Of(first, last)).Map<ParametricCurve>(static piece => piece)
                : from before in Trimmed.Validated(this, ParameterSpan.Of(first, end))
                  from after in Trimmed.Validated(this, ParameterSpan.Of(start, last))
                  from joined in Joined.Validated([before, after], tolerance)
                  select (ParametricCurve)joined;
    }
}
