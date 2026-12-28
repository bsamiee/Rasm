using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Solids;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union CrossingShape(CrossingShape.Point, Line, Circle, Polyline, CrossingShape.Coincident) {
    public sealed record Point(Point3d At, params Seq<double> Parameters);
    public sealed record Coincident;
}

public readonly union AnalyticCrossing(
    (Line First, Line Second, bool Finite), (Line Line, Plane Plane), (Line Line, Circle Circle), (Line Line, Sphere Sphere), (Line Line, Cylinder Cylinder), (Line Line, Box Box),
    (Line Line, BoundingBox Box), (Plane First, Plane Second), (Plane First, Plane Second, Plane Third), (Plane Plane, Circle Circle), (Plane Plane, Sphere Sphere),
    (Plane Plane, BoundingBox Box), (Circle First, Circle Second), (Arc First, Arc Second), (Sphere First, Sphere Second)) {

    public Fin<Seq<CrossingShape>> Run(Conditions conditions) {
        Tolerances tolerances = conditions.Tolerances;
        return this switch {
            ValueTuple<Line, Line, bool>(var first, var second, var finite) => Cross(first, second, () =>
                Intersection.LineLine(first, second, out double a, out double b, tolerances.Absolute, finite) ? [new CrossingShape.Point(first.PointAt(a), a, b)] : []),
            ValueTuple<Line, Plane>(var line, var plane) => Cross(line, plane, () => Intersection.LinePlane(line, plane, out double t)
                ? [new CrossingShape.Point(line.PointAt(t), t)]
                : Within(plane, line.From) && Within(plane, line.To) ? [line] : []),
            ValueTuple<Line, Circle>(var line, var circle) => Cross(line, circle, () => Intersection.LineCircle(line, circle, out double a, out Point3d at, out double b, out Point3d other) switch {
                LineCircleIntersection.None => [],
                LineCircleIntersection.Single => [new CrossingShape.Point(at, a)],
                LineCircleIntersection.Multiple => [new CrossingShape.Point(at, a), new CrossingShape.Point(other, b)],
            }),
            ValueTuple<Line, Sphere>(var line, var sphere) => Cross(line, sphere, () => Intersection.LineSphere(line, sphere, out Point3d at, out Point3d other) switch {
                LineSphereIntersection.None => [],
                LineSphereIntersection.Single => Points(at),
                LineSphereIntersection.Multiple => Points(at, other),
            }),
            ValueTuple<Line, Cylinder>(var line, var cylinder) => Cross(line, cylinder, () => Intersection.LineCylinder(line, cylinder, out Point3d at, out Point3d other) switch {
                LineCylinderIntersection.None => [],
                LineCylinderIntersection.Single => Points(at),
                LineCylinderIntersection.Multiple => Points(at, other),
                LineCylinderIntersection.Overlap => [new CrossingShape.Coincident()],
            }),
            ValueTuple<Line, Box>(var line, var box) => Cross(line, box, () => Chord(line, Intersection.LineBox(line, box, tolerances.Absolute, out Interval span), span)),
            ValueTuple<Line, BoundingBox>(var line, var box) => Cross(line, box, () => Chord(line, Intersection.LineBox(line, box, tolerances.Absolute, out Interval span), span)),
            ValueTuple<Plane, Plane>(var first, var second) => Cross(first, second, () => Intersection.PlanePlane(first, second, out Line line)
                ? [line]
                : first.ZAxis.IsParallelTo(second.ZAxis, tolerances.Angle) is not 0 && Within(first, second.Origin) ? [new CrossingShape.Coincident()] : []),
            ValueTuple<Plane, Plane, Plane>(var first, var second, var third) => (Valid(first), Valid(second), Valid(third)).Apply((_, _, _) =>
                Intersection.PlanePlanePlane(first, second, third, out Point3d at) ? Points(at) : Seq<CrossingShape>()).As(),
            ValueTuple<Plane, Circle>(var plane, var circle) => Cross(plane, circle, () => Intersection.PlaneCircle(plane, circle, out double a, out double b) switch {
                PlaneCircleIntersection.None or PlaneCircleIntersection.Parallel => [],
                PlaneCircleIntersection.Tangent => [new CrossingShape.Point(circle.PointAt(a), a)],
                PlaneCircleIntersection.Secant => [new CrossingShape.Point(circle.PointAt(a), a), new CrossingShape.Point(circle.PointAt(b), b)],
                PlaneCircleIntersection.Coincident => [new CrossingShape.Coincident()],
            }),
            ValueTuple<Plane, Sphere>(var plane, var sphere) => Cross(plane, sphere, () => Intersection.PlaneSphere(plane, sphere, out Circle circle) switch {
                PlaneSphereIntersection.None => [],
                PlaneSphereIntersection.Point => Points(circle.Center),
                PlaneSphereIntersection.Circle => [circle],
            }),
            ValueTuple<Plane, BoundingBox>(var plane, var box) => Cross(plane, box, () => Intersection.PlaneBoundingBox(plane, box, out Polyline polyline) ? [polyline] : []),
            ValueTuple<Circle, Circle>(var first, var second) => Cross(first, second, () => Intersection.CircleCircle(first, second, out Point3d at, out Point3d other) switch {
                CircleCircleIntersection.None => [],
                CircleCircleIntersection.Single => Points(at),
                CircleCircleIntersection.Multiple => Points(at, other),
                CircleCircleIntersection.Overlap => [new CrossingShape.Coincident()],
            }),
            ValueTuple<Arc, Arc>(var first, var second) => Cross(first, second, () => Intersection.ArcArc(first, second, out Point3d at, out Point3d other) switch {
                ArcArcIntersection.None => [],
                ArcArcIntersection.Single => Points(at),
                ArcArcIntersection.Multiple => Points(at, other),
                ArcArcIntersection.Overlap => [new CrossingShape.Coincident()],
            }),
            ValueTuple<Sphere, Sphere>(var first, var second) => Cross(first, second, () => Intersection.SphereSphere(first, second, out Circle circle) switch {
                SphereSphereIntersection.None => [],
                SphereSphereIntersection.Point => Points(circle.Center),
                SphereSphereIntersection.Circle => [circle],
                SphereSphereIntersection.Overlap => [new CrossingShape.Coincident()],
            }),
            null => Fault.Of(RhinoReason.Missing, nameof(AnalyticCrossing)),
        };

        bool Within(Plane plane, Point3d point) => double.Abs(plane.DistanceTo(point)) <= tolerances.Absolute;
    }

    private readonly union Operand(Line, Plane, Circle, Sphere, Cylinder, Arc, Box, BoundingBox);

    private static Fin<Seq<CrossingShape>> Cross(Operand first, Operand second, Func<Seq<CrossingShape>> intersect) => (Valid(first), Valid(second)).Apply((_, _) => intersect()).As();

    private static Fin<Unit> Valid(Operand operand)
        => Fault.Unless(operand switch {
            Line line => line.IsValid,
            Plane plane => plane.IsValid,
            Sphere sphere => sphere.IsValid,
            Circle circle => circle.IsValid,
            Cylinder cylinder => cylinder.IsValid,
            Arc arc => arc.IsValid,
            Box box => box.IsValid,
            BoundingBox bounds => bounds.IsValid,
            null => false,
        }, RhinoReason.Invalid, operand.Value);

    private static Seq<CrossingShape> Chord(Line line, bool found, Interval span) => found ? [new Line(line.PointAt(span.T0), line.PointAt(span.T1))] : [];

    private static Seq<CrossingShape> Points(params Seq<Point3d> at) => at.Map(static CrossingShape (point) => new CrossingShape.Point(point)).Strict();
}

public sealed record CrossingShapes(params Seq<Curve> Values) : Shapes<Curve>(Values) {
    public Seq<Point3d> Points { get; init; }
}

public sealed record ShapeCrossing(GeometryBase Other) : IOperation<GeometryBase, CrossingShapes> {
    public bool Join { get; init; } = true;

    public IO<CrossingShapes> Run(Conditions conditions, GeometryBase subject)
        => Calls.OnGeometry([subject, Other],
            (from first in Lowered(subject)
             from second in Lowered(Other)
             from crossed in (first, second) switch {
                 (Brep brep, Brep other) => Crossed(() => (Intersection.BrepBrep(brep, other, conditions.Tolerances.Absolute, Join, out Curve[] curves, out Point3d[] points), (curves, points))),
                 (Brep brep, Surface surface) => Mixed(brep, surface, conditions.Tolerances.Absolute),
                 (Surface surface, Brep brep) => Mixed(brep, surface, conditions.Tolerances.Absolute),
                 (Surface surface, Surface other) => Crossed(() => (
                     Intersection.SurfaceSurface(surface, other, conditions.Tolerances.Absolute, out Curve[] curves, out Point3d[] points), (curves, points))),
                 (Brep or Surface, var unmatched) => IO.fail<CrossingShapes>(Fault.Of(RhinoReason.Mismatched, unmatched.ObjectType)),
                 (var unmatched, _) => IO.fail<CrossingShapes>(Fault.Of(RhinoReason.Mismatched, unmatched.ObjectType)),
             }
             select crossed).Bracket());

    private static IO<GeometryBase> Lowered(GeometryBase geometry)
        => geometry is BrepFace or Extrusion or SubD
            ? BrepConversion.Scoped(geometry).Map(static GeometryBase (brep) => brep)
            : IO.pure(geometry);

    private IO<CrossingShapes> Mixed(Brep brep, Surface surface, double tolerance)
        => Crossed(() => (Intersection.BrepSurface(brep, surface, tolerance, Join, out Curve[] curves, out Point3d[] points), (curves, points)));

    private static IO<CrossingShapes> Crossed(Func<(bool Accepted, (Curve[]? Curves, Point3d[]? Points) Out)> host)
        => (from answer in Scopes.Captured(host, static result => result.Out.Curves ?? [])
            from accepted in IO.lift(Fault.Unless(answer.Accepted, RhinoReason.Declined, nameof(ShapeCrossing)))
            from curves in Calls.Many(() => answer.Out.Curves, minimum: 0)
            select new CrossingShapes(curves) { Points = Conversions.Rows(answer.Out.Points) }).BracketFail();
}
