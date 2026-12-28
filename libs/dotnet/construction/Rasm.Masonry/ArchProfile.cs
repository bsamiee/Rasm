using System.ComponentModel;
using System.Numerics;
using System.Runtime.CompilerServices;
using MathNet.Numerics;
using MathNet.Numerics.Interpolation;
using MathNet.Numerics.RootFinding;
using Rasm.Geometry.Curves;

namespace Rasm.Masonry;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ArchProfile(
    ProfileLine Line,
    [property: Description("The plain arch around a foiled line, which its beds follow")] Option<ProfileLine> Enclosing = default,
    Option<PlanarCircle> FoilCenters = default) {
    public const double Tolerance = 1e-9;

    public static Complex Foot { get; } = new(-0.5, 0d);

    internal static ArchProfile Of(Seq<ArcTurn> line, Option<Seq<ArcTurn>> enclosing = default, Option<PlanarCircle> foilCenters = default)
        => new(Chained(line), enclosing.Map<ProfileLine>(Chained), foilCenters);

    public ProfileLine Bedding => Enclosing.IfNone(Line);

    public Seq<CircularArc> Arcs => Bedding.Arcs;

    public double Rise => Line.At(1d).Imaginary;

    public bool Foiled => Enclosing.IsSome;

    public bool Pointed => Complex.Abs(Bedding.Normal(1d, left: true) - Bedding.Normal(1d, left: false)) > 2d * Tolerance;

    public double Thickest => ThickestBetween(0d, 2d);

    internal ArchProfile Inclined(double slope)
        => slope is 0d ? this : new(new ProfileLine.Ramp(Line, slope), Enclosing.Map<ProfileLine>(line => new ProfileLine.Ramp(line, slope)));

    internal double ThickestBetween(double from, double to) {
        ProfileLine line = Bedding;
        return line.Level is ProfileLine.Struck { Half: var chain }
            ? 0.98d * double.Min(Limit(chain, from, line.Slope), Limit(chain, 2d - to, -line.Slope))
            : double.PositiveInfinity;

        static double Limit(ArcChain half, double start, double slope)
            => start >= 1d ? double.PositiveInfinity : half.Arcs.Zip(half.Stations)
                .Filter(pair => pair.First.Sweep > 0d && pair.Second > start)
                .Map(pair => slope is 0d ? pair.First.Radius : Radius(pair.First, double.Max(0d, 1d - (pair.Second - start) * half.Length / pair.First.Length), slope))
                .Min(double.PositiveInfinity);

        static double Radius(CircularArc arc, double first, double slope) {
            double angle = arc.Tangent(first).Phase;
            double turn = (1d - first) * arc.Sweep;
            double least = Euclid.Modulus((double.Atan2(2d * slope, slope * slope) + double.Pi) / 2d - angle, double.Pi);
            double stretch = least <= turn ? 2d / (double.Hypot(2d, slope) + double.Abs(slope))
                : double.Min(Stretch(first), Stretch(1d));
            return arc.Radius * stretch * stretch * stretch;

            double Stretch(double at) => Complex.Abs(ProfileLine.Inclined(arc.Tangent(at), slope));
        }
    }

    private static ProfileLine.Struck Chained(Seq<ArcTurn> turns) => new(ArcChain.About(Foot, turns, Tolerance).ThrowIfFail());
}

public closed class ProfileLine {
    private static readonly ConditionalWeakTable<ProfileLine, Lazy<Seq<Complex>>> s_outlines = [];

    private sealed class ArcLength {
        private readonly Func<double, (Complex Point, Complex Tangent)> _at;
        private readonly Func<double, double, double> _between;
        private readonly Lazy<(double[] Positions, double[] Lengths, CubicSpline Station)> _sample;

        public double Total { get; }

        public ArcLength(Func<double, (Complex Point, Complex Tangent)> at, Func<double, double, double>? between = null) {
            (_at, _between) = (at, between ?? ((first, last) => Integrate.GaussKronrod(along => Complex.Abs(at(along).Tangent), first, last)));
            _sample = new(() => {
                double[] positions = Generate.LinearSpaced(33, 0d, 1d);
                Seq<double> points = toSeq(positions);
                double[] lengths = [.. points.Zip(points.Tail).Scan(0d, (length, pair) => length + _between(pair.First, pair.Second))];
                return (positions, lengths, CubicSpline.InterpolatePchipSorted(lengths, positions));
            });
            Total = between?.Invoke(0d, 1d) ?? _sample.Value.Lengths[^1];
        }

        public (Complex Point, Complex Tangent, Option<int> Arc) At(double share) {
            (Complex point, Complex tangent) = _at(share switch {
                <= 0d => 0d,
                >= 1d => 1d,
                _ => Located(share * Total),
            });
            return (point, tangent / Complex.Abs(tangent), None);
        }

        private double Located(double target) {
            (double[] positions, double[] lengths, CubicSpline station) = _sample.Value;
            int index = System.Array.BinarySearch(lengths, target);
            return index >= 0 ? positions[index] : ~index == positions.Length ? 1d : Inverted(~index);

            double Inverted(int high) {
                (double first, double last, double length) = (positions[high - 1], positions[high], target - lengths[high - 1]);
                double Difference(double guess) => _between(first, guess) - length;
                double Corrected(double guess) => double.Clamp(guess - Difference(guess) / Complex.Abs(_at(guess).Tangent), first, last);
                double estimate = Corrected(Corrected(station.Interpolate(target)));
                return double.Abs(Difference(estimate)) <= 1e-13 * Total
                    ? estimate
                    : Brent.FindRoot(guess => Difference(guess) / Total, first, last, accuracy: 1e-13);
            }
        }
    }

    // --- [CASES]

    public sealed class Struck(ArcChain half) : ProfileLine {
        private readonly Lazy<Option<ArcChain>> _whole = new(() => half.Symmetric(Complex.Zero, Complex.ImaginaryOne).ToOption());

        public ArcChain Half { get; } = half;

        public Option<ArcChain> Whole => _whole.Value;

        public override double Length => Half.Length;

        public override Seq<CircularArc> Arcs => Half.Arcs;

        public override Seq<double> Stations => Half.Stations.Filter(static station => station < 1d);

        private protected override (Complex Point, Complex Tangent, Option<int> Arc) HalfAt(double share) {
            (Complex point, Complex tangent, int arc) = Half.Locate(share);
            return (point, tangent, Half.Arcs[arc].IsLine ? None : Some(arc));
        }
    }

    [Description("A flat arc, level where it has no rise")]
    public sealed class Camber(double rise) : ProfileLine {
        private readonly double _turn = 2d * double.Atan(2d * rise);

        public double Rise { get; } = rise;

        public override double Length => Rise is 0d ? -ArchProfile.Foot.Real : (0.25d + Rise * Rise) / (2d * Rise) * _turn;

        private protected override (Complex Point, Complex Tangent, Option<int> Arc) HalfAt(double share) {
            double fromCrown = (1d - share) * Length;
            double half = (1d - share) * _turn / 2d;
            double chord = fromCrown * Trig.Sinc(half / double.Pi);
            return (new(-chord * double.Cos(half), Rise - chord * double.Sin(half)), Complex.FromPolarCoordinates(1d, 2d * half), None);
        }
    }

    public sealed class Catenary(double rise) : ProfileLine {
        private readonly double _hung = Tension(rise);

        public double Rise { get; } = rise;

        public static double LightestRise { get; } = Sag(Brent.FindRoot(static half => half * double.Tanh(half) - 1d, 1d, 2d));

        public override double Length => double.Hypot(Rise, double.Sqrt(Rise) * double.Sqrt(2d * _hung));

        private static double Sag(double half) {
            double sine = double.Sinh(half / 2d);
            return sine * (sine / half);
        }

        private static double Tension(double rise) {
            double target = double.Log(rise);
            double high = double.Max(2d, target + double.Log(double.Max(2d, target)) + 4d);
            return -ArchProfile.Foot.Real / Brent.FindRoot(
                half => 2d * double.Log(double.Sinh(half / 2d)) - double.Log(half) - target,
                1e-6, high, accuracy: 1e-12);
        }

        private protected override (Complex Point, Complex Tangent, Option<int> Arc) HalfAt(double share) {
            double fromCrown = (1d - share) * Length;
            double sag = fromCrown * (fromCrown / (double.Hypot(_hung, fromCrown) + _hung));
            double ratio = fromCrown / _hung;
            double abscissa = double.IsFinite(ratio) ? double.Asinh(ratio) : double.Log(fromCrown) + double.Log(2d / _hung);
            Complex tangent = new(_hung, fromCrown);
            return (share is 0d ? ArchProfile.Foot : new(-_hung * abscissa, Rise - sag), tangent / Complex.Abs(tangent), None);
        }
    }

    public sealed class Parabola(double rise) : ProfileLine {
        private readonly ArcLength _measure = new(
            along => {
                double x = 1d - along;
                return (new(-x / 2d, rise * (1d - x) * (1d + x)), new(0.5d, 2d * rise * x));
            },
            (first, last) => Reach(rise, 1d - first) - Reach(rise, 1d - last));

        public double Rise { get; } = rise;

        public override double Length => _measure.Total;

        private static double Reach(double rise, double x) {
            double slope = 4d * rise;
            return (x * double.Hypot(1d, slope * x) + double.Asinh(slope * x) / slope) / 4d;
        }

        private protected override (Complex Point, Complex Tangent, Option<int> Arc) HalfAt(double share) => _measure.At(share);
    }

    [Description("An ellipse that stands plumb on the foot. With its center past the crown, its two halves meet in a point")]
    public sealed class Ellipse : ProfileLine {
        private readonly ArcLength _measure;

        public double Rise { get; }

        public double Center { get; }

        public double HalfWidth { get; }

        public double HalfHeight { get; }

        [Description("Angle a half turns from its foot to the crown")]
        public double Turn { get; }

        public Ellipse(double rise, double center = 0d) {
            (Rise, Center, HalfWidth) = (rise, center, center - ArchProfile.Foot.Real);
            Turn = double.Acos(Center / HalfWidth);
            HalfHeight = rise / double.Sin(Turn);
            _measure = new(
                along => {
                    (double sine, double cosine) = double.SinCos(along * Turn);
                    return (new(Center - HalfWidth * cosine, HalfHeight * sine), new Complex(HalfWidth * sine, HalfHeight * cosine) * Turn);
                },
                (rise, center) is (0.5, 0d) ? static (first, last) => (last - first) * (double.Pi / 4d) : null);
        }

        public override double Length => _measure.Total;

        private protected override (Complex Point, Complex Tangent, Option<int> Arc) HalfAt(double share) => _measure.At(share);
    }

    // --- [STATIONS]

    public sealed class Ramp : ProfileLine {
        private readonly Lazy<(Func<double, double> Left, Func<double, double> Right)> _lengths;

        internal Ramp(ProfileLine level, double slope) {
            (Level, Slope) = (level, slope);
            _lengths = new(() => (Measure(slope), Measure(-slope)));
        }

        public override ProfileLine Level { get; }
        public override double Slope { get; }
        public override Seq<double> Stations => Level.Stations;
        public override double Length => _lengths.Value.Left(1d);
        public override double TotalLength => Length + _lengths.Value.Right(1d);

        private protected override (Complex Point, Complex Tangent, Option<int> Arc) HalfAt(double share) => Level.HalfAt(share);

        internal override double Measured(double share, bool left) => (left ? _lengths.Value.Left : _lengths.Value.Right)(share);

        private Func<double, double> Measure(double slope) {
            Seq<double> cuts = Broken(0d, 1d, Stations);
            Seq<(double Start, double End, CubicSpline Speed)> parts = cuts.Zip(cuts.Tail).Map(pair => {
                double[] at = Generate.LinearSpacedMap(257, 0d, double.Pi, angle => double.Lerp(pair.First, pair.Second, (1d - double.Cos(angle)) / 2d));
                double Speed(double t) => Level.Length * Complex.Abs(Inclined(Level.HalfAt(t).Tangent, slope));
                double[] speed = [.. at.Select(t => Speed(double.Clamp(t, double.BitIncrement(pair.First), double.BitDecrement(pair.Second))))];
                return (pair.First, pair.Second, CubicSpline.InterpolateNaturalSorted(at, speed));
            }).Strict();
            return share => parts.Sum(part => share <= part.Start ? 0d : part.Speed.Integrate(double.Min(share, part.End)));
        }
    }

    public virtual ProfileLine Level => this;
    public virtual double Slope => 0d;

    [Description("Length from the left foot to the crown")]
    public abstract double Length { get; }
    public virtual double TotalLength => 2d * Length;

    internal virtual double Measured(double share, bool left) => share * Length;

    public virtual Seq<CircularArc> Arcs => [];

    public virtual Seq<double> Stations => [];

    private protected abstract (Complex Point, Complex Tangent, Option<int> Arc) HalfAt(double share);

    internal static Complex Inclined(Complex point, double slope) => new(point.Real, point.Imaginary + slope * point.Real);

    internal Complex Normal(double share, bool left) => Side(share, left).Outward;

    internal (Complex Point, Complex Outward, Option<int> Arc) Side(double share, bool left) {
        (Complex point, Complex tangent, Option<int> arc) = HalfAt(share);
        Complex direction = Inclined(left ? tangent : Complex.Conjugate(tangent), Slope);
        return (Inclined(left ? point : -Complex.Conjugate(point), Slope),
            Complex.ImaginaryOne * (Slope is 0d ? direction : direction / Complex.Abs(direction)), Slope is 0d ? arc : None);
    }

    public (Complex Point, Complex Outward, Option<int> Arc) Bed(double along) => along <= 1d ? Side(along, left: true) : Side(2d - along, left: false);

    public Complex At(double along) => Bed(along).Point;

    public Complex Outward(double along) => Bed(along).Outward;

    public static Seq<double> Sampling(double from, double to, params Seq<ProfileLine> profiles) {
        int count = int.Max(2, (int)double.Ceiling(double.Abs(to - from) * 72d)) + 1;
        double direction = double.CopySign(1d, to - from);
        double step = (to - from) / (count - 1);
        Seq<double> stations = profiles.Bind(static profile => {
            Seq<double> cuts = profile.Stations.Add(1d);
            return cuts + 0d.Cons(cuts).Zip(cuts, static (start, end) => (start + end) / 2d);
        });
        return toSeq(Generate.LinearSpaced(count, from, to)
            .Concat(stations.Add(1d).Concat(stations.Map(static station => 2d - station))
                .Where(station => direction * from < direction * station && direction * station < direction * to
                    && double.Abs(double.Ieee754Remainder(station - from, step)) > ArchProfile.Tolerance))
            .Distinct().OrderBy(station => direction * station)).Strict();
    }

    internal static Seq<double> Broken(double from, double to, Seq<double> breaks) {
        double direction = double.CopySign(1d, to - from);
        return from.Cons(toSeq(breaks.Filter(at => direction * (at - from) > ArchProfile.Tolerance && direction * (to - at) > ArchProfile.Tolerance)
            .OrderBy(at => direction * at))).Add(to).Strict();
    }

    [Description("The line between two stations as straight and circular sides that follow it to the tolerance")]
    public Seq<ArcVertex> Traced(double from, double to, double tolerance)
        => ArcPolygon.Traced(At, Broken(from, to, Stations.Add(1d) + Stations.Map(static station => 2d - station)), tolerance);

    [Description("Clear opening under the line, down to a floor")]
    public ArcPolygon Opening(double tolerance, double floor = 0d) {
        double sill = Floor(floor);
        return new(Seq(At(0d), At(2d)).Filter(foot => foot.Imaginary > sill + ArchProfile.Tolerance)
            .Map(foot => new ArcVertex(new(foot.Real, sill))) + Traced(2d, 0d, tolerance));
    }

    internal double Floor(double floor) => double.Min(floor, -double.Abs(Slope) / 2d);

    public Seq<Complex> Sampled(double from = 0d, double to = 2d)
        => (from, to) is (0d, 2d)
            ? s_outlines.GetValue(this, static line => new(() => Sampling(0d, 2d, line).Map(line.At).Strict())).Value
            : Sampling(from, to, this).Map(At).Strict();
}
