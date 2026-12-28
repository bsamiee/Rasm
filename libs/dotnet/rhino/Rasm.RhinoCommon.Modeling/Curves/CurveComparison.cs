using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CurveComparison(
    (double Distance, double OnFirst, double OnSecond) Maximum, (double Distance, double OnFirst, double OnSecond) Minimum, bool SameDirection) {
    public static Fin<CurveComparison> Of(Tolerances tolerances, Curve first, Curve second)
        => Curve.GetDistancesBetweenCurves(first, second, tolerances.Absolute,
                out double maximum, out double maximumFirst, out double maximumSecond, out double minimum, out double minimumFirst, out double minimumSecond)
            ? new CurveComparison((maximum, maximumFirst, maximumSecond), (minimum, minimumFirst, minimumSecond), Curve.DoDirectionsMatch(first, second))
            : Fault.Of(RhinoReason.Declined, tolerances.Absolute);

    public static Fin<RegionContainment> Containment(Tolerances tolerances, Curve first, Curve second, Plane plane)
        => from planar in Coplanar(tolerances, first, second, plane)
           from closed in Calls.Each(Seq(first, second), static (curve, index) => Fault.Unless(curve.IsClosed, RhinoReason.Mismatched, nameof(Curve.IsClosed), index))
           select Curve.PlanarClosedCurveRelationship(first, second, plane, tolerances.Absolute);

    public static Fin<bool> Collides(Tolerances tolerances, Curve first, Curve second, Plane plane)
        => Coplanar(tolerances, first, second, plane).Map(_ => Curve.PlanarCurveCollision(first, second, plane, tolerances.Absolute));

    private static Fin<Unit> Coplanar(Tolerances tolerances, Curve first, Curve second, Plane plane)
        => Fault.Unless(plane.IsValid, RhinoReason.Invalid, plane).Bind(_ =>
            Calls.Each(Seq(first, second), (curve, index) => Fault.Unless(curve.IsInPlane(plane, tolerances.Absolute), RhinoReason.Mismatched, plane, index)).Map(static _ => unit));
}
