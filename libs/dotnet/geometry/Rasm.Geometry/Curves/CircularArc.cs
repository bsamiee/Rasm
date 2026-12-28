using System.Numerics;
using MathNet.Numerics;

namespace Rasm.Geometry.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PlanarCircle(Complex Center, double Radius) {
    public Complex At(double angle) => Center + Complex.FromPolarCoordinates(Radius, angle);

    public double Distance(Complex point) => Complex.Abs(point - Center) - Radius;

    public static Fin<PlanarCircle> Centered(Complex first, Complex second, Complex through, Complex direction) {
        Complex chord = second - first;
        Complex center = through + direction * (chord.Dot(first / 2d + second / 2d - through) / chord.Dot(direction));
        double radius = Complex.Abs(center - first);
        return Fault.Unless(chord != Complex.Zero && Complex.IsFinite(center) && radius is > 0d and < double.PositiveInfinity,
            GeometryReason.Degenerate, (first, second, through, direction))
            .Map(_ => new PlanarCircle(center, radius));
    }

    public static Fin<PlanarCircle> Through(Complex first, Complex second, Complex third) {
        Complex u = second - first;
        Complex v = third - first;
        double scale = double.Max(Complex.Abs(u), Complex.Abs(v));
        Complex su = u / scale;
        Complex sv = v / scale;
        double determinant = 2d * su.Cross(sv);
        double u2 = su.Dot(su);
        double v2 = sv.Dot(sv);
        Complex offset = new Complex(Vectors.Determinant2(sv.Imaginary, u2, su.Imaginary, v2), Vectors.Determinant2(su.Real, v2, sv.Real, u2)) / determinant * scale;
        Complex center = first + offset;
        double radius = Complex.Abs(offset);
        return Fault.Unless(scale is > 0d and < double.PositiveInfinity && double.Abs(determinant) > 0d && Complex.IsFinite(center) && radius is > 0d and < double.PositiveInfinity,
            GeometryReason.Degenerate, (first, second, third))
            .Map(_ => new PlanarCircle(center, radius));
    }

    public Seq<Complex> Crossings(PlanarCircle other, double tolerance) {
        Complex axis = other.Center - Center;
        double distance = Complex.Abs(axis);
        double outer = distance - Radius - other.Radius;
        double inner = double.Abs(Radius - other.Radius) - distance;
        return other.Radius is > 0d and < double.PositiveInfinity && distance > tolerance && double.IsFinite(distance)
            ? Chord(axis / distance, distance / 2d + (Radius - other.Radius) / distance * (Radius / 2d + other.Radius / 2d), double.Max(inner, outer), tolerance)
            : [];
    }

    public Seq<Complex> Crossings(Complex through, Complex direction, double tolerance) {
        double length = Complex.Abs(direction);
        Complex normal = Complex.ImaginaryOne * direction / length;
        double along = normal.Dot(through - Center);
        return length is > 0d and < double.PositiveInfinity ? Chord(normal, along, double.Abs(along) - Radius, tolerance) : [];
    }

    public Seq<Complex> TangentsFrom(Complex point, double tolerance) {
        Complex delta = point - Center;
        double distance = Complex.Abs(delta);
        double cosine = Radius / distance;
        double sine = double.Sqrt(double.Max(0d, (1d - cosine) * (1d + cosine)));
        Complex radial = delta / distance * Radius;
        return (Radius, distance) switch {
            ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity) when Complex.IsFinite(point) && tolerance is >= 0d and < double.PositiveInfinity && distance >= Radius - tolerance
                => distance <= Radius + tolerance || sine is 0d
                    ? [Center + radial]
                    : [Center + radial * new Complex(cosine, sine), Center + radial * new Complex(cosine, -sine)],
            _ => [],
        };
    }

    private Seq<Complex> Chord(Complex normal, double along, double gap, double tolerance) {
        Complex middle = Center + normal * along;
        double projection = double.Abs(along / Radius);
        Complex half = normal * Complex.ImaginaryOne * (Radius * double.Sqrt(double.Max(0d, (1d - projection) * (1d + projection))));
        return gap switch {
            _ when !(Radius is > 0d and < double.PositiveInfinity && gap <= tolerance && Complex.IsFinite(middle)) => [],
            _ when gap >= -tolerance || half == Complex.Zero => [middle],
            _ => [middle + half, middle - half],
        };
    }
}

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
            double reach = double.Abs(Sweep);
            int sense = double.Sign(Sweep);
            Complex radial = Start - Center;
            Seq<Complex> points = Seq(Start, End) + s_cardinals.Filter(direction => Euclid.Modulus((direction / radial).Phase * sense, double.Tau) <= reach)
                .Map(direction => Center + direction * Radius);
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

    public Fin<CircularArc> SubArc(double from, double to)
        => Fault.Unless(double.IsFinite(from) && double.IsFinite(to) && from != to && double.IsFinite(Sweep * (to - from)), GeometryReason.OutOfRange, (from, to))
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
}
