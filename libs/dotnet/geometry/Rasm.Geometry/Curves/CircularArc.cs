using System.Numerics;
using MathNet.Numerics;

namespace Rasm.Geometry.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CircularArc(Complex Center, Complex Start, double Sweep) {
    private static readonly Seq<Complex> s_cardinals = [Complex.One, Complex.ImaginaryOne, -Complex.One, -Complex.ImaginaryOne];

    public double Radius => Complex.Abs(Start - Center);

    public PlanarCircle Circle => new(Center, Radius);

    public double Length => Radius * double.Abs(Sweep);

    public Complex End => At(1d);

    public double Curvature => Radius is > 0d and < double.PositiveInfinity && Sweep is not 0d ? double.Sign(Sweep) / Radius : 0d;

    public double SignedSegmentArea
        => 0.5d * Radius * Radius * (double.Abs(Sweep) < 1e-4d
            ? Sweep * Sweep * Sweep / 6d * (1d - Sweep * Sweep / 20d)
            : Sweep - double.Sin(Sweep));

    public (Complex Min, Complex Max) Bounds {
        get {
            double radius = Radius;
            double reach = double.Abs(Sweep);
            int sense = double.Sign(Sweep);
            Complex radial = Start - Center;
            Seq<Complex> points = Seq(Start, End) + (radius is > 0d and < double.PositiveInfinity && reach > 0d
                ? s_cardinals.Filter(direction => Euclid.Modulus((direction / radial).Phase * sense, double.Tau) <= reach)
                    .Map(direction => Center + direction * radius)
                : []);
            return points.Tail.Fold((Min: points[0], Max: points[0]), static (box, point) => (
                new(double.Min(box.Min.Real, point.Real), double.Min(box.Min.Imaginary, point.Imaginary)),
                new(double.Max(box.Max.Real, point.Real), double.Max(box.Max.Imaginary, point.Imaginary))));
        }
    }

    public CircularArc Reversed() => new(Center, End, -Sweep);

    public Complex At(double t) {
        (double sine, double cosine) = double.SinCos(t * Sweep / 2d);
        return Start + (Start - Center) * new Complex(-sine, cosine) * (2d * sine);
    }

    public Complex Tangent(double t) => Heading(At(t));

    public Complex Normal(double t) => Complex.ImaginaryOne * Tangent(t);

    internal Complex Heading(Complex at) => Complex.ImaginaryOne * double.Sign(Sweep) * ((at - Center) / Radius);

    public Option<double> Parameter(Complex at, double tolerance) {
        double radius = Radius;
        double reach = double.Abs(Sweep);
        return (radius, reach) switch {
            ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity) when double.Abs(Complex.Abs(at - Center) - radius) <= tolerance
                => Euclid.Modulus(((at - Center) / (Start - Center)).Phase * double.Sign(Sweep), double.Tau) switch {
                    var turn when double.Min(turn, double.Tau - turn) * radius <= tolerance => 0d,
                    var turn when double.Abs(turn - reach) * radius <= tolerance => 1d,
                    var turn when turn < reach => turn / reach,
                    _ => None,
                },
            _ => None,
        };
    }

    public (double Parameter, Complex Point, double Distance) Closest(Complex point) {
        double reach = double.Abs(Sweep);
        Complex offset = point - Center;
        Option<double> interior = offset != Complex.Zero && Radius is > 0d and < double.PositiveInfinity && reach is > 0d and < double.PositiveInfinity
            ? Euclid.Modulus((offset / (Start - Center)).Phase * double.Sign(Sweep), double.Tau) switch {
                var turn when turn > 0d && turn < reach => Some(turn / reach),
                _ => None,
            }
            : None;
        Seq<(double Parameter, Complex Point, double Distance)> candidates = [
            (0d, Start, Complex.Abs(point - Start)),
            (1d, End, Complex.Abs(point - End)),
            .. interior.Map(t => {
                Complex at = At(t);
                return (t, at, Complex.Abs(point - at));
            }).ToSeq(),
        ];
        return candidates.MinBy(static candidate => candidate.Distance);
    }

    public Option<CircularArc> Offset(double distance)
        => Radius switch {
            > 0d and < double.PositiveInfinity and var radius when double.IsFinite(Sweep) && Sweep is not 0d
                && radius - double.Sign(Sweep) * distance is > 0d and < double.PositiveInfinity
                => Some(this with { Start = Start - (Start - Center) / radius * (double.Sign(Sweep) * distance) }),
            _ => None,
        };

    public Fin<(CircularArc First, CircularArc Second)> Split(double t)
        => guard<Error>(t is > 0d and < 1d, () => new GeometryReason.Range<double>(t)).ToFin()
            .Map(_ => (new CircularArc(Center, Start, Sweep * t), new CircularArc(Center, At(t), Sweep * (1d - t))));

    public Fin<CircularArc> SubArc(double from, double to)
        => guard<Error>(double.IsFinite(from) && double.IsFinite(to) && from != to && double.IsFinite(Sweep * (to - from)),
            () => new GeometryReason.Range<(double, double)>((from, to))).ToFin()
            .Map(_ => new CircularArc(Center, At(from), Sweep * (to - from)));

    public Seq<(double First, double Second, Complex Point)> Crossings(CircularArc other, double tolerance)
        => (from at in Circle.Crossings(other.Circle, tolerance)
            from first in ParametersAt(at, tolerance)
            from second in other.ParametersAt(at, tolerance)
            select (First: first, Second: second, Point: at)).Strict();

    internal Seq<double> ParametersAt(Complex at, double tolerance) {
        double period = double.Tau / double.Abs(Sweep);
        return Parameter(at, tolerance).ToSeq().Bind(first => first.Cons(toSeq(Enumerable.InfiniteSequence(1L, 1L)
            .Select(turn => first + turn * period)
            .TakeWhile(local => local <= 1d))));
    }

    public Fin<Seq<(double Parameter, Complex Point, Complex Tangent)>> Sample(double chordTolerance, int minimumSegments = 1)
        => (Sampling(chordTolerance, minimumSegments),
            guard<Error>(Length is > 0d and < double.PositiveInfinity, () => new GeometryReason.Degenerate<CircularArc>(this)).ToFin())
            .Apply(static (_, _) => unit).As().Bind(_ => Sampled(chordTolerance, minimumSegments));

    internal static Fin<Unit> Sampling(double chordTolerance, int minimumSegments)
        => (guard<Error>(chordTolerance is > 0d and < double.PositiveInfinity, () => new GeometryReason.Range<double>(chordTolerance)).ToFin(),
            guard<Error>(minimumSegments >= 1 && minimumSegments < System.Array.MaxLength,
                () => new GeometryReason.Cardinality<int>(minimumSegments)).ToFin())
            .Apply(static (_, _) => unit).As();

    internal Fin<Seq<(double Parameter, Complex Point, Complex Tangent)>> Sampled(double chordTolerance, int minimumSegments) {
        double ratio = chordTolerance / Radius / 2d;
        double maxAngle = ratio >= 1d ? double.Tau : 4d * double.Asin(double.Sqrt(ratio));
        double segments = double.Max(minimumSegments, double.Ceiling(double.Abs(Sweep) / maxAngle));
        return guard<Error>(segments < System.Array.MaxLength, () => new GeometryReason.Cardinality<double>(segments)).ToFin()
            .Map(_ => toSeq(Enumerable.Range(0, (int)segments + 1)).Map(step => {
                double parameter = step / segments;
                Complex point = At(parameter);
                return (parameter, point, Heading(point));
            }).Strict());
    }
}
