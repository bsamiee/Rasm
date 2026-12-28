namespace Rasm.Geometry.Curves;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Interlacing {
    private const double Grazing = 1e-6d;

    private readonly record struct Crossing(int First, double FirstAt, int Second, double SecondAt);

    private readonly record struct Visit(double At, int Crossing, bool Second);

    public static Fin<Seq<(ParametricCurve Strand, bool Over)>> Interlaced(Seq<ParametricCurve> curves, double tolerance)
        => from extents in curves.Traverse(curve => curve.Extent(tolerance).Bind(box => box.Inflated(tolerance))).As()
           from crossings in Pairs(extents.Strict()).Traverse(pair => Crossed(curves, pair, tolerance)).As().Map(static found => found.Flatten().Strict())
           let visits = curves.Map((_, curve) => Visits(crossings, curve)).Strict()
           let ranks = toHashMap(visits.Bind(static along => along.Map(static (visit, rank) => ((visit.Crossing, visit.Second), rank))))
           let turns = crossings.Map((crossing, index) => (crossing.First, crossing.Second, Turned: int.IsEvenInteger(ranks[(index, false)] + ranks[(index, true)]))).Strict()
           let flipped = Enumerable.Range(0, curves.Count).Aggregate(HashMap<int, bool>(), (held, curve) => held.ContainsKey(curve) ? held : Spread(turns, held.Add(curve, valueToAdd: false), [curve]))
           from woven in turns.Map((turn, index) => Fault.Unless((flipped[turn.First] != flipped[turn.Second]) == turn.Turned, GeometryReason.Shape, (crossings[index].FirstAt, crossings[index].SecondAt), index)).Traverse(identity).As()
           from strands in curves.Map((curve, index) => Cut(curve, visits[index].Map(static visit => visit.At).Strict(), tolerance)
               .Map(cut => cut.Map((strand, rank) => (Strand: strand, Over: int.IsOddInteger(rank) != flipped[index])))).Traverse(identity).As()
           select strands.Flatten().Strict();

    // --- [CROSSINGS]

    private static Seq<(int First, int Second)> Pairs(Seq<Bounds> extents)
        => toSeq(from first in Enumerable.Range(0, extents.Count)
                 from second in Enumerable.Range(first, extents.Count - first)
                 where extents[first].Intersects(extents[second])
                 select (First: first, Second: second)).Strict();

    private static Fin<Seq<Crossing>> Crossed(Seq<ParametricCurve> curves, (int First, int Second) pair, double tolerance)
        => (pair.First == pair.Second ? curves[pair.First].Crossings(tolerance) : curves[pair.First].Crossings(curves[pair.Second], tolerance))
            .Map(found => found.Filter(static hit => (from first in hit.First.Tangent from second in hit.Second.Tangent select double.Abs(first.Dot(second))).Exists(static cosine => cosine < 1d - Grazing))
                .Map(hit => new Crossing(pair.First, hit.First.Parameter, pair.Second, hit.Second.Parameter)).Strict());

    private static Seq<Visit> Visits(Seq<Crossing> crossings, int curve)
        => toSeq(crossings.Map(static (crossing, index) => (Crossing: crossing, Index: index)).Bind(row =>
                (row.Crossing.First == curve ? Seq(new Visit(row.Crossing.FirstAt, row.Index, Second: false)) : [])
                + (row.Crossing.Second == curve ? Seq(new Visit(row.Crossing.SecondAt, row.Index, Second: true)) : []))
            .OrderBy(static visit => visit.At)).Strict();

    private static HashMap<int, bool> Spread(Seq<(int First, int Second, bool Turned)> turns, HashMap<int, bool> flipped, Seq<int> edge) {
        HashMap<int, bool> reached = edge.Fold(flipped, (held, curve) => turns.Fold(held, (seen, turn) =>
            turn.First == curve ? seen.TryAdd(turn.Second, seen[curve] != turn.Turned)
            : turn.Second == curve ? seen.TryAdd(turn.First, seen[curve] != turn.Turned)
            : seen));
        return reached.Count == flipped.Count ? reached : Spread(turns, reached, toSeq(reached.Keys.Where(curve => !flipped.ContainsKey(curve))).Strict());
    }

    // --- [STRANDS]

    private static Fin<Seq<ParametricCurve>> Cut(ParametricCurve curve, Seq<double> visits, double tolerance) {
        (double start, double end, double period) = (curve.Domain.Start, curve.Domain.End, curve.Domain.Length);
        Seq<double> inner = visits.Zip(visits.Tail).Map(pair => Between(pair.First, pair.Second)).Strict();
        return inner.IsEmpty ? Seq(curve)
            : (curve.At(start) - curve.At(end)).Norm <= tolerance ? Pieces(Between(visits[^1], visits[0] + period) switch {
                var seam when seam > end => seam - period,
                var seam => seam,
            })
            : inner.Add(end).Zip(start.Cons(inner)).Map(span => Piece(span.Second, span.First)).Traverse(identity).As();

        Fin<Seq<ParametricCurve>> Pieces(double seam) => inner.Add(seam).Zip(seam.Cons(inner)).Map(span => Piece(span.Second, span.First)).Traverse(identity).As();

        double Between(double from, double to) {
            Seq<double> stops = from.Cons((curve.Joins + curve.Joins.Map(join => join + period)).Filter(join => join > from && join < to)).Add(to).Strict();
            (double low, double high) = stops.Zip(stops.Tail).MaxBy(static smooth => smooth.Second - smooth.First);
            return double.Lerp(low, high, 0.5d);
        }

        Fin<ParametricCurve> Piece(double first, double last)
            => first < last
                ? ParametricCurve.Trimmed.Validated(curve, ParameterSpan.Of(first, last)).Map<ParametricCurve>(static piece => piece)
                : from before in ParametricCurve.Trimmed.Validated(curve, ParameterSpan.Of(first, end))
                  from after in ParametricCurve.Trimmed.Validated(curve, ParameterSpan.Of(start, last))
                  from joined in ParametricCurve.Joined.Validated([before, after], tolerance)
                  select (ParametricCurve)joined;
    }
}
