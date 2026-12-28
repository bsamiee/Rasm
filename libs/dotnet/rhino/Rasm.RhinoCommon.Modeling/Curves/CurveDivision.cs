using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record CurveDivision : IOperation<Curve, Shapes<Curve>> {
    public static CurveDivision Segments { get; } = new Plain();

    private sealed record Plain : CurveDivision;

    public sealed record AtStations(Spacing Spacing) : CurveDivision;

    public sealed record By(params Seq<CurveCutter> Cutters) : CurveDivision;

    public sealed record Beziers : CurveDivision {
        public Option<double> CubicAccuracy { get; init; }
    }

    public IO<Shapes<Curve>> Run(Conditions conditions, Curve curve)
        => Calls.OnGeometry([curve, .. this is By division ? division.Cutters.Bind(static cutter => cutter.Geometry) : []], (this switch {
            AtStations { Spacing: var spacing } => IO.lift(() => spacing.On(conditions.Tolerances, curve)).Bind(stations => Calls.Many(() => curve.Split(stations))),
            By { Cutters: var cutters } =>
                from crossed in Calls.Each(cutters.Map(cutter => new CurveCrossing(cutter).Run(conditions, curve)))
                let stations = crossed.Bind(static found => found.Events).Bind(static found => found.Parameters)
                from pieces in Calls.Many(() => curve.Split(stations))
                select pieces,
            Plain => Calls.Many(curve.DuplicateSegments),
            Beziers { CubicAccuracy: var accuracy } =>
                Scopes.Acquired(Calls.Many(() => accuracy.Match(
                        Some: tolerance => BezierCurve.CreateCubicBeziers(curve, tolerance, conditions.Tolerances.Angle),
                        None: () => BezierCurve.CreateBeziers(curve))))
                    .Bind(beziers => Calls.Many<Curve>(() => beziers.Map(static bezier => bezier.ToNurbsCurve())))
                    .Bracket(),
        }).Map(static pieces => new Shapes<Curve>(pieces)));
}
