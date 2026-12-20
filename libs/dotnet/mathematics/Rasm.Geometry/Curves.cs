using System.Numerics;
using MathNet.Numerics;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class ParameterSpan {
    public double Start { get; }
    public double End { get; }
    public double Length => End - Start;

    public double At(double normalized) => double.Lerp(Start, End, normalized);

    public double Normalized(double value) => (value - Start) / Length;

    public bool Contains(double value) => value >= Start && value <= End;

    public double Clamp(double value) => double.Clamp(value, Start, End);

    public Option<ParameterSpan> Overlap(ParameterSpan other) => Validated(double.Max(Start, other.Start), double.Min(End, other.End)).ToOption();

    public Fin<ParameterSpan> Union(ParameterSpan other) => Validated(double.Min(Start, other.Start), double.Max(End, other.End));

    public Fin<(ParameterSpan First, ParameterSpan Second)> Split(double parameter)
        => (Validated(Start, parameter), Validated(parameter, End)).Apply(static (first, second) => (First: first, Second: second)).As();

    public Fin<ParameterSpan> SubSpan(double fromNormalized, double toNormalized) => Validated(At(fromNormalized), At(toNormalized));

    public Fin<Seq<ParameterSpan>> Subdivide(int panels)
        => guard<Error>(panels >= 1 && panels < System.Array.MaxLength, () => new GeometryReason.Cardinality<int>(panels)).ToFin()
            .Bind(_ => {
                Seq<double> knots = toSeq(Generate.LinearSpaced(panels + 1, Start, End)).Strict();
                return knots.Zip(knots.Tail).Traverse(static pair => Validated(pair.First, pair.Second)).As();
            });

    [MethodShape]
    public static Fin<ParameterSpan> Validated(double start, double end)
        => (guard<Error>(double.IsFinite(start) && double.IsFinite(end) && double.IsFinite(end - start), () => new GeometryReason.Range<(double, double)>((start, end))).ToFin(),
            guard<Error>(start < end, () => new GeometryReason.Order<double>(start, end)).ToFin())
            .Apply((_, _) => new ParameterSpan(start, end)).As();
}

public sealed record StationedPolyline {
    private StationedPolyline(Seq<Complex> vertices, Seq<double> stations) => (Vertices, Stations) = (vertices, stations);

    public Seq<Complex> Vertices { get; }

    public Seq<double> Stations { get; }

    public double Length => Stations[^1];

    public (Complex Min, Complex Max) Bounds
        => Vertices.Tail.Fold((Min: Vertices[0], Max: Vertices[0]), static (box, point) => (
            new(double.Min(box.Min.Real, point.Real), double.Min(box.Min.Imaginary, point.Imaginary)),
            new(double.Max(box.Max.Real, point.Real), double.Max(box.Max.Imaginary, point.Imaginary))));

    public StationedPolyline Reversed() => new(Vertices.Rev().Strict(), Stations.Rev().Map(at => Length - at).Strict());

    public static Fin<StationedPolyline> Validated(Seq<Complex> vertices)
        => from finite in guard<Error>(vertices.ForAll(Complex.IsFinite), () => new GeometryReason.Range<Seq<Complex>>(vertices)).ToFin()
           let distinct = (vertices.Head.ToSeq() + vertices.Zip(vertices.Tail)
               .Choose(static pair => pair.First == pair.Second ? None : Some(pair.Second))).Strict()
           from enough in guard<Error>(distinct.Count >= 2, () => new GeometryReason.Cardinality<int>(distinct.Count)).ToFin()
           let stations = distinct.Zip(distinct.Tail, static (start, end) => Complex.Abs(end - start)).Scan(0d, static (at, step) => at + step).Strict()
           from lengths in guard<Error>(double.IsFinite(stations[^1]) && stations.Zip(stations.Tail).ForAll(static pair => pair.First < pair.Second),
               () => new GeometryReason.Range<double>(stations[^1])).ToFin()
           select new StationedPolyline(distinct, stations);

    public Complex At(double distance) => double.Clamp(distance, 0d, Length) switch {
        var clamped when double.IsFinite(clamped) => At(clamped, Lower(clamped)),
        _ => new(double.NaN, double.NaN),
    };

    public Complex TangentAt(double distance) {
        double clamped = double.Clamp(distance, 0d, Length);
        int segment = double.IsFinite(clamped) ? int.Min(Lower(clamped), Vertices.Count - 2) : -1;
        return segment >= 0
            ? (Vertices[segment + 1] - Vertices[segment]) / (Stations[segment + 1] - Stations[segment])
            : new(double.NaN, double.NaN);
    }

    public Option<(double Station, Complex At)> Closest(Complex point)
        => Complex.IsFinite(point) ? Optional(Vertices.Zip(Vertices.Tail).Select((pair, index) => {
            Complex delta = pair.Second - pair.First;
            double length = Stations[index + 1] - Stations[index];
            double portion = double.Clamp(((point - pair.First) / length).Dot(delta / length), 0d, 1d);
            Complex nearest = pair.First + portion * delta;
            return (Station: Stations[index] + portion * length, At: nearest);
        }).MinBy(row => Complex.Abs(row.At - point))) : None;

    public Seq<Complex> Between(double from, double to) => (double.Clamp(from, 0d, Length), double.Clamp(to, 0d, Length)) switch {
        var (first, last) when double.IsNaN(first) || double.IsNaN(last) => [],
        var (first, last) when first < last => Forward(first, last),
        var (first, last) when last < first => Forward(last, first).Rev(),
        var (at, _) when double.IsFinite(at) => Seq(At(at, Lower(at))),
        _ => [],
    };

    public Fin<StationedPolyline> Simplified(double tolerance)
        => guard<Error>(tolerance is >= 0d and < double.PositiveInfinity, () => new GeometryReason.Range<double>(tolerance)).ToFin()
            .Bind(_ => {
                Seq<Complex> Reduce(int start, int end) {
                    Complex a = Vertices[start];
                    Complex b = Vertices[end];
                    Complex chord = b - a;
                    double chordLength = Complex.Abs(chord);
                    (int Index, double Distance) farthest = end - start <= 1
                        ? (start, 0d)
                        : Enumerable.Range(start + 1, end - start - 1)
                            .Select(index => {
                                Complex offset = Vertices[index] - a;
                                double distance = chordLength > 0d
                                    ? double.Abs(chord.Cross(offset)) / chordLength
                                    : Complex.Abs(offset);
                                return (Index: index, Distance: distance);
                            })
                            .MaxBy(static row => row.Distance);
                    return farthest.Distance > tolerance
                        ? Reduce(start, farthest.Index) + Reduce(farthest.Index, end).Tail
                        : [a, b];
                }

                return Validated(Reduce(0, Vertices.Count - 1));
            });

    private Seq<Complex> Forward(double first, double last) {
        int start = Lower(first);
        int end = Lower(last);
        int count = end - start - (Stations[end] == last ? 1 : 0);
        return At(first, start).Cons(Vertices.Skip(start + 1).Take(int.Max(0, count))).Add(At(last, end));
    }

    private Complex At(double distance, int start) => Stations[start] == distance ? Vertices[start]
        : Vertices[start] + (Vertices[start + 1] - Vertices[start]) * ((distance - Stations[start]) / (Stations[start + 1] - Stations[start]));

    private int Lower(double distance) => Stations.AsSpan().BinarySearch(distance) switch {
        >= 0 and var exact => exact,
        var insertion => ~insertion - 1,
    };
}

public closed record Roll {
    public sealed record Line(int Arches) : Roll;
    public sealed record Inside(int Fixed, int Rolling) : Roll;
    public sealed record Outside(int Fixed, int Rolling) : Roll;
}

public closed record AnalyticCurve {
    private AnalyticCurve(Seq<double> joins) => Joins = joins;
    public Seq<double> Joins { get; }
    public abstract Vector3D<double> At(double t);
    public abstract Vector3D<double> Derivative(double t);
    public abstract Vector3D<double> SecondDerivative(double t);

    public double Speed(double t) => Derivative(t).Norm;

    public Option<Vector3D<double>> Tangent(double t)
        => Derivative(t) is var velocity && velocity.Norm is > 0d and < double.PositiveInfinity and var speed
            ? Some(velocity / speed)
            : None;

    public virtual double CurvatureAt(double t) {
        Vector3D<double> velocity = Derivative(t);
        double speed = velocity.Norm;
        return speed switch {
            > 0d and < double.PositiveInfinity => velocity.CrossExact(SecondDerivative(t)).Norm / (speed * speed * speed),
            _ => 0d,
        };
    }

    public virtual double ArcLength(ParameterSpan span, double relativeAccuracy = 1e-10d) {
        Seq<double> stops = span.Start.Cons(Joins.Filter(join => join > span.Start && join < span.End)).Add(span.End).Strict();
        return stops.Zip(stops.Tail).Sum(panel => Integrate.GaussKronrod(Speed, panel.First, panel.Second, relativeAccuracy));
    }

    public double TotalLength(double relativeAccuracy = 1e-10d)
        => ParameterSpan.Validated(Joins[0], Joins[^1]).Map(span => ArcLength(span, relativeAccuracy)).IfFail(0d);

    public Fin<Seq<(double Parameter, Vector3D<double> Point, Vector3D<double> Derivative)>> Sample(
        double chordTolerance, double angularTolerance = double.Pi / 12d, int maxDepth = 12)
        => (guard<Error>(chordTolerance is > 0d and < double.PositiveInfinity, () => new GeometryReason.Range<double>(chordTolerance)).ToFin(),
            guard<Error>(angularTolerance is > 0d and <= double.Pi, () => new GeometryReason.Range<double>(angularTolerance)).ToFin(),
            guard<Error>(maxDepth is >= 1 and <= 20, () => new GeometryReason.Range<int>(maxDepth)).ToFin())
            .Apply(static (_, _, _) => unit).As()
            .Map(_ => {
                double cosLimit = double.Cos(angularTolerance);
                static bool Aligned(Vector3D<double> a, Vector3D<double> b, double limit) {
                    double la = a.Norm;
                    double lb = b.Norm;
                    return !(la is > 0d and < double.PositiveInfinity && lb is > 0d and < double.PositiveInfinity) || a.Dot(in b) >= la * lb * limit;
                }

                Seq<(double Parameter, Vector3D<double> Point, Vector3D<double> Derivative)> Subdivide(
                    double t0, Vector3D<double> p0, Vector3D<double> d0,
                    double t1, Vector3D<double> p1, Vector3D<double> d1, int depth) {
                    double tm = (t0 + t1) / 2d;
                    Vector3D<double> pm = At(tm);
                    Vector3D<double> dm = Derivative(tm);
                    Vector3D<double> chord = p1 - p0;
                    double chordLength = chord.Norm;
                    double deviation = chordLength > 0d
                        ? (pm - (p0 + double.Clamp((pm - p0).Dot(in chord) / (chordLength * chordLength), 0d, 1d) * chord)).Norm
                        : (pm - p0).Norm;
                    bool flat = deviation <= chordTolerance && Aligned(d0, dm, cosLimit) && Aligned(dm, d1, cosLimit);
                    return depth >= maxDepth || (flat && (depth >= 2 || chordLength > chordTolerance))
                        ? [(t1, p1, d1)]
                        : Subdivide(t0, p0, d0, tm, pm, dm, depth + 1) + Subdivide(tm, pm, dm, t1, p1, d1, depth + 1);
                }

                double start = Joins[0];
                return (start, At(start), Derivative(start)).Cons(
                    Joins.Zip(Joins.Tail).Bind(panel => Subdivide(panel.First, At(panel.First), Derivative(panel.First),
                        panel.Second, At(panel.Second), Derivative(panel.Second), 0))).Strict();
            });

    public sealed record Trochoid : AnalyticCurve {
        private readonly double _orbit;
        private readonly double _speed;
        private readonly double _offset;

        private Trochoid(Roll roll, double radius, double arm, double ratio, Seq<double> joins) : base(joins) {
            (Roll, RollingRadius, Arm) = (roll, radius, arm);
            (_orbit, _speed, _offset) = roll is Roll.Inside
                ? (radius * (ratio - 1d), 1d - ratio, -arm)
                : (radius * (ratio + 1d), 1d + ratio, arm);
        }

        public Roll Roll { get; }
        public double RollingRadius { get; }
        public double Arm { get; }

        public override Vector3D<double> At(double t)
            => Planar(Roll is Roll.Line
                ? new Complex(RollingRadius * t, RollingRadius) - Complex.ImaginaryOne * Complex.FromPolarCoordinates(Arm, -t)
                : Complex.FromPolarCoordinates(_orbit, t) - Complex.FromPolarCoordinates(_offset, _speed * t));

        public override Vector3D<double> Derivative(double t)
            => Planar(Roll is Roll.Line
                ? new Complex(RollingRadius, 0d) - Complex.FromPolarCoordinates(Arm, -t)
                : Complex.ImaginaryOne * (Complex.FromPolarCoordinates(_orbit, t) - Complex.FromPolarCoordinates(_offset * _speed, _speed * t)));

        public override Vector3D<double> SecondDerivative(double t)
            => Planar(Roll is Roll.Line
                ? Complex.ImaginaryOne * Complex.FromPolarCoordinates(Arm, -t)
                : -Complex.FromPolarCoordinates(_orbit, t) + Complex.FromPolarCoordinates(_offset * _speed * _speed, _speed * t));

        [MethodShape]
        public static Fin<Trochoid> Validated(Roll roll, double rollingRadius, double arm) {
            (int teeth, int wheel) = roll switch {
                Roll.Line line => (line.Arches, 1),
                Roll.Inside inside => (inside.Fixed, inside.Rolling),
                Roll.Outside outside => (outside.Fixed, outside.Rolling),
            };
            double extent = roll switch {
                Roll.Line => rollingRadius * double.Tau * teeth,
                Roll.Inside => rollingRadius * double.Abs((double)teeth / wheel - 1d),
                Roll.Outside => rollingRadius * ((double)teeth / wheel + 1d),
            } + arm;
            return from valid in (guard<Error>(rollingRadius is > 0d and < double.PositiveInfinity && arm is >= 0d and < double.PositiveInfinity && (wheel < 1 || double.IsFinite(extent)),
                        () => new GeometryReason.Range<(double, double)>((rollingRadius, arm))).ToFin(),
                    guard<Error>(teeth >= 1 && wheel >= 1, () => new GeometryReason.Cardinality<Roll>(roll)).ToFin(),
                    guard<Error>(roll is not Roll.Inside || (teeth != wheel && !(arm == rollingRadius && teeth == 2L * wheel)),
                        () => new GeometryReason.Degenerate<Roll>(roll)).ToFin())
                   .Apply(static (_, _, _) => unit).As()
                   let divisor = Euclid.GreatestCommonDivisor(teeth, wheel)
                   let arches = teeth / divisor
                   from fits in guard<Error>(arches < System.Array.MaxLength, () => new GeometryReason.Cardinality<Roll>(roll)).ToFin()
                   let turns = roll is Roll.Line ? arches : wheel / divisor
                   select new Trochoid(roll, rollingRadius, arm, (double)teeth / wheel, toSeq(Generate.LinearSpaced((int)arches + 1, 0d, double.Tau * turns)));
        }
    }

    public sealed record Harmonic : AnalyticCurve {
        private readonly Vector3D<double> _constant;
        private readonly Seq<(Vector3D<double> Cosine, Vector3D<double> Sine)> _dense;

        private Harmonic(Seq<(int Frequency, Vector3D<double> Cosine, Vector3D<double> Sine)> terms, long divisor)
            : base(Seq(0d, double.Tau / divisor)) {
            Terms = terms;
            _constant = terms.Find(static term => term.Frequency is 0).Map(static term => term.Cosine).IfNone(default(Vector3D<double>));
            Seq<(int Frequency, Vector3D<double> Cosine, Vector3D<double> Sine)> moving = terms.Filter(static term => term.Frequency > 0).Strict();
            int peak = moving.IsEmpty ? 0 : moving.Max(static term => term.Frequency);
            HashMap<int, (Vector3D<double> Cosine, Vector3D<double> Sine)> byFrequency = peak >= 2 && peak <= 2 * moving.Count && peak <= 65_536
                ? toHashMap(moving.Map(static term => (term.Frequency, (term.Cosine, term.Sine))))
                : HashMap<int, (Vector3D<double>, Vector3D<double>)>();
            _dense = byFrequency.IsEmpty
                ? []
                : toSeq(Enumerable.Range(0, peak).Select(offset =>
                    byFrequency.Find(peak - offset).IfNone((default(Vector3D<double>), default(Vector3D<double>))))).Strict();
        }

        public Seq<(int Frequency, Vector3D<double> Cosine, Vector3D<double> Sine)> Terms { get; }

        public override Vector3D<double> At(double t) {
            static Vector3D<double> EvalDense(Vector3D<double> constant, Seq<(Vector3D<double> Cosine, Vector3D<double> Sine)> dense, double angle) {
                (double halfSin, double halfCos) = double.SinCos(angle / 2d);
                double sign = double.Abs(halfCos) >= double.Abs(halfSin) ? 1d : -1d;
                double lambda = sign > 0d ? -4d * halfSin * halfSin : 4d * halfCos * halfCos;
                (_, _, Vector3D<double> dc, Vector3D<double> uc, _, Vector3D<double> us) = dense.Fold(
                    (Sign: sign, Lambda: lambda, DC: default(Vector3D<double>), UC: default(Vector3D<double>), DS: default(Vector3D<double>), US: default(Vector3D<double>)),
                    static (acc, coeff) => {
                        Vector3D<double> nextDc = coeff.Cosine + acc.Sign * acc.DC + acc.Lambda * acc.UC;
                        Vector3D<double> nextDs = coeff.Sine + acc.Sign * acc.DS + acc.Lambda * acc.US;
                        return (acc.Sign, acc.Lambda, nextDc, nextDc + acc.Sign * acc.UC, nextDs, nextDs + acc.Sign * acc.US);
                    });
                return constant + sign * dc + lambda * 0.5d * uc + 2d * halfSin * halfCos * us;
            }

            return _dense.IsEmpty
                ? Terms.Fold((T: t, Sum: default(Vector3D<double>)), static (acc, term) => {
                    (double sin, double cos) = double.SinCos(term.Frequency * acc.T);
                    return (acc.T, acc.Sum + cos * term.Cosine + sin * term.Sine);
                }).Sum
                : EvalDense(_constant, _dense, t);
        }

        public override Vector3D<double> Derivative(double t)
            => Terms.Fold((T: t, Sum: default(Vector3D<double>)), static (acc, term) => {
                (double sin, double cos) = double.SinCos(term.Frequency * acc.T);
                return (acc.T, acc.Sum + term.Frequency * (cos * term.Sine - sin * term.Cosine));
            }).Sum;

        public override Vector3D<double> SecondDerivative(double t)
            => Terms.Fold((T: t, Sum: default(Vector3D<double>)), static (acc, term) => {
                (double sin, double cos) = double.SinCos(term.Frequency * acc.T);
                double factor = -(double)term.Frequency * term.Frequency;
                return (acc.T, acc.Sum + factor * (cos * term.Cosine + sin * term.Sine));
            }).Sum;

        [MethodShape]
        public static Fin<Harmonic> Validated(Seq<(int Frequency, Vector3D<double> Cosine, Vector3D<double> Sine)> terms)
            => from valid in terms.Map(static (term, index) =>
                   guard<Error>(term.Frequency >= 0 && term.Cosine.IsFinite && term.Sine.IsFinite,
                       () => new GeometryReason.Range<(int, Vector3D<double>, Vector3D<double>)>(term, index)).ToFin()).Traverse(identity).As()
               let spectrum = toSeq(terms.AggregateBy(static term => term.Frequency,
                       (Cosine: default(Vector3D<double>), Sine: default(Vector3D<double>)),
                       static (sum, term) => (Cosine: sum.Cosine + term.Cosine, Sine: term.Frequency is 0 ? default : sum.Sine + term.Sine))
                   .Select(static pair => (Frequency: pair.Key, pair.Value.Cosine, pair.Value.Sine))
                   .Where(static term => term.Cosine.IsNonZero || term.Sine.IsNonZero)).Strict()
               from finite in guard<Error>(spectrum.ForAll(static term => term.Cosine.IsFinite && term.Sine.IsFinite),
                   () => new GeometryReason.Range<Seq<(int, Vector3D<double>, Vector3D<double>)>>(spectrum)).ToFin()
               let divisor = spectrum.Fold(0L, static (gcd, term) => Euclid.GreatestCommonDivisor(gcd, term.Frequency))
               from moving in guard<Error>(divisor > 0L, () => new GeometryReason.Degenerate<Seq<(int, Vector3D<double>, Vector3D<double>)>>(terms)).ToFin()
               select new Harmonic(spectrum, divisor);
    }

    public sealed record Superformula : AnalyticCurve {
        private Superformula((int, int) symmetry, (double, double, double) exponents, (double, double) radii, Seq<double> joins) : base(joins)
            => (Symmetry, Exponents, Radii) = (symmetry, exponents, radii);
        public (int Numerator, int Denominator) Symmetry { get; }
        public (double N1, double N2, double N3) Exponents { get; }
        public (double A, double B) Radii { get; }

        public override Vector3D<double> At(double t) {
            (double sin, double cos) = double.SinCos(Symmetry.Numerator * t / (4d * Symmetry.Denominator));
            double reach = double.Pow(double.Abs(cos / Radii.A), Exponents.N2) + double.Pow(double.Abs(sin / Radii.B), Exponents.N3);
            return Planar(Complex.FromPolarCoordinates(double.Pow(reach, -1d / Exponents.N1), t));
        }

        public override Vector3D<double> Derivative(double t) {
            double k = Symmetry.Numerator / (4d * Symmetry.Denominator);
            (double sin, double cos) = double.SinCos(k * t);
            double u = cos / Radii.A;
            double v = sin / Radii.B;
            double au = double.Abs(u);
            double av = double.Abs(v);
            double reach = double.Pow(au, Exponents.N2) + double.Pow(av, Exponents.N3);
            double r = double.Pow(reach, -1d / Exponents.N1);
            double du = -k * sin / Radii.A;
            double dv = k * cos / Radii.B;
            double dReach = (au > 0d ? Exponents.N2 * double.CopySign(double.Pow(au, Exponents.N2 - 1d), u) * du : 0d)
                + (av > 0d ? Exponents.N3 * double.CopySign(double.Pow(av, Exponents.N3 - 1d), v) * dv : 0d);
            double dr = reach > 0d ? -r / (Exponents.N1 * reach) * dReach : 0d;
            (double sinT, double cosT) = double.SinCos(t);
            return Planar(new Complex(dr, r) * new Complex(cosT, sinT));
        }

        public override Vector3D<double> SecondDerivative(double t) {
            const double Step = 1e-6d;
            return (Derivative(t + Step) - Derivative(t - Step)) / (2d * Step);
        }

        [MethodShape]
        public static Fin<Superformula> Validated((int Numerator, int Denominator) symmetry, (double N1, double N2, double N3) exponents, (double A, double B) radii)
            => from valid in (guard<Error>(symmetry is ( >= 1, >= 1), () => new GeometryReason.Cardinality<(int, int)>(symmetry)).ToFin(),
                    guard<Error>(double.IsFinite(exponents.N1) && exponents is (not 0d, > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity),
                        () => new GeometryReason.Range<(double, double, double)>(exponents)).ToFin(),
                    guard<Error>(radii is ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity),
                        () => new GeometryReason.Range<(double, double)>(radii)).ToFin(),
                    guard<Error>(Seq(
                        double.Min(double.Pow(double.Sqrt(0.5d) / radii.A, exponents.N2), double.Pow(double.Sqrt(0.5d) / radii.B, exponents.N3)),
                        double.Pow(radii.A, -exponents.N2) + double.Pow(radii.B, -exponents.N3))
                        .ForAll(reach => double.IsFinite(double.Pow(reach, -1d / exponents.N1))),
                            () => new GeometryReason.Range<((double, double, double), (double, double))>((exponents, radii))).ToFin())
                    .Apply(static (_, _, _, _) => unit).As()
               let step = double.Tau * symmetry.Denominator / symmetry.Numerator
               let count = 2L * symmetry.Numerator / Euclid.GreatestCommonDivisor(symmetry.Numerator, 2L * symmetry.Denominator)
               let odd = exponents.N2 <= 1d
               let even = exponents.N3 <= 1d
               let corners = (odd ? count / 2 : 0L) + (even ? count / 2 - 1 : 0L)
               from fits in guard<Error>(corners <= System.Array.MaxLength - 2, () => new GeometryReason.Cardinality<long>(corners)).ToFin()
               let interior = toSeq(Range(odd ? 1L : 2L, corners, odd && even ? 1L : 2L)).Map(zero => step * zero)
               select new Superformula(symmetry, exponents, radii, Seq(0d) + interior + Seq(step * count));
    }

    public sealed record Intrinsic : AnalyticCurve {
        private readonly Polynomial _curvature;
        private readonly Polynomial _turning;
        private readonly Seq<Complex> _anchors;
        private readonly double _first;
        private readonly double _step;
        private readonly double _relativeAccuracy;
        private readonly Complex _origin;

        private Intrinsic(Polynomial curvature, ParameterSpan length, double relativeAccuracy, int maxAnchors) : base(Seq(length.Start, length.End)) {
            (_curvature, Length, _first, _relativeAccuracy) = (Copied(curvature), length, double.Min(length.Start, 0d), relativeAccuracy);
            _turning = _curvature.Integrate();
            double reach = double.Max(length.End, 0d) - _first;
            double bend = Polynomial.Evaluate(double.Max(-_first, length.End), [.. _curvature.Coefficients.Select(double.Abs)]);
            int turns = (int)double.Clamp(double.Ceiling(bend * reach / double.Tau), 1d, maxAnchors);
            _step = reach / turns;
            _anchors = toSeq(Enumerable.Range(0, turns)).Map(turn => Swept(_first + _step * turn, _first + _step * (turn + 1))).Scan(Complex.Zero, static (sum, chord) => sum + chord).Strict();
            _origin = Reached(0d);
        }

        public Polynomial Curvature => Copied(_curvature);
        public ParameterSpan Length { get; }
        public double SignedCurvatureAt(double t) => _curvature.Evaluate(t);
        public override Vector3D<double> At(double t) => Planar(Reached(t) - _origin);
        public override Vector3D<double> Derivative(double t) => Planar(Complex.FromPolarCoordinates(1d, _turning.Evaluate(t)));
        public override Vector3D<double> SecondDerivative(double t) => Planar(Complex.ImaginaryOne * _curvature.Evaluate(t) * Complex.FromPolarCoordinates(1d, _turning.Evaluate(t)));
        public override double CurvatureAt(double t) => double.Abs(_curvature.Evaluate(t));
        public override double ArcLength(ParameterSpan span, double relativeAccuracy = 1e-10d) => span.Length;

        [MethodShape]
        public static Fin<Intrinsic> Validated(Polynomial curvature, ParameterSpan length, Option<double> relativeAccuracy = default, Option<int> maxAnchors = default)
            => (guard<Error>(curvature.Coefficients.All(double.IsFinite), () => new GeometryReason.Range<Polynomial>(curvature)).ToFin(),
                relativeAccuracy.Match(
                    Some: static value => guard<Error>(value is > 0d and < double.PositiveInfinity, () => new GeometryReason.Range<double>(value)).ToFin().Map(_ => value),
                    None: static () => 1e-10d),
                maxAnchors.Match(
                    Some: static value => guard<Error>(value >= 1, () => new GeometryReason.Range<int>(value)).ToFin().Map(_ => value),
                    None: static () => 1 << 16))
                .Apply((_, accuracy, limit) => new Intrinsic(curvature, length, accuracy, limit)).As();

        private Complex Reached(double t) {
            int anchor = (int)double.Clamp(double.Round((t - _first) / _step, MidpointRounding.ToEven), 0d, _anchors.Count - 1);
            return _anchors[anchor] + Swept(_first + _step * anchor, t);
        }

        private Complex Swept(double start, double end)
            => start == end ? Complex.Zero : ContourIntegrate.GaussKronrod(at => Complex.FromPolarCoordinates(1d, _turning.Evaluate(at)), start, end, _relativeAccuracy);

        private static Polynomial Copied(Polynomial source) => new(source.Coefficients.AsEnumerable()) { VariableName = source.VariableName };
    }

    private static Vector3D<double> Planar(Complex point) => new(point.Real, point.Imaginary, 0d);
}
