using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Intersections;

namespace Rasm.RhinoCommon.Modeling.Planar;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RailOutlines(Seq<Line> Cuts) : IOperation<(Curve Inner, Curve Outer), Shapes<Curve>> {
    public Option<Seq<(int From, int To)>> Spans { get; init; }

    public IO<Shapes<Curve>> Run(Conditions conditions, (Curve Inner, Curve Outer) subject)
        => Products.OnGeometry([subject.Inner, subject.Outer],
            from cuts in Products.Each(Cuts.Map((line, index) =>
                from inner in Crossing(conditions, subject.Inner, line, line.From, index)
                from outer in Crossing(conditions, subject.Outer, line, line.To, index)
                select (Inner: inner, Outer: outer, Index: index)))
            from spans in IO.lift(Spans.Match(
                Some: spans => Products.Each(spans, (span, index) =>
                    Fault.Unless(span.From >= 0 && span.From < cuts.Count && span.To >= 0 && span.To < cuts.Count, RhinoReason.OutOfRange, span, index).Map(_ => span)),
                None: () => {
                    Seq<int> ordered = toSeq(cuts.OrderBy(static cut => cut.Inner.Parameter)).Map(static cut => cut.Index).Strict();
                    return Fin.Succ(ordered.Zip(ordered.Skip(1), static (first, second) => (From: first, To: second)));
                }))
            from outlines in Products.Transfer(spans.Map((span, index) => {
                (var first, var last) = (cuts[span.From], cuts[span.To]);
                return (from inner in Products.Acquired(Between(subject.Inner, first.Inner.Parameter, last.Inner.Parameter))
                        from outer in Products.Acquired(Between(subject.Outer, last.Outer.Parameter, first.Outer.Parameter))
                        from end in Products.Acquired(Products.Of<Curve>(() => new LineCurve(last.Inner.Point, last.Outer.Point)))
                        from start in Products.Acquired(Products.Of<Curve>(() => new LineCurve(first.Outer.Point, first.Inner.Point)))
                        from joined in new CurveCombination.Joined { PreserveDirection = true }.Run(conditions, [inner, end, outer, start])
                        from closed in Products.Transfer(joined.Only, curve => IO.lift(Fault.Unless(curve.IsClosed, RhinoReason.Declined, span, index).Map(_ => curve)))
                        select closed).Bracket();
            }))
            select new Shapes<Curve>(outlines) { Sources = spans.Map(static span => Seq(span.From, span.To)).Strict() });

    private static IO<Curve> Between(Curve rail, double start, double end)
        => Products.Transfer(Products.Of(() => rail.Trim(double.Min(start, end), double.Max(start, end))),
            piece => when(start > end, Products.Accepted(piece.Reverse)).As().Map(_ => piece));

    private static IO<(double Parameter, Point3d Point)> Crossing(Conditions conditions, Curve rail, Line cut, Point3d end, int index)
        => new CurveCrossing.WithLine(cut).Run(conditions, rail)
            .Bind(crossed => IO.lift(crossed.Nearest(end).MapFail(missing => Fault.Of(RhinoReason.Missing, cut, index, missing))))
            .Map(nearest => nearest switch {
                CurveEvent.Touch touch => (touch.Parameter, touch.OnCurve),
                CurveEvent.Overlap overlap when end.DistanceTo(overlap.OnCurve.End) < end.DistanceTo(overlap.OnCurve.Start) => (overlap.Domain.T1, overlap.OnCurve.End),
                CurveEvent.Overlap overlap => (overlap.Domain.T0, overlap.OnCurve.Start),
            });
}
