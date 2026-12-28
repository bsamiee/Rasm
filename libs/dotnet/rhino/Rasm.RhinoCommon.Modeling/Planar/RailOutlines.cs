using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Modeling.Planar;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union RailCuts(Seq<Line>, Seq<(double Inner, double Outer)>, Spacing);

public sealed record RailOutlineShapes(params Seq<Curve> Values) : Shapes<Curve>(Values) {
    public Seq<(double Inner, double Outer, Line Line)> Cuts { get; init; }
}

public sealed record RailOutlines(RailCuts Cuts) : IOperation<(Curve Inner, Curve Outer), RailOutlineShapes> {
    public Option<Seq<(int From, int To)>> Spans { get; init; }

    public IO<RailOutlineShapes> Run(Conditions conditions, (Curve Inner, Curve Outer) subject)
        => Calls.OnGeometry([subject.Inner, subject.Outer], (Cuts switch {
            Seq<Line> lines => Calls.Each(lines.Map((line, index) =>
                from inner in Crossing(conditions, subject.Inner, line, line.From, index)
                from outer in Crossing(conditions, subject.Outer, line, line.To, index)
                select (Inner: inner, Outer: outer))),
            Seq<ValueTuple<double, double>> places => IO.pure(places),
            Spacing spacing => IO.lift(() => spacing.On(conditions.Tolerances, subject.Inner))
                .Bind(stations => Calls.Each(stations.Map((station, index) => Squared(conditions, subject, station, index)))),
            null => IO.fail<Seq<(double Inner, double Outer)>>(Fault.Of(RhinoReason.Missing, nameof(RailCuts))),
        }).Bind(places => Outlined(conditions, subject, places)));

    private static IO<(double Inner, double Outer)> Squared(Conditions conditions, (Curve Inner, Curve Outer) rails, double station, int index)
        => from square in IO.lift(() => {
            (Point3d foot, Vector3d tangent) = (rails.Inner.PointAt(station), rails.Inner.TangentAt(station));
            return rails.Outer.Parameter(foot).Map(rails.Outer.PointAt).Map(near => new Line(foot, near - foot - (near - foot) * tangent * tangent))
                .Bind(line => Fault.Unless(line.IsValid, RhinoReason.Invalid, line, index).Map(_ => line));
        })
           from outer in Crossing(conditions, rails.Outer, square, square.To, index)
           select (station, outer);

    private IO<RailOutlineShapes> Outlined(Conditions conditions, (Curve Inner, Curve Outer) rails, Seq<(double Inner, double Outer)> places)
        => from cuts in IO.lift(() => Calls.Each(places, (at, index) =>
                from within in Fault.Unless(rails.Inner.Domain.IncludesParameter(at.Inner) && rails.Outer.Domain.IncludesParameter(at.Outer), RhinoReason.OutOfRange, at, index)
                let line = new Line(rails.Inner.PointAt(at.Inner), rails.Outer.PointAt(at.Outer))
                from valid in Fault.Unless(line.IsValid, RhinoReason.Invalid, line, index)
                select (at.Inner, at.Outer, Line: line)))
           from chosen in IO.lift(Spans.Match(
                Some: given => Calls.Each(given, (span, index) =>
                    Fault.Unless(span.From != span.To && span.From >= 0 && span.From < cuts.Count && span.To >= 0 && span.To < cuts.Count,
                        RhinoReason.OutOfRange, span, index).Map(_ => span)),
                None: () => {
                    Seq<int> ordered = toSeq(cuts.Index().OrderBy(static cut => cut.Item.Inner).Select(static cut => cut.Index)).Strict();
                    return ordered.Zip(ordered.Tail, static (first, second) => (From: first, To: second));
                }))
           from aligned in IO.lift(() => rails.Outer.IsClosed && Curve.DoDirectionsMatch(rails.Inner, rails.Outer))
           from outlines in Scopes.Transfer(chosen.Map((span, index) => (First: cuts[span.From], Last: cuts[span.To], Span: span, Index: index))
                .Map(row => (from inner in Scopes.Acquired(Between(rails.Inner, row.First.Inner, row.Last.Inner, backward: false))
                             from outer in Scopes.Acquired(Between(rails.Outer, row.Last.Outer, row.First.Outer, backward: aligned))
                             from closed in new CurveCombination.Chained { Closed = true, PreserveDirection = true }.Single(conditions, [inner, outer])
                             select closed).Bracket().MapFail(error => Fault.Of(RhinoReason.Declined, row.Span, row.Index, error))))
           select new RailOutlineShapes(outlines) { Sources = chosen.Map(static span => Seq(span.From, span.To)).Strict(), Cuts = cuts };

    private static IO<Curve> Between(Curve rail, double start, double end, bool backward)
        => IO.lift(() => rail.IsClosed ? backward : start > end)
            .Bind(reverse => Scopes.Transfer(Calls.Of(() => reverse ? rail.Trim(end, start) : rail.Trim(start, end)), piece =>
                when(reverse, Calls.Accepted(piece.Reverse)).As().Map(_ => piece)));

    private static IO<double> Crossing(Conditions conditions, Curve rail, Line cut, Point3d end, int index)
        => new CurveCrossing(cut).Run(conditions, rail)
            .Bind(crossed => IO.lift(() => crossed.Nearest(rail, end).Map(static hit => hit.Parameter)
                .MapFail(missing => Fault.Of(RhinoReason.Missing, cut, index, missing))));
}
