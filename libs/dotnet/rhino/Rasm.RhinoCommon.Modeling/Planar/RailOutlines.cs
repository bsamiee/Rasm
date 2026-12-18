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
        => Calls.OnGeometry([subject.Inner, subject.Outer],
            from cuts in Calls.Each(Cuts.Map((line, index) =>
                from inner in Crossing(conditions, subject.Inner, line, line.From, index)
                from outer in Crossing(conditions, subject.Outer, line, line.To, index)
                select (Inner: inner, Outer: outer, Index: index)))
            from spans in IO.lift(Spans.Match(
                Some: spans => Calls.Each(spans, (span, index) =>
                    Fault.Unless(span.From >= 0 && span.From < cuts.Count && span.To >= 0 && span.To < cuts.Count, RhinoReason.OutOfRange, span, index).Map(_ => span)),
                None: () => {
                    Seq<int> ordered = toSeq(cuts.OrderBy(static cut => cut.Inner.Parameter)).Map(static cut => cut.Index).Strict();
                    return ordered.Zip(ordered.Tail, static (first, second) => (From: first, To: second));
                }))
            let aligned = Curve.DoDirectionsMatch(subject.Inner, subject.Outer)
            from outlines in Scopes.Transfer(spans.Map((span, index) => (First: cuts[span.From], Last: cuts[span.To], Span: span, Index: index))
                .Map(row => (from inner in Between(subject.Inner, row.First.Inner.Parameter, row.Last.Inner.Parameter, backward: false)
                             from outer in Between(subject.Outer, row.Last.Outer.Parameter, row.First.Outer.Parameter, backward: aligned)
                             from end in Scopes.Acquired(Calls.Of<Curve>(() => new LineCurve(row.Last.Inner.Point, row.Last.Outer.Point)))
                             from start in Scopes.Acquired(Calls.Of<Curve>(() => new LineCurve(row.First.Outer.Point, row.First.Inner.Point)))
                             from joined in new CurveCombination.Joined { PreserveDirection = true }.Run(conditions, [inner, end, outer, start])
                             from closed in Scopes.Transfer(joined.Only, curve => IO.lift(Fault.Unless(curve.IsClosed, RhinoReason.Declined, row.Span, row.Index).Map(_ => curve)))
                             select closed).Bracket()))
            select new Shapes<Curve>(outlines) { Sources = spans.Map(static span => Seq(span.From, span.To)).Strict() });

    private static IO<Curve> Between(Curve rail, double start, double end, bool backward) {
        bool reverse = rail.IsClosed ? backward : start > end;
        return from piece in Scopes.Acquired(Calls.Of(() => reverse ? rail.Trim(end, start) : rail.Trim(start, end)))
               from oriented in when(reverse, Calls.Accepted(piece.Reverse)).As()
               select piece;
    }

    internal static IO<(double Parameter, Point3d Point)> Crossing(Conditions conditions, Curve rail, Line cut, Point3d end, int index)
        => new CurveCrossing.WithLine(cut).Run(conditions, rail)
            .Bind(crossed => IO.lift(crossed.Nearest(end).MapFail(missing => Fault.Of(RhinoReason.Missing, cut, index, missing))))
            .Map(nearest => nearest switch {
                CurveEvent.Touch touch => (touch.Parameter, touch.OnCurve),
                CurveEvent.Overlap overlap when end.DistanceTo(overlap.OnCurve.End) < end.DistanceTo(overlap.OnCurve.Start) => (overlap.Domain.T1, overlap.OnCurve.End),
                CurveEvent.Overlap overlap => (overlap.Domain.T0, overlap.OnCurve.Start),
            });
}
