using System.Numerics;
using MathNet.Numerics;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PlanarCircle(Complex Center, double Radius) {
    public Complex At(double angle) => Center + Complex.FromPolarCoordinates(Radius, angle);

    public double Distance(Complex point) => Complex.Abs(point - Center) - Radius;

    public static Fin<PlanarCircle> Centered(Complex first, Complex second, Complex through, Complex direction) {
        Complex chord = second - first;
        Complex center = through + direction * (chord.Dot(first / 2d + second / 2d - through) / chord.Dot(direction));
        double radius = Complex.Abs(center - first);
        return guard<Error>(chord != Complex.Zero && Complex.IsFinite(center) && radius is > 0d and < double.PositiveInfinity,
            () => new GeometryReason.Degenerate<(Complex, Complex, Complex, Complex)>((first, second, through, direction))).ToFin()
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
        return guard<Error>(scale is > 0d and < double.PositiveInfinity && double.Abs(determinant) > 0d && Complex.IsFinite(center) && radius is > 0d and < double.PositiveInfinity,
            () => new GeometryReason.Degenerate<(Complex, Complex, Complex)>((first, second, third))).ToFin()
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
        => Circle.Crossings(other.Circle, tolerance)
            .Choose(at =>
                from first in Parameter(at, tolerance)
                from second in other.Parameter(at, tolerance)
                select (first, second, at))
            .Strict();

    public Fin<Seq<(double Parameter, Complex Point, Complex Tangent)>> Sample(double chordTolerance, int minimumSegments = 1)
        => (guard<Error>(chordTolerance is > 0d and < double.PositiveInfinity, () => new GeometryReason.Range<double>(chordTolerance)).ToFin(),
            guard<Error>(minimumSegments >= 1, () => new GeometryReason.Cardinality<int>(minimumSegments)).ToFin(),
            guard<Error>(Length is > 0d and < double.PositiveInfinity, () => new GeometryReason.Degenerate<CircularArc>(this)).ToFin())
            .Apply((_, _, _) => {
                double ratio = chordTolerance / (2d * Radius);
                double maxAngle = ratio >= 1d ? double.Tau : 4d * double.Asin(double.Sqrt(ratio));
                int segments = int.CreateSaturating(double.Clamp(double.Ceiling(double.Abs(Sweep) / maxAngle), minimumSegments, System.Array.MaxLength - 1));
                return toSeq(Enumerable.Range(0, segments + 1)).Map(step => {
                    double parameter = step / (double)segments;
                    Complex point = At(parameter);
                    return (parameter, point, Heading(point));
                }).Strict();
            }).As();
}

public closed record ArcTurn {
    public abstract Complex Center { get; init; }

    public sealed record To(Complex Center, Complex End) : ArcTurn {
        public int Sense { get; init; }
    }

    public sealed record Tangent(Complex Center) : ArcTurn;

    public sealed record Reversed(Complex Center) : ArcTurn;
}

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class ArcCorner {
    public static readonly ArcCorner Round = new(nameof(Round), static (_, _, _) => true);
    public static readonly ArcCorner Extended = new(nameof(Extended), static (_, _, _) => false);
    public static readonly ArcCorner ByCurvature = new(nameof(ByCurvature), static (before, after, distance) => before.Sweep * distance >= 0d || after.Sweep * distance >= 0d);

    [UseDelegateFromConstructor]
    internal partial bool Fillet(CircularArc before, CircularArc after, double distance);

    internal Fin<Seq<CircularArc>> Join(CircularArc before, CircularArc after, double distance, double tolerance) {
        Complex end = before.End;
        Complex incoming = before.Heading(end);
        Complex turn = Complex.Conjugate(incoming) * after.Heading(after.Start);
        double beforeRadius = before.Radius;
        double afterRadius = after.Radius;
        double cuspCurvature = double.Sign(before.Sweep) / beforeRadius + double.Sign(after.Sweep) / afterRadius;
        bool open = turn.Real < 0d && double.Abs(turn.Imaginary * distance) <= tolerance
            ? cuspCurvature * distance >= 0d
            : turn.Imaginary * distance < 0d;
        Complex filletCenter = end - Complex.ImaginaryOne * incoming * distance;
        double beforeSpan = tolerance / beforeRadius;
        double afterSpan = tolerance / afterRadius;
        return (Complex.Abs(end - after.Start) <= tolerance, open && Fillet(before, after, distance)) switch {
            (true, _) => Seq(before, after),
            (false, true) => Seq(before, new CircularArc(filletCenter, end, double.CopySign(double.Abs(((after.Start - filletCenter) / (end - filletCenter)).Phase), -distance)), after),
            (false, false) => toSeq(before.Circle.Crossings(after.Circle, tolerance)
                .Map(at => {
                    double first = ((at - before.Center) / (end - before.Center)).Phase;
                    double second = ((at - after.Center) / (after.Start - after.Center)).Phase;
                    bool consistent = open
                        ? first * double.Sign(before.Sweep) >= -beforeSpan && second * double.Sign(after.Sweep) <= afterSpan
                        : first * double.Sign(before.Sweep) <= beforeSpan && second * double.Sign(after.Sweep) >= -afterSpan;
                    return (Point: at, First: first, Second: second, Consistent: consistent, Travel: double.Abs(first) * beforeRadius + double.Abs(second) * afterRadius);
                })
                .Filter(candidate => (before.Sweep + candidate.First) * before.Sweep > 0d && (after.Sweep - candidate.Second) * after.Sweep > 0d)
                .OrderByDescending(static row => row.Consistent)
                .ThenBy(static row => row.Travel)).Head
                .ToFin(new GeometryReason.Degenerate<(CircularArc, CircularArc)>((before, after)))
                .Map(chosen => Seq(
                    before with { Sweep = before.Sweep + chosen.First },
                    new CircularArc(after.Center, chosen.Point, after.Sweep - chosen.Second))),
        };
    }
}

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class ArcChain {
    public Seq<CircularArc> Arcs { get; }

    public double Tolerance { get; }

    public Complex Start => Arcs[0].Start;

    public Complex End => Arcs[^1].End;

    public double Length => Reached[^1];

    public bool IsClosed => Complex.Abs(End - Start) <= Tolerance && Length > Tolerance;

    public (Complex Min, Complex Max) Bounds
        => Arcs.Tail.Fold(Arcs[0].Bounds, static (box, arc) => {
            (Complex min, Complex max) = arc.Bounds;
            return (
                new(double.Min(box.Min.Real, min.Real), double.Min(box.Min.Imaginary, min.Imaginary)),
                new(double.Max(box.Max.Real, max.Real), double.Max(box.Max.Imaginary, max.Imaginary)));
        });

    public Option<double> SignedArea
        => IsClosed
            ? Some(Arcs.Sum(static arc => 0.5d * arc.Start.Cross(arc.End) + arc.SignedSegmentArea))
            : None;

    public ArcChain Reversed() => new(Arcs.Rev().Map(static arc => arc.Reversed()).Strict(), Tolerance);

    public Seq<double> Stations => toSeq(Reached).Tail.Map(reached => reached / Length);

    public Seq<double> ParametersAt(Complex point)
        => Deduplicated(Arcs.Map(static (arc, index) => (Arc: arc, Index: index)).Bind(row => ReachedAt(row.Arc, row.Index, point)));

    public Seq<double> Crossings(Complex through, Complex direction) {
        bool closed = IsClosed;
        return Deduplicated(Arcs.Map(static (arc, index) => (Arc: arc, Index: index)).Bind(row =>
                row.Arc.Circle.Crossings(through, direction, Tolerance)
                    .Bind(at => ReachedAt(row.Arc, row.Index, at)))
            .Map(t => t is 1d && closed ? 0d : t));
    }

    public Seq<(double First, double Second, Complex Point)> Crossings(ArcChain other) {
        double tolerance = double.Max(Tolerance, other.Tolerance);
        Seq<(CircularArc Arc, (Complex Min, Complex Max) Box, int Index)> firstArcs = Arcs.Map(static (arc, index) => (arc, arc.Bounds, index)).Strict();
        Seq<(CircularArc Arc, (Complex Min, Complex Max) Box, int Index)> secondArcs = other.Arcs.Map(static (arc, index) => (arc, arc.Bounds, index)).Strict();
        return (
            from a in firstArcs
            from b in secondArcs
            where a.Box.Min.Real <= b.Box.Max.Real + tolerance && a.Box.Max.Real + tolerance >= b.Box.Min.Real
                && a.Box.Min.Imaginary <= b.Box.Max.Imaginary + tolerance && a.Box.Max.Imaginary + tolerance >= b.Box.Min.Imaginary
            from hit in a.Arc.Crossings(b.Arc, tolerance)
            select (
                First: double.Lerp(Reached[a.Index], Reached[a.Index + 1], hit.First) / Length,
                Second: double.Lerp(other.Reached[b.Index], other.Reached[b.Index + 1], hit.Second) / other.Length,
                hit.Point))
            .OrderBy(static row => row.First).ThenBy(static row => row.Second)
            .Aggregate(Seq<(double First, double Second, Complex Point)>(), (held, row) =>
                held.Last.Exists(prior => double.Abs(prior.First - row.First) * Length <= tolerance && double.Abs(prior.Second - row.Second) * other.Length <= tolerance)
                    ? held
                    : held.Add(row));
    }

    public Option<(double Along, Complex Point, double Distance, int Index)> Closest(Complex point)
        => Complex.IsFinite(point)
            ? Some(Arcs.Map((arc, index) => {
                (double local, Complex hit, double distance) = arc.Closest(point);
                return (Along: double.Lerp(Reached[index], Reached[index + 1], local) / Length, Point: hit, Distance: distance, Index: index);
            }).MinBy(static row => row.Distance))
            : None;

    public Fin<Seq<(double Along, Complex Point, Complex Tangent, int Index)>> Sample(double chordTolerance, int minimumPerArc = 1)
        => (guard<Error>(chordTolerance is > 0d and < double.PositiveInfinity, () => new GeometryReason.Range<double>(chordTolerance)).ToFin(),
            guard<Error>(minimumPerArc >= 1, () => new GeometryReason.Cardinality<int>(minimumPerArc)).ToFin())
            .Apply(static (_, _) => unit).As()
            .Bind(_ => Arcs.Map((arc, index) => arc.Sample(chordTolerance, minimumPerArc).Map(samples =>
                (index > 0 ? samples.Tail : samples).Map(sample =>
                    (double.Lerp(Reached[index], Reached[index + 1], sample.Parameter) / Length, sample.Point, sample.Tangent, index))))
                .Traverse(identity).As().Map(static groups => groups.Flatten().Strict()));

    private Seq<double> Deduplicated(Seq<double> stations) {
        double threshold = Tolerance / Length;
        return toSeq(stations.Order()).Fold(Seq<double>(), (held, station) =>
            held.Last.Exists(prior => station - prior <= threshold) ? held : held.Add(station));
    }

    private Seq<double> ReachedAt(CircularArc arc, int index, Complex point)
        => arc.Parameter(point, Tolerance).ToSeq().Bind(first => toSeq(Enumerable.InfiniteSequence(0, 1)
            .Select(turn => first + turn * double.Tau / double.Abs(arc.Sweep))
            .TakeWhile(t => t <= 1d)
            .Select(t => double.Lerp(Reached[index], Reached[index + 1], t) / Length)));

    [IgnoreMember]
    private double[] Reached => field ??= [.. Arcs.Scan(0d, static (sum, arc) => sum + arc.Length)];

    public (Complex Point, Complex Tangent, int Index) At(double along) {
        (int index, double t) = Locate(along);
        CircularArc arc = Arcs[index];
        Complex point = arc.At(t);
        return (point, arc.Heading(point), index);
    }

    private (int Index, double Local) Locate(double along) {
        double reach = along * Length;
        int found = Reached.AsSpan(1).BinarySearch(reach);
        int index = int.Min(found < 0 ? ~found : found, Arcs.Count - 1);
        return (index, (reach - Reached[index]) / (Reached[index + 1] - Reached[index]));
    }

    // --- [CONSTRUCTION]

    [MethodShape]
    public static Fin<ArcChain> Validated(Seq<CircularArc> arcs, double tolerance)
        => from valid in (guard<Error>(!arcs.IsEmpty, () => new GeometryReason.Cardinality<int>(arcs.Count)).ToFin(),
                guard<Error>(tolerance is > 0d and < double.PositiveInfinity, () => new GeometryReason.Range<double>(tolerance)).ToFin(),
                arcs.Map(static (arc, index) => guard<Error>(arc.Length is > 0d and < double.PositiveInfinity && Complex.IsFinite(arc.End),
                    () => new GeometryReason.Degenerate<CircularArc>(arc, index)).ToFin()).Traverse(identity).As(),
                arcs.Zip(arcs.Tail).Map((pair, index) =>
                    guard<Error>(Complex.Abs(pair.First.End - pair.Second.Start) <= tolerance,
                        () => new GeometryReason.Shape<(CircularArc, CircularArc)>(pair, index + 1)).ToFin()).Traverse(identity).As())
               .Apply(static (_, _, _, _) => unit).As()
           let merged = arcs.Tail.Fold(Seq(arcs[0]), (held, arc) =>
               Complex.Abs(held[^1].Center - arc.Center) <= tolerance
               && double.Abs(held[^1].Radius - arc.Radius) <= tolerance
               && double.Sign(held[^1].Sweep) == double.Sign(arc.Sweep)
                   ? held.Init.Add(held[^1] with { Sweep = held[^1].Sweep + arc.Sweep })
                   : held.Add(arc))
           let chain = new ArcChain(merged, tolerance)
           from measured in guard<Error>(double.IsFinite(chain.Length) && chain.Reached.Zip(chain.Reached.Skip(1)).All(static pair => pair.First < pair.Second),
               () => new GeometryReason.Range<double>(chain.Length)).ToFin()
           select chain;

    public static Fin<ArcChain> About(Complex start, Seq<ArcTurn> turns, double tolerance)
        => turns.Map(static (turn, index) => (Turn: turn, Index: index))
            .FoldM(Seq<CircularArc>(), (arcs, row) => {
                Complex at = arcs.IsEmpty ? start : arcs[^1].End;
                Complex radial = at - row.Turn.Center;
                double radius = Complex.Abs(radial);
                return row.Turn switch {
                    ArcTurn.To to when to.Sense is < -1 or > 1 => new GeometryReason.Range<int>(to.Sense, row.Index),
                    ArcTurn.To to when !(double.Abs((radial / 2d + (to.End - to.Center) / 2d)
                        .Dot((to.End - at) / (radius / 2d + Complex.Abs(to.End - to.Center) / 2d))) <= tolerance)
                        => new GeometryReason.Shape<(Complex, ArcTurn.To)>((at, to), row.Index),
                    ArcTurn.To to when Complex.Abs(to.End - at) <= tolerance => arcs,
                    ArcTurn.To to => arcs.Add(new CircularArc(to.Center, at,
                        double.Atan2((radial / radius).Cross(to.End - at), (radial / radius).Dot(to.End - to.Center)) switch {
                            var sweep when sweep * to.Sense < 0d => sweep + to.Sense * double.Tau,
                            var sweep => sweep,
                        })),
                    ArcTurn.Tangent or ArcTurn.Reversed =>
                        from incoming in arcs.Last.ToFin(new GeometryReason.Degenerate<Complex>(row.Turn.Center, row.Index))
                        from next in turns.At(row.Index + 1).ToFin(new GeometryReason.Cardinality<Complex>(row.Turn.Center, row.Index))
                        let axis = next.Center - row.Turn.Center
                        let reach = Complex.Abs(axis)
                        let cross = radial.Cross(incoming.Tangent(1d))
                        from apart in guard<Error>(reach > tolerance && double.IsFinite(reach) && double.IsFinite(cross) && cross is not 0d,
                            () => new GeometryReason.Degenerate<(Complex, Complex)>((row.Turn.Center, next.Center), row.Index)).ToFin()
                        let travel = double.Sign(cross)
                        let candidates = (row.Turn is ArcTurn.Reversed, radius.CompareTo(reach)) switch {
                            (true, < 0) => Seq(radius),
                            (true, _) => [],
                            (false, > 0) => Seq(radius, -radius),
                            (false, _) => Seq(-radius),
                        }
                        from sweep in toSeq(candidates
                                .Map(along => travel * Euclid.Modulus((axis / reach * along / radial).Phase * travel, double.Tau))
                                .OrderBy(static sweep => double.Abs(sweep)))
                            .Head.ToFin(new GeometryReason.Degenerate<(Complex, Complex)>((row.Turn.Center, next.Center), row.Index))
                        select arcs.Add(new CircularArc(row.Turn.Center, at, sweep)),
                };
            }).As()
            .Bind(arcs => Validated(arcs, tolerance));

    public Fin<ArcChain> Joined(ArcChain next) => Validated(Arcs + next.Arcs, double.Max(Tolerance, next.Tolerance));

    public Fin<ArcChain> SubChain(double from, double to)
        => (from, to) switch {
            (not (>= 0d and <= 1d), _) or (_, not (>= 0d and <= 1d)) => new GeometryReason.Range<(double, double)>((from, to)),
            _ when from == to => new GeometryReason.Degenerate<(double, double)>((from, to)),
            _ when from > to => SubChain(to, from).Map(static chain => chain.Reversed()),
            _ => (Locate(from), Locate(to)) switch {
                var (start, end) when start.Index == end.Index => Arcs[start.Index].SubArc(start.Local, end.Local).Bind(arc => Validated([arc], Tolerance)),
                var (start, end) => (
                        start.Local < 1d ? Arcs[start.Index].SubArc(start.Local, 1d).Map(static arc => Seq(arc)) : Seq<CircularArc>(),
                        end.Local > 0d ? Arcs[end.Index].SubArc(0d, end.Local).Map(static arc => Seq(arc)) : Seq<CircularArc>())
                    .Apply((first, last) => first + Arcs.Skip(start.Index + 1).Take(end.Index - start.Index - 1) + last).As()
                    .Bind(pieces => Validated(pieces, Tolerance)),
            },
        };

    public Fin<ArcChain> Transformed(Complex origin, Complex scaleRotation) {
        double scale = Complex.Abs(scaleRotation);
        return guard<Error>(Complex.IsFinite(origin) && scale is > 0d and < double.PositiveInfinity,
            () => new GeometryReason.Degenerate<(Complex, Complex)>((origin, scaleRotation))).ToFin()
            .Bind(_ => Validated(Arcs.Map(arc => new CircularArc(origin + scaleRotation * arc.Center, origin + scaleRotation * arc.Start, arc.Sweep)), Tolerance * scale));
    }

    public Fin<ArcChain> Mirrored(Complex at, Complex direction) {
        double length = Complex.Abs(direction);
        Complex axis = direction / length;
        Complex rotation = axis * axis;
        Complex Reflect(Complex point) => at + rotation * Complex.Conjugate(point - at);
        return guard<Error>(Complex.IsFinite(at) && length is > 0d and < double.PositiveInfinity, () => new GeometryReason.Degenerate<(Complex, Complex)>((at, direction))).ToFin()
            .Bind(_ => Validated(Arcs.Map(arc => new CircularArc(Reflect(arc.Center), Reflect(arc.Start), -arc.Sweep)), Tolerance));
    }

    public Fin<ArcChain> Offset(double distance, ArcCorner corner) {
        Seq<(CircularArc Arc, int Index)> kept = Arcs.Map((arc, index) => arc.Offset(distance).Map(moved => (Arc: moved, Index: index))).Somes().Strict();
        return from ends in guard<Error>(
                   IsClosed ? !kept.IsEmpty : kept.Head.Exists(static first => first.Index is 0) && kept.Last.Exists(last => last.Index == Arcs.Count - 1),
                       () => new GeometryReason.Range<(double, double, double)>((distance, Arcs[0].Radius, Arcs[^1].Radius))).ToFin()
               from joined in kept.Zip(kept.Tail).FoldM(Seq(kept[0].Arc), (made, pair) =>
                   (pair.Second.Index == pair.First.Index + 1 ? corner : ArcCorner.Extended)
                       .Join(made[^1], pair.Second.Arc, distance, Tolerance).Map(closed => made.Init + closed)).As()
               from seamed in IsClosed && Complex.Abs(joined[^1].End - joined[0].Start) > Tolerance
                   ? (kept[0].Index is 0 && kept[^1].Index == Arcs.Count - 1 ? corner : ArcCorner.Extended)
                       .Join(joined[^1], joined[0], distance, Tolerance).Map(closed => closed[^1].Cons(joined.Tail.Init) + closed.Init)
                   : joined
               from chain in Validated(seamed, Tolerance)
               select chain;
    }
}
