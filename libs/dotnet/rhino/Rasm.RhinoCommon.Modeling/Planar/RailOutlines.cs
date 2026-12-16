using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Intersections;

namespace Rasm.RhinoCommon.Modeling.Planar;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RailOutlines(Seq<(Line Opening, Line Closing)> Cuts) : IOperation<(Curve Inner, Curve Outer), Shapes<Curve>> {
    public IO<Shapes<Curve>> Run(Conditions conditions, (Curve Inner, Curve Outer) subject)
        => Products.Transfer(Cuts.Map((pair, index) =>
                (from opening in Crossed(conditions, subject, pair.Opening, index)
                 from closing in Crossed(conditions, subject, pair.Closing, index)
                 from inner in Products.Acquired(Between(subject.Inner, opening.Inner.Parameter, closing.Inner.Parameter))
                 from outer in Products.Acquired(Between(subject.Outer, opening.Outer.Parameter, closing.Outer.Parameter))
                 from sides in Products.Acquired(Products.Many<Curve>(() => Seq(
                     new LineCurve(closing.Inner.Point, closing.Outer.Point),
                     new LineCurve(opening.Outer.Point, opening.Inner.Point))))
                 from joined in new CurveCombination.Joined().Run(conditions, Seq(inner, outer) + sides)
                 from only in joined.Only
                 select only).Bracket()))
            .Map(static outlines => new Shapes<Curve>(outlines) { Sources = outlines.Map(static (_, index) => Seq(index)).Strict() });

    private static IO<Curve> Between(Curve rail, double from, double to) => Products.Of(() => rail.Trim(new Interval(double.Min(from, to), double.Max(from, to))));

    private static IO<((double Parameter, Point3d Point) Inner, (double Parameter, Point3d Point) Outer)> Crossed(Conditions conditions, (Curve Inner, Curve Outer) rails, Line cut, int index)
        => from inner in Crossing(conditions, rails.Inner, cut, cut.From, index)
           from outer in Crossing(conditions, rails.Outer, cut, cut.To, index)
           select (inner, outer);

    private static IO<(double Parameter, Point3d Point)> Crossing(Conditions conditions, Curve rail, Line cut, Point3d end, int index)
        => new CurveCrossing.WithLine(cut).Run(conditions, rail)
            .Bind(crossed => IO.lift(crossed.Nearest(end).MapFail(missing => Fault.Of(RhinoReason.Missing, cut, index, missing))))
            .Map(static nearest => nearest switch {
                CurveEvent.Touch touch => (touch.Parameter, touch.OnCurve),
                CurveEvent.Overlap overlap => (overlap.Domain.T0, overlap.OnCurve.Start),
            });
}
