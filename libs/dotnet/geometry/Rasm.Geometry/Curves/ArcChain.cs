using System.Numerics;
using MathNet.Numerics;
using NetTopologySuite.Geometries;
using NetTopologySuite.Index.Strtree;

namespace Rasm.Geometry.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SweepDirection { Shorter, Clockwise, Counterclockwise }

public closed record ArcTurn {
    public sealed record To(Complex Center, Complex End) : ArcTurn {
        public SweepDirection Direction { get; init; }
    }

    public sealed record Tangent(Complex Center) : ArcTurn {
        public bool Reverse { get; init; }
    }

    public abstract Complex Center { get; init; }

    internal Fin<Option<CircularArc>> Resolve(Option<CircularArc> incoming, Complex start, Option<ArcTurn> next, double tolerance, int index) {
        Complex at = incoming.Map(static arc => arc.End).IfNone(start);
        Complex radial = at - Center;
        double radius = Complex.Abs(radial);
        return this switch {
            To to when !(double.Abs((radial / 2d + (to.End - Center) / 2d)
                .Dot((to.End - at) / (radius / 2d + Complex.Abs(to.End - Center) / 2d))) <= tolerance)
                => Fault.Of(GeometryReason.Shape, (at, to), index),
            To to when Complex.Abs(to.End - at) <= tolerance => Option<CircularArc>.None,
            To to => Some(new CircularArc(Center, at,
                (to.Direction, double.Atan2((radial / radius).Cross(to.End - at), (radial / radius).Dot(to.End - Center))) switch {
                    (SweepDirection.Clockwise, > 0d and var sweep) => sweep - double.Tau,
                    (SweepDirection.Counterclockwise, < 0d and var sweep) => sweep + double.Tau,
                    (_, var sweep) => sweep,
                })),
            Tangent { Reverse: var reverse } =>
                from prior in incoming.ToFin(Fault.Of(GeometryReason.Degenerate, Center, index))
                from following in next.ToFin(Fault.Of(GeometryReason.Count, Center, index))
                let axis = following.Center - Center
                let reach = Complex.Abs(axis)
                let cross = radial.Cross(prior.Tangent(1d))
                from apart in Fault.Unless(reach > tolerance && double.IsFinite(reach) && double.IsFinite(cross) && cross is not 0d,
                    GeometryReason.Degenerate, (Center, following.Center), index)
                let travel = double.Sign(cross)
                let candidates = (reverse, radius.CompareTo(reach)) switch {
                    (true, < 0) => Seq(radius),
                    (true, _) => [],
                    (false, > 0) => Seq(radius, -radius),
                    (false, _) => Seq(-radius),
                }
                from turn in toSeq(candidates.Map(along => travel * Euclid.Modulus((axis / reach * along / radial).Phase * travel, double.Tau))
                        .OrderBy(static sweep => double.Abs(sweep)))
                    .Head.ToFin(Fault.Of(GeometryReason.Degenerate, (Center, following.Center), index))
                select Some(new CircularArc(Center, at, turn)),
        };
    }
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
                .ToFin(Fault.Of(GeometryReason.Degenerate, (before, after)))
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

    [IgnoreMember]
    private STRtree<(CircularArc Arc, int Index)> Index => field ??= Indexed(Arcs);

    [IgnoreMember]
    private double[] Reached => field ??= [.. Arcs.Scan(0d, static (sum, arc) => sum + arc.Length)];

    public Complex Start => Arcs[0].Start;

    public Complex End => Arcs[^1].End;

    public double Length => Reached[^1];

    public bool IsClosed => Complex.Abs(End - Start) <= Tolerance && Length > Tolerance;

    public Option<double> SignedArea
        => IsClosed
            ? Some(Arcs.Sum(static arc => 0.5d * arc.Start.Cross(arc.End) + arc.SignedSegmentArea))
            : None;

    public Seq<double> Stations => toSeq(Reached).Tail.Map(reached => reached / Length);

    // --- [CREATION]

    [MethodShape]
    public static Fin<ArcChain> Validated(Seq<CircularArc> arcs, double tolerance)
        => from valid in (Fault.Unless(!arcs.IsEmpty, GeometryReason.Count, arcs.Count),
                Fault.Unless(tolerance is > 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, tolerance),
                arcs.Map(static (arc, index) => Fault.Unless(arc.Length is > 0d and < double.PositiveInfinity && Complex.IsFinite(arc.End),
                    GeometryReason.Degenerate, arc, index)).Traverse(identity).As(),
                arcs.Zip(arcs.Tail).Map((pair, index) => Fault.Unless(Complex.Abs(pair.First.End - pair.Second.Start) <= tolerance,
                    GeometryReason.Shape, pair, index + 1)).Traverse(identity).As())
               .Apply(static (_, _, _, _) => unit).As()
           let merged = arcs.Tail.Fold(Seq(arcs[0]), (held, arc) =>
               Complex.Abs(held[^1].Center - arc.Center) <= tolerance
               && double.Abs(held[^1].Radius - arc.Radius) <= tolerance
               && double.Sign(held[^1].Sweep) == double.Sign(arc.Sweep)
                   ? held.Init.Add(held[^1] with { Sweep = held[^1].Sweep + arc.Sweep })
                   : held.Add(arc))
           let chain = new ArcChain(merged, tolerance)
           from measured in Fault.Unless(double.IsFinite(chain.Length) && chain.Reached.Zip(chain.Reached.Skip(1)).All(static pair => pair.First < pair.Second),
               GeometryReason.OutOfRange, chain.Length)
           select chain;

    public static Fin<ArcChain> About(Complex start, Seq<ArcTurn> turns, double tolerance)
        => turns.Map(static (turn, index) => (Turn: turn, Index: index)).FoldM(Seq<CircularArc>(),
                (arcs, row) => row.Turn.Resolve(arcs.Last, start, turns.At(row.Index + 1), tolerance, row.Index)
                    .Map(next => next.Match(arcs.Add, () => arcs))).As()
            .Bind(arcs => Validated(arcs, tolerance));

    // --- [STATIONS]

    public (Complex Point, Complex Tangent, int Index) Locate(double along) {
        (int index, double t) = Found(along);
        CircularArc arc = Arcs[index];
        Complex point = arc.At(t);
        return (point, arc.Heading(point), index);
    }

    private (int Index, double Local) Found(double along) {
        double reach = along * Length;
        int found = Reached.AsSpan(1).BinarySearch(reach);
        int index = int.Min(found < 0 ? ~found : found, Arcs.Count - 1);
        return (index, (reach - Reached[index]) / (Reached[index + 1] - Reached[index]));
    }

    private double Station(int index, double local) => double.Lerp(Reached[index], Reached[index + 1], local) / Length;

    private double Seam(double station) => station is 1d && IsClosed ? 0d : station;

    public Seq<double> ParametersAt(Complex point)
        => Deduplicated(Arcs.Map((arc, index) => arc.ParametersAt(point, Tolerance).Map(local => Station(index, local))).Flatten());

    private Seq<double> Deduplicated(Seq<double> stations) {
        double threshold = Tolerance / Length;
        return toSeq(stations.Map(Seam).Order()).Fold(Seq<double>(), (held, station) =>
            held.Last.Exists(prior => station - prior <= threshold) ? held : held.Add(station));
    }

    public Option<(double Along, Complex Point, double Distance, int Index)> Closest(Complex point)
        => Complex.IsFinite(point)
            ? Some(Arcs.Map((arc, index) => {
                (double local, Complex hit, double distance) = arc.Closest(point);
                return (Along: Station(index, local), Point: hit, Distance: distance, Index: index);
            }).MinBy(static row => row.Distance))
            : None;

    // --- [CROSSINGS]

    public Seq<double> Crossings(Complex through, Complex direction)
        => Deduplicated(LineHits(through, direction).Map(static hit => hit.Station));

    public Option<(double Station, Complex Point)> NearestCrossing(Complex through, Complex direction, Complex near, Option<ParameterSpan> range = default)
        => LineHits(through, direction).Filter(hit => range.ForAll(span => span.Contains(hit.Station)))
            .Fold(Option<(double Station, Complex Point, double Distance)>.None, (held, hit) => {
                double distance = Complex.Abs(hit.Point - near);
                return double.IsFinite(distance) && held.ForAll(best => (distance, hit.Station).CompareTo((best.Distance, best.Station)) < 0)
                    ? Some((hit.Station, hit.Point, distance))
                    : held;
            })
            .Map(static hit => (hit.Station, hit.Point));

    private Seq<(double Station, Complex Point)> LineHits(Complex through, Complex direction)
        => Arcs.Map((arc, index) =>
            from point in arc.Circle.Crossings(through, direction, Tolerance)
            from local in arc.ParametersAt(point, Tolerance)
            select (Station: Station(index, local), Point: point)).Flatten();

    public Seq<(double First, double Second, Complex Point)> Crossings(ArcChain other) {
        double tolerance = double.Max(Tolerance, other.Tolerance);
        double firstAllowance = tolerance / Length;
        double secondAllowance = tolerance / other.Length;
        return (
            from first in Arcs.Index()
            let query = EnvelopeOf(first.Item, tolerance)
            from second in toSeq(other.Index.Query(query))
            from hit in first.Item.Crossings(second.Arc, tolerance)
            select (First: Seam(Station(first.Index, hit.First)), Second: other.Seam(other.Station(second.Index, hit.Second)), hit.Point))
            .OrderBy(static row => row.First).ThenBy(static row => row.Second)
            .Aggregate(Seq<(double First, double Second, Complex Point)>(), (held, row) =>
                held.Last.Exists(prior => double.Abs(prior.First - row.First) <= firstAllowance && double.Abs(prior.Second - row.Second) <= secondAllowance)
                    ? held
                    : held.Add(row));
    }

    private static STRtree<(CircularArc Arc, int Index)> Indexed(Seq<CircularArc> arcs) {
        STRtree<(CircularArc Arc, int Index)> tree = new();
        arcs.Map(static (arc, index) => (Item: arc, Index: index)).Iter(row => tree.Insert(EnvelopeOf(row.Item), (row.Item, row.Index)));
        tree.Build();
        return tree;
    }

    private static Envelope EnvelopeOf(CircularArc arc, double padding = 0d) {
        (Complex min, Complex max) = arc.Bounds;
        return new(min.Real - padding, max.Real + padding, min.Imaginary - padding, max.Imaginary + padding);
    }

    // --- [TRANSFORMS]

    public ArcChain Reversed() => new(Arcs.Rev().Map(static arc => arc.Reversed()).Strict(), Tolerance);

    public Fin<ArcChain> Joined(ArcChain next) => Validated(Arcs + next.Arcs, double.Max(Tolerance, next.Tolerance));

    public Fin<ArcChain> Symmetric(Complex through, Complex direction) => Mirrored(through, direction).Bind(mirror => Joined(mirror.Reversed()));

    public Fin<ArcChain> SubChain(double from, double to)
        => (from, to) switch {
            (not (>= 0d and <= 1d), _) or (_, not (>= 0d and <= 1d)) => Fault.Of(GeometryReason.OutOfRange, (from, to)),
            _ when from == to => Fault.Of(GeometryReason.Degenerate, (from, to)),
            _ when from > to => SubChain(to, from).Map(static chain => chain.Reversed()),
            _ => Slice(Found(from), Found(to)),
        };

    private Fin<ArcChain> Slice((int Index, double Local) start, (int Index, double Local) end)
        => Arcs.Skip(start.Index).Take(end.Index - start.Index + 1)
            .Map((arc, offset) => (Arc: arc, From: offset is 0 ? start.Local : 0d, To: start.Index + offset == end.Index ? end.Local : 1d))
            .Filter(part => part.From < part.To)
            .Map(part => part is { From: 0d, To: 1d } ? part.Arc : part.Arc.SubArc(part.From, part.To))
            .Traverse(identity).As().Bind(arcs => Validated(arcs, Tolerance));

    public Fin<ArcChain> Transformed(Complex origin, Complex scaleRotation) {
        double scale = Complex.Abs(scaleRotation);
        return Fault.Unless(Complex.IsFinite(origin) && scale is > 0d and < double.PositiveInfinity, GeometryReason.Degenerate, (origin, scaleRotation))
            .Bind(_ => Validated(Arcs.Map(arc => new CircularArc(origin + scaleRotation * arc.Center, origin + scaleRotation * arc.Start, arc.Sweep)), Tolerance * scale));
    }

    public Fin<ArcChain> Mirrored(Complex at, Complex direction) {
        double length = Complex.Abs(direction);
        Complex axis = direction / length;
        Complex rotation = axis * axis;
        Complex Reflect(Complex point) => at + rotation * Complex.Conjugate(point - at);
        return Fault.Unless(Complex.IsFinite(at) && length is > 0d and < double.PositiveInfinity, GeometryReason.Degenerate, (at, direction))
            .Bind(_ => Validated(Arcs.Map(arc => new CircularArc(Reflect(arc.Center), Reflect(arc.Start), -arc.Sweep)), Tolerance));
    }

    public Fin<ArcChain> Offset(double distance, ArcCorner corner) {
        Seq<(CircularArc Arc, int Index)> kept = Arcs.Map((arc, index) => arc.Offset(distance).Map(moved => (Arc: moved, Index: index))).Somes().Strict();
        return from ends in Fault.Unless(
                   IsClosed ? !kept.IsEmpty : kept.Head.Exists(static first => first.Index is 0) && kept.Last.Exists(last => last.Index == Arcs.Count - 1),
                   GeometryReason.OutOfRange, (distance, Arcs[0].Radius, Arcs[^1].Radius))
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
