using System.Numerics;
using MathNet.Numerics;
using NetTopologySuite.Geometries;

namespace Rasm.Geometry.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PlanarCircle(Complex Center, double Radius) {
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

    public Complex At(double angle) => Center + Complex.FromPolarCoordinates(Radius, angle);
    public double Distance(Complex point) => Complex.Abs(point - Center) - Radius;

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

public sealed record CircularArc {
    private const double Flat = 1e-12d;
    private const double Collapsed = 1e-9d;

    private static readonly Seq<Complex> s_cardinals = [Complex.One, Complex.ImaginaryOne, -Complex.One, -Complex.ImaginaryOne];

    public Complex Center { get; }
    public Complex Start { get; }
    public Complex End { get; }
    public double Sweep { get; }
    public double Bulge { get; }

    public CircularArc(Complex center, Complex start, double sweep)
        : this(center, start, start + Turned(start - center, sweep), sweep) { }

    private CircularArc(Complex center, Complex start, Complex end, double sweep) : this(center, start, end, sweep, double.Tan(sweep / 4d)) { }

    private CircularArc(Complex center, Complex start, Complex end, double sweep, double bulge) => (Center, Start, End, Sweep, Bulge) = (center, start, end, sweep, bulge);

    public bool IsLine => Sweep is 0d;
    public double Radius => Complex.Abs(Start - Center);
    public PlanarCircle Circle => new(Center, Radius);
    public double Length => IsLine ? Complex.Abs(End - Start) : Radius * double.Abs(Sweep);
    public double Curvature => Radius is > 0d and < double.PositiveInfinity && !IsLine ? double.Sign(Sweep) / Radius : 0d;
    public double Sagitta => IsLine ? 0d : 2d * Radius * double.Pow(double.Sin(Sweep / 4d), 2d);

    public double SignedSegmentArea {
        get {
            double squared = Sweep * Sweep;
            return double.Abs(Sweep) switch {
                0d => 0d,
                <= 0.5d => Length * (Length * (Sweep / 12d)) * (1d - squared / 20d * (1d - squared / 42d * (1d - squared / 72d * (1d - squared / 110d * (1d - squared / 156d))))),
                _ => 0.5d * Radius * Radius * (Sweep - double.Sin(Sweep)),
            };
        }
    }

    internal double AreaFrom(Complex origin) => (Start - origin).Cross(End - origin) / 2d + SignedSegmentArea;

    public Bounds Bounds
        => Bounds.FiniteExtent((Seq(Start, End) + s_cardinals
            .Filter(direction => !IsLine && Euclid.Modulus((direction / (Start - Center)).Phase * double.Sign(Sweep), double.Tau) <= double.Abs(Sweep))
            .Map(direction => Center + direction * Radius)).Map(static at => at.Raised).Strict());

    internal Envelope Envelope(double padding = 0d) {
        Bounds box = Bounds;
        return new(box.Min.X - padding, box.Max.X + padding, box.Min.Y - padding, box.Max.Y + padding);
    }

    internal Seq<CircularArc> Pieces(double maximumSweep) {
        int count = int.Max(1, (int)double.Ceiling(double.Abs(Sweep) / maximumSweep));
        return toSeq(Range(0, count)).Map(piece => Part((double)piece / count, (piece + 1d) / count)).Strict();
    }

    public static CircularArc Between(Complex start, Complex end, double bulge = 0d)
        => double.Abs(bulge) > Flat
            ? new((start + end) / 2d + Complex.ImaginaryOne * (end - start) * ((1d - bulge) * (1d + bulge) / (4d * bulge)), start, end, 4d * double.Atan(bulge), bulge)
            : new(Complex.Infinity, start, end, 0d, 0d);

    public Complex At(double t) => t is 1d ? End : IsLine ? Start + (End - Start) * t : Start + Turned(Start - Center, t * Sweep);
    public Complex Velocity(double t) => IsLine ? End - Start : Complex.ImaginaryOne * Sweep * (At(t) - Center);
    public Complex Tangent(double t) => Velocity(t) / Length;
    public Complex Normal(double t) => Complex.ImaginaryOne * Tangent(t);

    public static Seq<CircularArc> Joined(Seq<CircularArc> lines, double tolerance, double angularTolerance = 1e-3d) {
        (Seq<CircularArc> straight, Seq<CircularArc> others) = lines.Partition(static line => line is { IsLine: true, Length: > 0d });
        Seq<double> angles = toSeq(straight.Map(static line => Euclid.Modulus((line.End - line.Start).Phase, double.Pi)).Order()).Strict();
        (double before, double after) = angles.Zip(angles.Tail + angles.Take(1).Map(static at => at + double.Pi)).DefaultIfEmpty().MaxBy(static gap => gap.Second - gap.First);
        double seam = (before + after) / 2d;
        return (Neighbors(straight, line => Euclid.Modulus((line.End - line.Start).Phase - seam, double.Pi), angularTolerance)
            .Bind(alike => {
                CircularArc longest = alike.Reduce(static (prior, line) => line.Length > prior.Length ? line : prior);
                (Complex origin, Complex way) = (longest.Start, longest.Tangent(0d));
                return Neighbors(alike.Map(line => {
                    (Complex start, Complex end) = (line.Start - origin, line.End - origin);
                    (double first, double last) = (way.Dot(start), way.Dot(end));
                    return (Across: way.Cross((start + end) / 2d), From: double.Min(first, last), To: double.Max(first, last));
                }), static line => line.Across, tolerance).Bind(row => {
                    double across = row.Sum(static line => line.Across * (line.To - line.From)) / row.Sum(static line => line.To - line.From);
                    return toSeq(row.OrderBy(static line => line.From)).Fold(Seq<(double From, double To)>(), (held, line) => held.Last.Filter(last => line.From <= last.To + tolerance).Match(
                            Some: last => held.Init.Add((last.From, double.Max(last.To, line.To))), None: () => held.Add((line.From, line.To))))
                        .Map(span => Between(origin + new Complex(span.From, across) * way, origin + new Complex(span.To, across) * way));
                });
            }) + others).Strict();

        static Seq<Seq<T>> Neighbors<T>(Seq<T> rows, Func<T, double> place, double gap)
            => toSeq(rows.OrderBy(place)).Fold(Seq<Seq<T>>(), (held, row) => held.Last.Filter(near => place(row) - place(near[0]) <= gap)
                .Match(Some: near => held.Init.Add(near.Add(row)), None: () => held.Add([row])));
    }

    private static Complex Turned(Complex radial, double angle) {
        (double sine, double cosine) = double.SinCos(angle / 2d);
        return radial * new Complex(-sine, cosine) * (2d * sine);
    }

    // --- [PLACES]

    internal double Distance(Complex at) => double.Abs(IsLine ? Tangent(0d).Cross(at - Start) : Circle.Distance(at));

    internal double Travel(Complex from, Complex to)
        => IsLine ? Tangent(0d).Dot(to - from) : ((to - Center) / (from - Center)).Phase * double.Sign(Sweep) * Radius;

    private double Ahead(double travel) => travel < 0d && !IsLine ? travel + double.Tau * Radius : travel;

    public Option<double> Parameter(Complex at, double tolerance) {
        double length = Length;
        return length switch {
            not (> 0d and < double.PositiveInfinity) => None,
            _ when Complex.Abs(at - Start) <= tolerance => 0d,
            _ when double.Abs(Sweep) < double.Tau && Complex.Abs(at - End) <= tolerance => 1d,
            _ when Distance(at) <= tolerance && Travel(Start, at) is var travel && Ahead(travel) is var ahead =>
                double.Abs(travel) <= tolerance ? 0d : double.Abs(ahead - length) <= tolerance ? 1d : ahead > 0d && ahead < length ? ahead / length : None,
            _ => None,
        };
    }

    internal Seq<double> ParametersAt(Complex at, double tolerance) {
        double period = double.Tau / double.Abs(Sweep);
        return Parameter(at, tolerance).ToSeq().Bind(first => first.Cons(toSeq(Enumerable.InfiniteSequence(1L, 1L)
            .Select(turn => first + turn * period)
            .TakeWhile(local => local <= 1d))));
    }

    public (double Parameter, Complex Point, double Distance) Closest(Complex point) {
        double t = (Ahead(Travel(Start, point)) / Length) switch {
            > 0d and < 1d and var inside => inside,
            _ => Complex.Abs(point - Start) <= Complex.Abs(point - End) ? 0d : 1d,
        };
        Complex hit = At(t);
        return (t, hit, Complex.Abs(point - hit));
    }

    // --- [CROSSINGS]

    public Seq<(double First, double Second, Complex Point)> Crossings(CircularArc other, double tolerance) {
        Seq<Complex> points = (Start == other.Start || Start == other.End, End == other.Start || End == other.End) switch {
            _ when Coincident(other, tolerance) => Seq(Start, End, other.Start, other.End).Distinct(),
            (true, true) when Start != End => [Start, End],
            (false, false) => Meets(other, tolerance),
            (var first, _) => Through(first ? Start : End),
        };
        return (from at in points
                from first in ParametersAt(at, tolerance)
                from second in other.ParametersAt(at, tolerance)
                select (First: first, Second: second, Point: at)).Strict();

        Seq<Complex> Through(Complex joint) {
            Complex chord = IsLine ? End - Start : other.IsLine ? other.End - other.Start : Complex.ImaginaryOne * (other.Center - Center);
            Complex axis = chord / Complex.Abs(chord);
            double span = IsLine && other.IsLine ? 0d : 2d * axis.Dot((IsLine ? other.Center : Center) - joint);
            return double.Abs(span) > tolerance ? [joint, joint + span * axis] : [joint];
        }
    }

    internal bool Coincident(CircularArc other, double tolerance)
        => IsLine && other.IsLine
            ? double.Abs(Tangent(0d).Cross(other.Tangent(0d))) <= Flat && Distance(other.Start) <= tolerance
            : !IsLine && !other.IsLine && Complex.Abs(Center - other.Center) + double.Abs(Radius - other.Radius) <= tolerance;

    internal Seq<Complex> Meets(CircularArc other, double tolerance)
        => other.IsLine ? Meets(other.Start, other.End - other.Start, tolerance)
            : IsLine ? other.Meets(Start, End - Start, tolerance)
            : Circle.Crossings(other.Circle, tolerance);

    internal Seq<Complex> Meets(Complex through, Complex direction, double tolerance) {
        Complex chord = End - Start;
        double turn = chord.Cross(direction);
        return !IsLine ? Circle.Crossings(through, direction, tolerance)
            : double.Abs(turn) > Flat * Complex.Abs(chord) * Complex.Abs(direction) ? [Start + chord * ((through - Start).Cross(direction) / turn)] : [];
    }

    // --- [FORMS]

    public CircularArc Reversed() => new(Center, End, Start, -Sweep, -Bulge);

    public Option<CircularArc> Offset(double distance)
        => double.IsFinite(distance) && Length is > 0d and < double.PositiveInfinity && (IsLine || Radius - double.Sign(Sweep) * distance > Collapsed * Radius)
            ? Some(new CircularArc(Center, Start + distance * Normal(0d), End + distance * Normal(1d), Sweep, Bulge)) : None;

    public Fin<CircularArc> SubArc(double from, double to)
        => Fault.Unless(double.IsFinite(from) && double.IsFinite(to) && from != to && double.IsFinite(Sweep * (to - from)), GeometryReason.OutOfRange, (from, to))
            .Map(_ => Part(from, to));

    internal CircularArc Part(double from, double to)
        => (from, to) is (0d, 1d) ? this : new(Center, At(from), At(to), Sweep * (to - from));

    public Seq<Complex> Flattened(double tolerance, bool includeEnd = true) {
        int count = IsLine ? 1 : int.Max(1, (int)double.Ceiling(double.Abs(Sweep) / (4d * double.Asin(double.Sqrt(double.Min(1d, tolerance / Radius) / 2d)))));
        return toSeq(Range(0, includeEnd ? count + 1 : count)).Map(index => At((double)index / count));
    }

    internal CircularArc Spanning(Complex from, Complex to)
        => new(Center, from, to, IsLine ? 0d : Sweep + double.Ieee754Remainder(((to - Center) / (from - Center)).Phase - Sweep, double.Tau));

    internal CircularArc Followed(CircularArc next) => new(Center, Start, next.End, Sweep + next.Sweep);

    internal CircularArc Placed(Func<Complex, Complex> place, bool mirrored = false)
        => new(IsLine ? Center : place(Center), place(Start), place(End), mirrored ? -Sweep : Sweep, mirrored ? -Bulge : Bulge);
}
