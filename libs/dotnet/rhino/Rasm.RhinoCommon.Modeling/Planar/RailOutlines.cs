using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Planar;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RailOutlines(Seq<Line> Cuts) : IOperation<(Curve Inner, Curve Outer), Shapes<Curve>> {
    public IO<Shapes<Curve>> Run(Conditions conditions, (Curve Inner, Curve Outer) subject)
        => (from crossings in Cuts.Map((cut, index) =>
                    from inner in Crossing(conditions.Tolerances, subject.Inner, cut, cut.From, index)
                    from outer in Crossing(conditions.Tolerances, subject.Outer, cut, cut.To, index)
                    select (Index: index, Inner: inner, Outer: outer))
                .Traverse(identity)
                .As()
            let ordered = toSeq(crossings.OrderBy(static crossing => crossing.Inner.Parameter)).Strict()
            from outlines in Products.Transfer(ordered.Zip(ordered.Tail).Map(pair =>
                (from inner in Products.Acquired(Products.Of(() => subject.Inner.Trim(new Interval(pair.First.Inner.Parameter, pair.Second.Inner.Parameter))))
                 from outer in Products.Acquired(Products.Of(() => subject.Outer.Trim(new Interval(
                     double.Min(pair.First.Outer.Parameter, pair.Second.Outer.Parameter), double.Max(pair.First.Outer.Parameter, pair.Second.Outer.Parameter)))))
                 from closing in Products.Acquired(Products.Many<Curve>(() => Seq(
                     new LineCurve(pair.Second.Inner.Point, pair.Second.Outer.Point),
                     new LineCurve(pair.First.Outer.Point, pair.First.Inner.Point))))
                 from joined in new CurveCombination.Joined().Run(conditions, Seq(inner, outer) + closing)
                 from only in joined.Only
                 select only).Bracket()))
            select new Shapes<Curve>(outlines) { Sources = ordered.Zip(ordered.Tail).Map(static pair => Seq(pair.First.Index, pair.Second.Index)).Strict() }).Bracket();

    private static IO<(double Parameter, Point3d Point)> Crossing(Tolerances tolerances, Curve rail, Line cut, Point3d end, int index)
        => (from events in Products.Acquired(Products.Of(() => Intersection.CurveLine(rail, cut, tolerances.Absolute, tolerances.Absolute)))
            from nearest in IO.lift(toSeq(events.OrderBy(crossing => crossing.PointA.DistanceTo(end)))
                .Head
                .Map(static crossing => (crossing.ParameterA, crossing.PointA))
                .ToFin(Fault.Of(RhinoReason.Missing, cut, index)))
            select nearest).Bracket();
}
