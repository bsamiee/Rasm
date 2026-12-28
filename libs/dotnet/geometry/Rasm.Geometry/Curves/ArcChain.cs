using System.Numerics;
using NetTopologySuite.Geometries;
using NetTopologySuite.Index.Strtree;

namespace Rasm.Geometry.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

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

    public Seq<double> Stations => toSeq(Reached).Tail.Map(reached => reached / Length);

    // --- [CREATION]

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
        => turns.Map(static (turn, index) => (Turn: turn, Index: index)).FoldM(Seq<CircularArc>(),
                (arcs, row) => row.Turn.Resolve(arcs.Last, start, turns.At(row.Index + 1), tolerance, row.Index)
                    .Map(next => next.Match(arcs.Add, () => arcs))).As()
            .Bind(arcs => Validated(arcs, tolerance));

    // --- [STATIONS]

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

    public Fin<Seq<(double Along, Complex Point, Complex Tangent, int Index)>> Sample(double chordTolerance, int minimumPerArc = 1)
        => CircularArc.Sampling(chordTolerance, minimumPerArc).Bind(_ => Arcs.Map((arc, index) => arc.Sampled(chordTolerance, minimumPerArc)
                .Map(samples => (index > 0 ? samples.Tail : samples).Map(sample =>
                    (Station(index, sample.Parameter), sample.Point, sample.Tangent, index))))
            .Traverse(identity).As().Map(static groups => groups.Flatten().Strict()));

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

    public Fin<ArcChain> SubChain(double from, double to)
        => (from, to) switch {
            (not (>= 0d and <= 1d), _) or (_, not (>= 0d and <= 1d)) => new GeometryReason.Range<(double, double)>((from, to)),
            _ when from == to => new GeometryReason.Degenerate<(double, double)>((from, to)),
            _ when from > to => SubChain(to, from).Map(static chain => chain.Reversed()),
            _ => Slice(Locate(from), Locate(to)),
        };

    private Fin<ArcChain> Slice((int Index, double Local) start, (int Index, double Local) end)
        => Arcs.Skip(start.Index).Take(end.Index - start.Index + 1)
            .Map((arc, offset) => (Arc: arc, From: offset is 0 ? start.Local : 0d, To: start.Index + offset == end.Index ? end.Local : 1d))
            .Filter(part => part.From < part.To)
            .Map(part => part is { From: 0d, To: 1d } ? part.Arc : part.Arc.SubArc(part.From, part.To))
            .Traverse(identity).As().Bind(arcs => Validated(arcs, Tolerance));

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
