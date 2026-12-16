using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record RecognizedCurve {
    public sealed record Linear(Line Value) : RecognizedCurve;

    public sealed record Polygonal(Polyline Value) : RecognizedCurve;

    public sealed record Circular(Circle Value) : RecognizedCurve;

    public sealed record Arcuate(Arc Value) : RecognizedCurve;

    public sealed record Elliptic(Ellipse Value) : RecognizedCurve;

    public sealed record Parabolic(Point3d Focus, Point3d Start, Point3d End) : RecognizedCurve;

    public sealed record Hyperbolic(Point3d Focus1, Point3d Focus2, Point3d Center) : RecognizedCurve;

    public sealed record Planar(Plane Value) : RecognizedCurve;

    public static Option<RecognizedCurve> Of(Tolerances tolerances, Curve curve)
        => curve.IsShort(tolerances.Absolute) ? Option<RecognizedCurve>.None
        : curve.PointAtStart.DistanceTo(curve.PointAtEnd) > tolerances.Absolute && curve.IsLinear(tolerances.Absolute) ? new Linear(new Line(curve.PointAtStart, curve.PointAtEnd))
        : curve.TryGetPolyline(out Polyline polyline) ? new Polygonal(polyline)
        : curve.TryGetCircle(out Circle circle, tolerances.Absolute) ? new Circular(circle)
        : curve.TryGetArc(out Arc arc, tolerances.Absolute) ? new Arcuate(arc)
        : curve.TryGetEllipse(out Ellipse ellipse, tolerances.Absolute) ? new Elliptic(ellipse)
        : curve.GetConicSectionType(out Point3d focus1, out Point3d focus2, out Point3d center) switch {
            ConicSectionType.Parabola => new Parabolic(focus1, curve.PointAtStart, curve.PointAtEnd),
            ConicSectionType.Hyperbola => new Hyperbolic(focus1, focus2, center),
            ConicSectionType.Unknown or ConicSectionType.Circle or ConicSectionType.Ellipse =>
                curve.TryGetPlane(out Plane plane, tolerances.Absolute) ? new Planar(plane) : Option<RecognizedCurve>.None,
        };

    public Option<IO<Curve>> ToCurve()
        => this switch {
            Linear { Value: var line } => Some(Products.Of<Curve>(() => new LineCurve(line))),
            Polygonal { Value: var polyline } => Some(Products.Of<Curve>(() => new PolylineCurve(polyline))),
            Circular { Value: var circle } => Some(Products.Of<Curve>(() => new ArcCurve(circle))),
            Arcuate { Value: var arc } => Some(Products.Of<Curve>(() => new ArcCurve(arc))),
            Elliptic { Value: var ellipse } => Some(Products.Of<Curve>(() => NurbsCurve.CreateFromEllipse(ellipse))),
            Parabolic { Focus: var focus, Start: var start, End: var end } => Some(Products.Of<Curve>(() => NurbsCurve.CreateParabolaFromFocus(focus, start, end))),
            Hyperbolic or RecognizedCurve.Planar => Option<IO<Curve>>.None,
        };
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record CurveSymmetry {
    public sealed record Reflection(Plane Mirror) : CurveSymmetry;

    public sealed record Rotation(Plane Axis, Option<double> Radius) : CurveSymmetry;

    internal rasm_rhino_curve_symmetrize Lowered(double tolerance)
        => this switch {
            Reflection { Mirror: var mirror } => new() { plane = mirror, radius = RhinoMath.UnsetValue, tolerance = tolerance, rotate = false },
            Rotation { Axis: var axis, Radius: var radius } => new() { plane = axis, radius = Conversions.Unset(radius), tolerance = tolerance, rotate = true },
        };

    public static unsafe IO<Seq<Plane>> Mirrors(Tolerances tolerances, NurbsCurve curve)
        => Products.OnGeometry([curve], IO.lift(() => Native.Rows<Plane, Plane>(curve.ObjectType, static plane => plane, planes =>
            ModelingNative.rasm_rhino_curve_symmetry_read((void*)Interop.NativeGeometryConstPointer(curve), tolerances.Absolute, tolerances.Angle, *planes), curve)));
}

public sealed record CurveComparison(
    (double Distance, double OnFirst, double OnSecond) Maximum, (double Distance, double OnFirst, double OnSecond) Minimum, bool SameDirection) {
    public static Fin<CurveComparison> Of(Tolerances tolerances, Curve first, Curve second)
        => Curve.GetDistancesBetweenCurves(first, second, tolerances.Absolute, out double maximum, out double maximumFirst, out double maximumSecond, out double minimum, out double minimumFirst, out double minimumSecond)
            ? new CurveComparison((maximum, maximumFirst, maximumSecond), (minimum, minimumFirst, minimumSecond), Curve.DoDirectionsMatch(first, second))
            : Fault.Of(RhinoReason.Declined, tolerances.Absolute);

    public static Fin<RegionContainment> Containment(Tolerances tolerances, Curve first, Curve second, Plane plane)
        => Fault.Unless(plane.IsValid, RhinoReason.Invalid, plane).Map(_ => Curve.PlanarClosedCurveRelationship(first, second, plane, tolerances.Absolute));

    public static Fin<bool> Collides(Tolerances tolerances, Curve first, Curve second, Plane plane)
        => Fault.Unless(plane.IsValid, RhinoReason.Invalid, plane).Map(_ => Curve.PlanarCurveCollision(first, second, plane, tolerances.Absolute));
}
