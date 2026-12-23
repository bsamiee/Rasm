using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union RecognizedCurve(Line, Polyline, Circle, Arc, Ellipse, RecognizedCurve.Parabolic, RecognizedCurve.Hyperbolic, Plane) {
    public sealed record Parabolic(Point3d Focus, Point3d Start, Point3d End);

    public sealed record Hyperbolic(Point3d Focus1, Point3d Focus2, Point3d Center);

    public static Option<RecognizedCurve> Of(Tolerances tolerances, Curve curve) {
        double tolerance = tolerances.Absolute;
        return curve switch {
            _ when curve.IsShort(tolerance) => None,
            _ when curve.IsLinear(tolerance) => Some<RecognizedCurve>(new Line(curve.PointAtStart, curve.PointAtEnd)),
            _ when curve.TryGetPolyline(out Polyline polygon) => Some<RecognizedCurve>(polygon),
            _ when curve.TryGetCircle(out Circle circle, tolerance) => Some<RecognizedCurve>(circle),
            _ when curve.TryGetArc(out Arc arc, tolerance) => Some<RecognizedCurve>(arc),
            _ when curve.TryGetEllipse(out Ellipse ellipse, tolerance) => Some<RecognizedCurve>(ellipse),
            _ => curve.GetConicSectionType(out Point3d first, out Point3d second, out Point3d center) switch {
                ConicSectionType.Parabola => Some<RecognizedCurve>(new Parabolic(first, curve.PointAtStart, curve.PointAtEnd)),
                ConicSectionType.Hyperbola => Some<RecognizedCurve>(new Hyperbolic(first, second, center)),
                ConicSectionType.Unknown or ConicSectionType.Circle or ConicSectionType.Ellipse => Conversions.Present<RecognizedCurve>(curve.TryGetPlane(out Plane plane, tolerance), plane),
            },
        };
    }

    public Option<IO<Curve>> ToCurve()
        => this switch {
            Line line => Calls.Of<Curve>(() => new LineCurve(line)),
            Polyline polygon => Calls.Of<Curve>(() => new PolylineCurve(polygon)),
            Circle circle => Calls.Of<Curve>(() => new ArcCurve(circle)),
            Arc arc => Calls.Of<Curve>(() => new ArcCurve(arc)),
            Ellipse ellipse => Calls.Of<Curve>(() => NurbsCurve.CreateFromEllipse(ellipse)),
            Parabolic parabola => Calls.Of<Curve>(() => NurbsCurve.CreateParabolaFromFocus(parabola.Focus, parabola.Start, parabola.End)),
            Hyperbolic or Plane or null => None,
        };
}

public closed record CurveSymmetry {
    public sealed record Reflection(Plane Mirror) : CurveSymmetry;

    public sealed record Rotation(Plane Axis, Option<double> Radius) : CurveSymmetry;

    internal rhino_curve_symmetrize Lowered(double tolerance)
        => this switch {
            Reflection { Mirror: var mirror } => new() { plane = mirror, radius = RhinoMath.UnsetValue, tolerance = tolerance, rotate = false },
            Rotation { Axis: var axis, Radius: var radius } => new() { plane = axis, radius = Conversions.Unset(radius), tolerance = tolerance, rotate = true },
        };

    public static unsafe IO<Seq<Plane>> Mirrors(Tolerances tolerances, NurbsCurve curve)
        => Calls.OnGeometry([curve], IO.lift(() => Native.Rows<Plane, Plane>(curve.ObjectType, static plane => plane, planes =>
            ModelingNative.rhino_curve_symmetry_read((void*)Interop.NativeGeometryConstPointer(curve), tolerances.Absolute, tolerances.Angle, *planes), curve)));
}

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
