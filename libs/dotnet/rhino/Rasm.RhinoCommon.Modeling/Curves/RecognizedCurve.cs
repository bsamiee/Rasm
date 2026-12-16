using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [MODELS] --------------------------------------------------------------------------

public closed record RecognizedCurve {
    public sealed record Linear(Line Value) : RecognizedCurve;

    public sealed record Polygonal(Polyline Value) : RecognizedCurve;

    public sealed record Circular(Circle Value) : RecognizedCurve;

    public sealed record Arcuate(Arc Value) : RecognizedCurve;

    public sealed record Elliptic(Ellipse Value) : RecognizedCurve;

    public sealed record Parabolic(Point3d Focus, Point3d Start, Point3d End) : RecognizedCurve;

    public sealed record Hyperbolic(Point3d Focus1, Point3d Focus2, Point3d Center) : RecognizedCurve;

    public sealed record Planar(Plane Value) : RecognizedCurve;

    public static Option<RecognizedCurve> Of(Tolerances tolerances, Curve curve) {
        double tolerance = tolerances.Absolute;
        return curve switch {
            _ when curve.IsShort(tolerance) => None,
            _ when curve.IsLinear(tolerance) => new Linear(new Line(curve.PointAtStart, curve.PointAtEnd)),
            _ when curve.TryGetPolyline(out Polyline polygon) => new Polygonal(polygon),
            _ when curve.TryGetCircle(out Circle circle, tolerance) => new Circular(circle),
            _ when curve.TryGetArc(out Arc arc, tolerance) => new Arcuate(arc),
            _ when curve.TryGetEllipse(out Ellipse ellipse, tolerance) => new Elliptic(ellipse),
            _ => curve.GetConicSectionType(out Point3d first, out Point3d second, out Point3d center) switch {
                ConicSectionType.Parabola => new Parabolic(first, curve.PointAtStart, curve.PointAtEnd),
                ConicSectionType.Hyperbola => new Hyperbolic(first, second, center),
                ConicSectionType.Unknown or ConicSectionType.Circle or ConicSectionType.Ellipse =>
                    curve.TryGetPlane(out Plane plane, tolerance) ? new Planar(plane) : Option<RecognizedCurve>.None,
            },
        };
    }

    public Option<IO<Curve>> ToCurve() {
        Func<Curve?>? create = this switch {
            Linear line => () => new LineCurve(line.Value),
            Polygonal polygon => () => new PolylineCurve(polygon.Value),
            Circular circle => () => new ArcCurve(circle.Value),
            Arcuate arc => () => new ArcCurve(arc.Value),
            Elliptic ellipse => () => NurbsCurve.CreateFromEllipse(ellipse.Value),
            Parabolic parabola => () => NurbsCurve.CreateParabolaFromFocus(parabola.Focus, parabola.Start, parabola.End),
            Hyperbolic or RecognizedCurve.Planar => null,
        };
        return Optional(create).Map(static make => Products.Of(make));
    }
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
        => Products.OnGeometry([curve], IO.lift(() => Native.Rows<Plane, Plane>(curve.ObjectType, static plane => plane, planes =>
            ModelingNative.rhino_curve_symmetry_read((void*)Interop.NativeGeometryConstPointer(curve), tolerances.Absolute, tolerances.Angle, *planes), curve)));
}

public sealed record CurveComparison(
    (double Distance, double OnFirst, double OnSecond) Maximum, (double Distance, double OnFirst, double OnSecond) Minimum, bool SameDirection) {
    public static Fin<CurveComparison> Of(Tolerances tolerances, Curve first, Curve second)
        => Curve.GetDistancesBetweenCurves(first, second, tolerances.Absolute, out double maximum, out double maximumFirst, out double maximumSecond, out double minimum, out double minimumFirst, out double minimumSecond)
            ? new CurveComparison((maximum, maximumFirst, maximumSecond), (minimum, minimumFirst, minimumSecond), Curve.DoDirectionsMatch(first, second))
            : Fault.Of(RhinoReason.Declined, tolerances.Absolute);

    public static Fin<RegionContainment> Containment(Tolerances tolerances, Curve first, Curve second, Plane plane)
        => from planar in Coplanar(tolerances, first, second, plane)
           from closed in Products.Each(Seq(first, second), static (curve, index) => Fault.Unless(curve.IsClosed, RhinoReason.Mismatched, nameof(Curve.IsClosed), index))
           select Curve.PlanarClosedCurveRelationship(first, second, plane, tolerances.Absolute);

    public static Fin<bool> Collides(Tolerances tolerances, Curve first, Curve second, Plane plane)
        => Coplanar(tolerances, first, second, plane).Map(_ => Curve.PlanarCurveCollision(first, second, plane, tolerances.Absolute));

    private static Fin<Unit> Coplanar(Tolerances tolerances, Curve first, Curve second, Plane plane)
        => Fault.Unless(plane.IsValid, RhinoReason.Invalid, plane).Bind(_ =>
            Products.Each(Seq(first, second), (curve, index) => Fault.Unless(curve.IsInPlane(plane, tolerances.Absolute), RhinoReason.Mismatched, plane, index)).Map(static _ => unit));
}
