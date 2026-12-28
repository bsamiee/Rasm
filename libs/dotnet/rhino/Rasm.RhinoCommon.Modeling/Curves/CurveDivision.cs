using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record CurveDivision : IOperation<Curve, Shapes<Curve>> {
    public sealed record AtStations(Spacing Spacing) : CurveDivision;

    public sealed record By(params Seq<CurveCutter> Cutters) : CurveDivision;

    public sealed record Segments : CurveDivision;

    public sealed record Beziers : CurveDivision {
        public Option<double> CubicAccuracy { get; init; }
    }

    public IO<Shapes<Curve>> Run(Conditions conditions, Curve curve)
        => Calls.OnGeometry([curve, .. this is By division ? division.Cutters.Bind(static cutter => cutter.Geometry) : []], (this switch {
            AtStations { Spacing: var spacing } => IO.lift(() => spacing.On(conditions.Tolerances, curve)).Bind(stations => Calls.Many(() => curve.Split(stations))),
            By { Cutters: [Plane plane] } => Calls.Many(() => curve.Split(plane, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            By { Cutters: [Surface surface] } => Calls.Many(() => curve.Split(surface, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            By { Cutters: [Brep brep] } => Calls.Many(() => curve.Split(brep, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            By { Cutters: var cutters } =>
                from crossed in Calls.Each(cutters.Map(cutter => new CurveCrossing.With(cutter).Run(conditions, curve)))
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
