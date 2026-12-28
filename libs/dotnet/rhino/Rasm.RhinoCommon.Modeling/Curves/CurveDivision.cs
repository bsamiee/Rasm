using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record CurveDivision : IOperation<Curve, Shapes<Curve>> {
    public sealed record AtStations(Spacing Spacing) : CurveDivision;

    public sealed record ByPlane(Plane Plane) : CurveDivision;

    public sealed record BySurface(Surface Surface) : CurveDivision;

    public sealed record ByBrep(Brep Brep) : CurveDivision;

    public sealed record ByCurves(Seq<Curve> Curves) : CurveDivision;

    public sealed record Segments : CurveDivision;

    public sealed record Beziers : CurveDivision {
        public Option<double> CubicAccuracy { get; init; }
    }

    public IO<Shapes<Curve>> Run(Conditions conditions, Curve curve)
        => Calls.OnGeometry(this switch {
            BySurface surface => [curve, surface.Surface],
            ByBrep brep => [curve, brep.Brep],
            ByCurves cutters => curve.Cons(cutters.Curves).Map(static GeometryBase (held) => held),
            AtStations or ByPlane or Segments or Beziers => [curve],
        }, (this switch {
            AtStations { Spacing: var spacing } => IO.lift(() => spacing.On(conditions.Tolerances, curve)).Bind(stations => Calls.Many(() => curve.Split(stations))),
            ByPlane { Plane: var plane } => Calls.Many(() => curve.Split(plane, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            BySurface { Surface: var surface } => Calls.Many(() => curve.Split(surface, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            ByBrep { Brep: var brep } => Calls.Many(() => curve.Split(brep, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            ByCurves { Curves: var cutters } =>
                from crossed in Calls.Each(cutters.Map(cutter => new CurveCrossing.WithCurve(cutter).Run(conditions, curve)))
                let stations = crossed.Bind(static events => events.Events).Bind(static found => found switch {
                    CurveEvent.Touch touch => Seq(touch.Parameter),
                    CurveEvent.Overlap overlap => Seq(overlap.Domain.T0, overlap.Domain.T1),
                })
                from pieces in Calls.Many(() => curve.Split(stations))
                select pieces,
            Segments => Calls.Many(curve.DuplicateSegments),
            Beziers { CubicAccuracy: var accuracy } =>
                Scopes.Acquired(Calls.Many(() => accuracy.Match(
                        Some: tolerance => BezierCurve.CreateCubicBeziers(curve, tolerance, conditions.Tolerances.Angle),
                        None: () => BezierCurve.CreateBeziers(curve))))
                    .Bind(beziers => Calls.Many<Curve>(() => beziers.Map(static bezier => bezier.ToNurbsCurve())))
                    .Bracket(),
        }).Map(static pieces => new Shapes<Curve>(pieces)));
}
