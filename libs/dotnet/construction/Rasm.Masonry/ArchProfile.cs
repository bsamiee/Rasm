using System.Numerics;
using MathNet.Numerics;
using MathNet.Numerics.Interpolation;
using MathNet.Numerics.RootFinding;
using Rasm.Geometry;
using Rasm.Geometry.Curves;

namespace Rasm.Masonry;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ArchProfile(
    ProfileLine Line,
    Option<ProfileLine> Enclosing = default,
    Option<PlanarCircle> FoilCenters = default) {
    public const double Tolerance = 1e-9;

    public static Complex Foot { get; } = new(-0.5, 0d);

    public ProfileLine Bedding => Enclosing.IfNone(Line);
    public Seq<CircularArc> Arcs => Bedding.Arcs;
    public double Rise => Line.At(1d).Imaginary;
    public bool Foiled => Enclosing.IsSome;
    public bool Pointed => Complex.Abs(Bedding.Normal(1d, left: true) - Bedding.Normal(1d, left: false)) > 2d * Tolerance;
    public double Thickest => ThickestBetween(0d, 2d);

    internal static ArchProfile Of(Seq<ArcTurn> line, Option<Seq<ArcTurn>> enclosing = default, Option<PlanarCircle> foilCenters = default)
        => new(Chained(line), enclosing.Map<ProfileLine>(Chained), foilCenters);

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
    private sealed class ArcLength(Func<double, (Complex Point, Complex Tangent)> at, Func<double, double>? reached = null) {
        private readonly Lazy<Func<double, double>> _distance = new(() => {
            double Speed(double along) => Complex.Abs(at(along).Tangent);
            return reached ?? Integrated(0d, 1d, along => Speed(along),
                (from, to) => Integrate.GaussKronrod(Speed, from, to, 1e-13), 1e-12)(static length => length.Real).Interpolate;
        });

        public double Total => _distance.Value(1d);
        public (Func<double, double> Parameter, Func<double, Complex> Velocity) Motion => (Parameter, along => at(along).Tangent);

        public (Complex Point, Complex Tangent, Option<int> Arc) At(double share) {
            (Complex point, Complex tangent) = at(Parameter(share));
            return (point, tangent / Complex.Abs(tangent), None);
        }

        private double Parameter(double share) {
            double target = share * Total;
            return share <= 0d ? 0d : share >= 1d ? 1d : Brent.FindRoot(along => _distance.Value(along) - target, 0d, 1d, accuracy: 1e-13);
        }
    }

    public sealed class Struck(ArcChain half) : ProfileLine {
        private readonly Lazy<Option<ArcChain>> _whole = new(() => half.Symmetric(Complex.Zero, Complex.ImaginaryOne).ToOption());

        public ArcChain Half { get; } = half;

        public Option<ArcChain> Whole => _whole.Value;
        public override Fin<ParametricCurve> Curve()
            => Whole.Match(
                Some: static chain => ParametricCurve.Spline.Arcs(chain).Map<ParametricCurve>(static spline => spline),
                None: () => ParametricCurve.Spline.Arcs(Half).Bind(static curve => curve.Symmetric(default, new(1d, 0d, 0d), ArchProfile.Tolerance))
                    .Map<ParametricCurve>(static joined => joined));

        public override double Length => Half.Length;
        public override Seq<CircularArc> Arcs => Half.Arcs;
        public override Seq<double> Stations => Half.Stations.Filter(static station => station < 1d);

        private protected override (Complex Point, Complex Tangent, Option<int> Arc) HalfAt(double share) {
            (Complex point, Complex tangent, int arc) = Half.Locate(share);
            return (point, tangent, Half.Arcs[arc].IsLine ? None : Some(arc));
        }
    }

    public sealed class Camber(double rise) : ProfileLine {
        private readonly double _turn = 2d * double.Atan(2d * rise);

        public double Rise { get; } = rise;

        public override Fin<ParametricCurve> Curve() {
            double rho = (1d - 4d * Rise * Rise) / 2d;
            return (Rise is 0d ? ParametricCurve.Spline.Polyline([ArchProfile.Foot.Raised, (-ArchProfile.Foot).Raised])
                : rho > 0d ? ParametricCurve.Spline.Conic(ArchProfile.Foot.Raised, new(0d, Rise / rho, 0d), (-ArchProfile.Foot).Raised, rho)
                : ArcChain.Validated([CircularArc.Between(ArchProfile.Foot, -ArchProfile.Foot, -2d * Rise)], ArchProfile.Tolerance).Bind(ParametricCurve.Spline.Arcs))
                .Map<ParametricCurve>(static spline => spline);
        }

        public override double Length => Rise is 0d ? -ArchProfile.Foot.Real : (0.25d + Rise * Rise) / (2d * Rise) * _turn;

        private protected override (Complex Point, Complex Tangent, Option<int> Arc) HalfAt(double share) {
            double fromCrown = (1d - share) * Length;
            double half = (1d - share) * _turn / 2d;
            double chord = fromCrown * Trig.Sinc(half / double.Pi);
            return (new(-chord * double.Cos(half), Rise - chord * double.Sin(half)), Complex.FromPolarCoordinates(1d, 2d * half), None);
        }
    }

    public sealed class Catenary(double rise) : ProfileLine {
        public static double LightestRise { get; } = Sag(Brent.FindRoot(static half => half * double.Tanh(half) - 1d, 1d, 2d));

        private readonly double _hung = Tension(rise);

        public double Rise { get; } = rise;

        public override Fin<ParametricCurve> Curve()
            => ParameterSpan.Validated(ArchProfile.Foot.Real, -ArchProfile.Foot.Real).Map<ParametricCurve>(domain => new ParametricCurve.Function(x => {
                DDScalar1<double> sine = DDScalar1<double>.Sinh(x / (2d * _hung));
                return new(x, Rise - 2d * _hung * sine * sine, DDScalar1<double>.Zero);
            }, domain));

        public override double Length => double.Hypot(Rise, double.Sqrt(Rise) * double.Sqrt(2d * _hung));

        private protected override (Complex Point, Complex Tangent, Option<int> Arc) HalfAt(double share) {
            double fromCrown = (1d - share) * Length;
            double sag = fromCrown * (fromCrown / (double.Hypot(_hung, fromCrown) + _hung));
            double ratio = fromCrown / _hung;
            double abscissa = double.IsFinite(ratio) ? double.Asinh(ratio) : double.Log(fromCrown) + double.Log(2d / _hung);
            Complex tangent = new(_hung, fromCrown);
            return (share is 0d ? ArchProfile.Foot : new(-_hung * abscissa, Rise - sag), tangent / Complex.Abs(tangent), None);
        }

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
    }

    public sealed class Parabola(double rise) : ProfileLine {
        private readonly ArcLength _measure = new(
            along => {
                double x = 1d - along;
                return (new(-x / 2d, rise * (1d - x) * (1d + x)), new(0.5d, 2d * rise * x));
            },
            along => Reach(rise, 1d) - Reach(rise, 1d - along));

        public double Rise { get; } = rise;

        public override Fin<ParametricCurve> Curve()
            => ParametricCurve.Spline.Conic(ArchProfile.Foot.Raised, new(0d, 2d * Rise, 0d), (-ArchProfile.Foot).Raised, 0.5d)
                .Map<ParametricCurve>(static spline => spline);

        public override double Length => _measure.Total;
        private protected override (Func<double, double> Parameter, Func<double, Complex> Velocity) Motion => _measure.Motion;

        private protected override (Complex Point, Complex Tangent, Option<int> Arc) HalfAt(double share) => _measure.At(share);

        private static double Reach(double rise, double x) {
            double slope = 4d * rise;
            return (x * double.Hypot(1d, slope * x) + double.Asinh(slope * x) / slope) / 4d;
        }
    }

    public sealed class Ellipse : ProfileLine {
        private readonly ArcLength _measure;

        public double Rise { get; }
        public double Center { get; }
        public double HalfWidth { get; }
        public double HalfHeight { get; }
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
                (rise, center) is (0.5, 0d) ? static along => along * (double.Pi / 4d) : null);
        }

        public override Fin<ParametricCurve> Curve()
            => from angle in ParameterSpan.Validated(0d, Center is 0d ? double.Pi : Turn)
               from arc in ParametricCurve.Spline.Ellipse(new(Center, 0d, 0d), new(-HalfWidth, 0d, 0d), new(0d, HalfHeight, 0d), angle)
               from whole in Center is 0d ? arc
                   : arc.Symmetric(default, new(1d, 0d, 0d), ArchProfile.Tolerance).Map<ParametricCurve>(static joined => joined)
               select whole;

        public override double Length => _measure.Total;
        private protected override (Func<double, double> Parameter, Func<double, Complex> Velocity) Motion => _measure.Motion;

        private protected override (Complex Point, Complex Tangent, Option<int> Arc) HalfAt(double share) => _measure.At(share);
    }

    public sealed class Ramp : ProfileLine {
        private readonly Lazy<Seq<(double Start, double End, CubicSpline Left, CubicSpline Right)>> _panels;

        internal Ramp(ProfileLine level, double slope) {
            (Level, Slope) = (level, slope);
            _panels = new(() => {
                Seq<double> cuts = Broken(0d, 1d, Stations);
                return cuts.Zip(cuts.Tail, Panel).Strict();
            });
        }

        public override Fin<ParametricCurve> Curve()
            => from level in Level.Curve()
               from shear in AffineMap.Validated(new(1d, Slope, 0d), new(0d, 1d, 0d), new(0d, 0d, 1d), default)
               select (ParametricCurve)new ParametricCurve.Transformed(level, shear);

        public override ProfileLine Level { get; }
        public override double Slope { get; }
        public override Seq<double> Stations => Level.Stations;
        public override double Length => Measured(1d, left: true);
        public override double TotalLength => Length + Measured(1d, left: false);

        internal override double Measured(double share, bool left)
            => _panels.Value.Sum(part => share <= part.Start ? 0d : (left ? part.Left : part.Right).Interpolate(double.Min(share, part.End)));

        private (double Start, double End, CubicSpline Left, CubicSpline Right) Panel(double start, double end) {
            (Func<double, double> parameter, Func<double, Complex> velocity) = Level.Motion;
            Func<Func<Complex, double>, CubicSpline> lengths = Integrated(start, end, share => Level.Length * Speeds(Level.HalfAt(share).Tangent),
                (from, to) => ContourIntegrate.GaussKronrod(at => Speeds(velocity(at)), parameter(from), parameter(to), ArchProfile.Tolerance),
                ArchProfile.Tolerance);
            return (start, end, lengths(static pair => pair.Real), lengths(static pair => pair.Imaginary));

            Complex Speeds(Complex tangent) => new(Complex.Abs(Inclined(tangent, Slope)), Complex.Abs(Inclined(tangent, -Slope)));
        }

        private protected override (Complex Point, Complex Tangent, Option<int> Arc) HalfAt(double share) => Level.HalfAt(share);
    }

    private static Func<Func<Complex, double>, CubicSpline> Integrated(double start, double end,
        Func<double, Complex> speed, Func<double, double, Complex> between, double tolerance) {
        Complex total = between(start, end);
        double left = tolerance * double.Max(1d, total.Real);
        double right = tolerance * double.Max(1d, total.Imaginary);
        Complex initial = speed(double.BitIncrement(start));
        Seq<(double At, Complex Length, Complex Speed)> knots = (At: start, Length: Complex.Zero, Speed: initial).Cons(
            Refined((start, Complex.Zero, initial), (end, total, speed(double.BitDecrement(end))))).Strict();
        double[] stations = [.. knots.Map(static knot => knot.At)];
        return side => CubicSpline.InterpolateHermiteSorted(stations, [.. knots.Map(knot => side(knot.Length))], [.. knots.Map(knot => side(knot.Speed))]);

        Seq<(double At, Complex Length, Complex Speed)> Refined((double At, Complex Length, Complex Speed) first, (double At, Complex Length, Complex Speed) last) {
            double width = last.At - first.At;
            double middle = double.Lerp(first.At, last.At, 0.5d);
            Complex reached = first.Length + between(first.At, middle);
            Complex rate = speed(middle);
            Complex offset = (first.Length + last.Length) / 2d + width * (first.Speed - last.Speed) / 8d - reached;
            Complex change = 1.5d * (last.Length - first.Length) - width * (rate + (first.Speed + last.Speed) / 4d);
            return width > tolerance && (Outside(offset) || Outside(change))
                ? Refined(first, (middle, reached, rate)) + Refined((middle, reached, rate), last) : [last];
        }

        bool Outside(Complex error) => double.Abs(error.Real) > left || double.Abs(error.Imaginary) > right;
    }

    private readonly Lazy<Seq<Complex>> _outline;

    private ProfileLine() => _outline = new(() => Sampling(0d, 2d, this).Map(At).Strict());

    public abstract Fin<ParametricCurve> Curve();
    public virtual ProfileLine Level => this;
    public virtual double Slope => 0d;
    public abstract double Length { get; }
    public virtual double TotalLength => 2d * Length;
    public virtual Seq<CircularArc> Arcs => [];
    public virtual Seq<double> Stations => [];

    // --- [POSITIONS]

    public (Complex Point, Complex Outward, Option<int> Arc) Bed(double along) => along <= 1d ? Side(along, left: true) : Side(2d - along, left: false);
    public Complex At(double along) => Bed(along).Point;
    public Complex Outward(double along) => Bed(along).Outward;

    internal (Complex Point, Complex Outward, Option<int> Arc) Side(double share, bool left) {
        (Complex point, Complex tangent, Option<int> arc) = HalfAt(share);
        Complex direction = Inclined(left ? tangent : Complex.Conjugate(tangent), Slope);
        return (Inclined(left ? point : -Complex.Conjugate(point), Slope),
            Complex.ImaginaryOne * (Slope is 0d ? direction : direction / Complex.Abs(direction)), Slope is 0d ? arc : None);
    }

    internal Complex Normal(double share, bool left) => Side(share, left).Outward;
    internal static Complex Inclined(Complex point, double slope) => new(point.Real, point.Imaginary + slope * point.Real);
    internal virtual double Measured(double share, bool left) => share * Length;
    private protected virtual (Func<double, double> Parameter, Func<double, Complex> Velocity) Motion => (identity, share => Length * HalfAt(share).Tangent);
    private protected abstract (Complex Point, Complex Tangent, Option<int> Arc) HalfAt(double share);

    // --- [OUTLINES]

    public Seq<Complex> Sampled(double from = 0d, double to = 2d, double tolerance = RingSection.Drawn)
        => (from, to, tolerance) is (0d, 2d, RingSection.Drawn) ? _outline.Value : Sampling(from, to, tolerance, this).Map(At).Strict();

    public static Seq<double> Sampling(double from, double to, params Seq<ProfileLine> profiles)
        => Sampling(from, to, RingSection.Drawn, profiles);

    public static Seq<double> Sampling(double from, double to, double tolerance, params Seq<ProfileLine> profiles) {
        double limit = double.MaxNumber(tolerance, ArchProfile.Tolerance);
        Seq<double> stops = Broken(from, to, profiles.Bind(static profile => profile.Breaks).Distinct());
        return from.Cons(stops.Zip(stops.Tail).Bind(pair => toSeq(profiles.Bind(profile =>
            Refined(profile, pair.First, profile.At(pair.First), pair.Second, profile.At(pair.Second))).Add(double.Lerp(pair.First, pair.Second, 0.5d))
            .Distinct().OrderBy(at => from < to ? at : -at)).Add(pair.Second))).Distinct().Strict();

        Seq<double> Refined(ProfileLine line, double first, Complex start, double last, Complex end) {
            double middle = double.Lerp(first, last, 0.5d);
            Complex point = line.At(middle);
            Complex chord = end - start;
            double length = Complex.Abs(chord);
            Complex direction = length > 0d ? chord / length : Complex.Zero;
            double along = (point - start).Dot(direction);
            double error = along <= 0d ? Complex.Abs(point - start) : along >= length ? Complex.Abs(point - end) : double.Abs((point - start).Cross(direction));
            return double.Abs(last - first) > ArchProfile.Tolerance && error > limit
                ? Refined(line, first, start, middle, point).Add(middle) + Refined(line, middle, point, last, end) : [];
        }
    }

    internal Seq<double> Breaks => Stations.Add(1d) + Stations.Map(static station => 2d - station);

    public Seq<ArcVertex> Traced(double from, double to, double tolerance) => ArcPolygon.Traced(At, Broken(from, to, Breaks), tolerance);

    public ArcPolygon Opening(double tolerance, double floor = 0d) {
        double sill = Floor(floor);
        return new(Seq(At(0d), At(2d)).Filter(foot => foot.Imaginary > sill + ArchProfile.Tolerance)
            .Map(foot => new ArcVertex(new(foot.Real, sill))) + Traced(2d, 0d, tolerance));
    }

    internal static Seq<double> Broken(double from, double to, Seq<double> breaks) {
        double direction = double.CopySign(1d, to - from);
        return from.Cons(toSeq(breaks.Filter(at => direction * (at - from) > ArchProfile.Tolerance && direction * (to - at) > ArchProfile.Tolerance)
            .OrderBy(at => direction * at))).Add(to).Strict();
    }

    internal double Floor(double floor) => double.Min(floor, -double.Abs(Slope) / 2d);
}
