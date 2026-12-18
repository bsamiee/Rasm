using System.Numerics;
using MathNet.Numerics;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class ParameterSpan {
    public double Start { get; }
    public double End { get; }
    public double Length => End - Start;

    [MethodShape]
    public static Fin<ParameterSpan> Validated(double start, double end)
        => (guard<Error>(double.IsFinite(start) && double.IsFinite(end) && double.IsFinite(end - start), () => new GeometryError.Range<(double, double)>((start, end))).ToFin(),
         guard<Error>(start < end, () => new GeometryError.Order<double>(start, end)).ToFin())
            .Apply((_, _) => new ParameterSpan(start, end)).As();
}

public sealed class StationedPolyline {
    private readonly Seq<double> _stations;

    private StationedPolyline(Seq<Complex> vertices, Seq<double> stations) => (Vertices, _stations) = (vertices, stations);

    public Seq<Complex> Vertices { get; }

    public double Length => _stations[^1];

    public static Fin<StationedPolyline> Validated(Seq<Complex> vertices)
        => from finite in guard<Error>(vertices.ForAll(Complex.IsFinite), () => new GeometryError.Range<Seq<Complex>>(vertices)).ToFin()
           let distinct = (vertices.Head.ToSeq() + vertices.Zip(vertices.Tail)
               .Choose(static pair => pair.First == pair.Second ? None : Some(pair.Second))).Strict()
           from enough in guard<Error>(distinct.Count >= 2, () => new GeometryError.Cardinality<int>(distinct.Count)).ToFin()
           let stations = distinct.Zip(distinct.Tail, static (start, end) => Complex.Abs(end - start)).Scan(0d, static (at, step) => at + step).Strict()
           from lengths in guard<Error>(double.IsFinite(stations[^1]) && stations.Zip(stations.Tail).ForAll(static pair => pair.First < pair.Second),
               () => new GeometryError.Range<double>(stations[^1])).ToFin()
           select new StationedPolyline(distinct, stations);

    public Option<(double Station, Complex At)> Closest(Complex point)
        => Complex.IsFinite(point) ? Optional(Vertices.Zip(Vertices.Tail).Select((pair, index) => {
            Complex delta = pair.Second - pair.First;
            double length = _stations[index + 1] - _stations[index];
            double portion = double.Clamp(((point - pair.First) / length * Complex.Conjugate(delta / length)).Real, 0d, 1d);
            Complex nearest = pair.First + portion * delta;
            return (Station: _stations[index] + portion * length, At: nearest);
        }).MinBy(row => Complex.Abs(row.At - point))) : None;

    public Seq<Complex> Between(double from, double to) => (double.Clamp(from, 0d, Length), double.Clamp(to, 0d, Length)) switch {
        var (first, last) when double.IsNaN(first) || double.IsNaN(last) => [],
        var (first, last) when first < last => Forward(first, last),
        var (first, last) when last < first => Forward(last, first).Rev(),
        var (at, _) when double.IsFinite(at) => Seq(At(at, Lower(at))),
        _ => [],
    };

    private Seq<Complex> Forward(double first, double last) {
        int start = Lower(first);
        int end = Lower(last);
        int count = end - start - (_stations[end] == last ? 1 : 0);
        return At(first, start).Cons(Vertices.Skip(start + 1).Take(int.Max(0, count))).Add(At(last, end));
    }

    private Complex At(double distance, int start) => _stations[start] == distance ? Vertices[start]
        : Vertices[start] + (Vertices[start + 1] - Vertices[start]) * ((distance - _stations[start]) / (_stations[start + 1] - _stations[start]));

    private int Lower(double distance) => _stations.AsSpan().BinarySearch(distance) switch {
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
                        () => new GeometryError.Range<(double, double)>((rollingRadius, arm))).ToFin(),
                    guard<Error>(teeth >= 1 && wheel >= 1, () => new GeometryError.Cardinality<Roll>(roll)).ToFin(),
                    guard<Error>(roll is not Roll.Inside || (teeth != wheel && !(arm == rollingRadius && teeth == 2L * wheel)),
                        () => new GeometryError.Degenerate<Roll>(roll)).ToFin())
                   .Apply(static (_, _, _) => unit).As()
                   let divisor = Euclid.GreatestCommonDivisor(teeth, wheel)
                   let arches = teeth / divisor
                   from fits in guard<Error>(arches < System.Array.MaxLength, () => new GeometryError.Cardinality<Roll>(roll)).ToFin()
                   let turns = roll is Roll.Line ? arches : wheel / divisor
                   select new Trochoid(roll, rollingRadius, arm, (double)teeth / wheel, toSeq(Generate.LinearSpaced((int)arches + 1, 0d, double.Tau * turns)));
        }
    }

    public sealed record Harmonic : AnalyticCurve {
        private Harmonic(Seq<(int Frequency, Vector3D<double> Cosine, Vector3D<double> Sine)> terms, long divisor)
            : base(Seq(0d, double.Tau / divisor)) => Terms = terms;

        public Seq<(int Frequency, Vector3D<double> Cosine, Vector3D<double> Sine)> Terms { get; }

        public override Vector3D<double> At(double t)
            => Terms.Fold(default(Vector3D<double>), (sum, term) => {
                (double sin, double cos) = double.SinCos(term.Frequency * t);
                return sum + cos * term.Cosine + sin * term.Sine;
            });

        [MethodShape]
        public static Fin<Harmonic> Validated(Seq<(int Frequency, Vector3D<double> Cosine, Vector3D<double> Sine)> terms)
            => from valid in terms.Map(static (term, index) =>
                   guard<Error>(term.Frequency >= 0 && term.Cosine.IsFinite && term.Sine.IsFinite,
                       () => new GeometryError.Range<(int, Vector3D<double>, Vector3D<double>)>(term, index)).ToFin()).Traverse(identity).As()
               let spectrum = toSeq(terms.AggregateBy(static term => term.Frequency,
                       (Cosine: default(Vector3D<double>), Sine: default(Vector3D<double>)),
                       static (sum, term) => (Cosine: sum.Cosine + term.Cosine, Sine: term.Frequency is 0 ? default : sum.Sine + term.Sine))
                   .Select(static pair => (Frequency: pair.Key, pair.Value.Cosine, pair.Value.Sine))
                   .Where(static term => term.Cosine.IsNonZero || term.Sine.IsNonZero)).Strict()
               from finite in guard<Error>(spectrum.ForAll(static term => term.Cosine.IsFinite && term.Sine.IsFinite),
                   () => new GeometryError.Range<Seq<(int, Vector3D<double>, Vector3D<double>)>>(spectrum)).ToFin()
               let divisor = spectrum.Fold(0L, static (gcd, term) => Euclid.GreatestCommonDivisor(gcd, term.Frequency))
               from moving in guard<Error>(divisor > 0L, () => new GeometryError.Degenerate<Seq<(int, Vector3D<double>, Vector3D<double>)>>(terms)).ToFin()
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

        [MethodShape]
        public static Fin<Superformula> Validated((int Numerator, int Denominator) symmetry, (double N1, double N2, double N3) exponents, (double A, double B) radii)
            => from valid in (guard<Error>(symmetry is ( >= 1, >= 1), () => new GeometryError.Cardinality<(int, int)>(symmetry)).ToFin(),
                    guard<Error>(double.IsFinite(exponents.N1) && exponents is (not 0d, > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity),
                        () => new GeometryError.Range<(double, double, double)>(exponents)).ToFin(),
                    guard<Error>(radii is ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity),
                        () => new GeometryError.Range<(double, double)>(radii)).ToFin(),
                    guard<Error>(Seq(
                        double.Min(double.Pow(double.Sqrt(0.5d) / radii.A, exponents.N2), double.Pow(double.Sqrt(0.5d) / radii.B, exponents.N3)),
                        double.Pow(radii.A, -exponents.N2) + double.Pow(radii.B, -exponents.N3))
                        .ForAll(reach => double.IsFinite(double.Pow(reach, -1d / exponents.N1))),
                            () => new GeometryError.Range<((double, double, double), (double, double))>((exponents, radii))).ToFin())
                    .Apply(static (_, _, _, _) => unit).As()
               let step = double.Tau * symmetry.Denominator / symmetry.Numerator
               let count = 2L * symmetry.Numerator / Euclid.GreatestCommonDivisor(symmetry.Numerator, 2L * symmetry.Denominator)
               let odd = exponents.N2 <= 1d
               let even = exponents.N3 <= 1d
               let corners = (odd ? count / 2 : 0L) + (even ? count / 2 - 1 : 0L)
               from fits in guard<Error>(corners <= System.Array.MaxLength - 2, () => new GeometryError.Cardinality<long>(corners)).ToFin()
               let interior = toSeq(Range(odd ? 1L : 2L, corners, odd && even ? 1L : 2L)).Map(zero => step * zero)
               select new Superformula(symmetry, exponents, radii, Seq(0d) + interior + Seq(step * count));
    }

    public sealed record Intrinsic : AnalyticCurve {
        private readonly Polynomial _curvature;
        private readonly Polynomial _turning;
        private readonly Seq<Complex> _anchors;
        private readonly double _first;
        private readonly double _step;
        private readonly Complex _origin;
        private Intrinsic(Polynomial curvature, ParameterSpan length) : base(Seq(length.Start, length.End)) {
            (_curvature, Length, _first) = (Copied(curvature), length, double.Min(length.Start, 0d));
            _turning = _curvature.Integrate();
            double reach = double.Max(length.End, 0d) - _first;
            double bend = Polynomial.Evaluate(double.Max(-_first, length.End), [.. _curvature.Coefficients.Select(double.Abs)]);
            int turns = (int)double.Clamp(double.Ceiling(bend * reach / double.Tau), 1d, 1 << 16);
            _step = reach / turns;
            _anchors = toSeq(Enumerable.Range(0, turns)).Map(turn => Swept(_first + _step * turn, _first + _step * (turn + 1))).Scan(Complex.Zero, static (sum, chord) => sum + chord).Strict();
            _origin = Reached(0d);
        }
        public Polynomial Curvature => Copied(_curvature);
        public ParameterSpan Length { get; }
        public override Vector3D<double> At(double t) => Planar(Reached(t) - _origin);

        [MethodShape]
        public static Fin<Intrinsic> Validated(Polynomial curvature, ParameterSpan length)
            => guard<Error>(curvature.Coefficients.All(double.IsFinite), () => new GeometryError.Range<Polynomial>(curvature)).ToFin().Map(_ => new Intrinsic(curvature, length));

        private Complex Reached(double t) {
            int anchor = (int)double.Clamp(double.Round((t - _first) / _step, MidpointRounding.ToEven), 0d, _anchors.Count - 1);
            return _anchors[anchor] + Swept(_first + _step * anchor, t);
        }

        private Complex Swept(double start, double end) => ContourIntegrate.GaussKronrod(at => Complex.FromPolarCoordinates(1d, _turning.Evaluate(at)), start, end);

        private static Polynomial Copied(Polynomial source) => new(source.Coefficients.AsEnumerable()) { VariableName = source.VariableName };
    }

    private static Vector3D<double> Planar(Complex point) => new(point.Real, point.Imaginary, 0d);
}
