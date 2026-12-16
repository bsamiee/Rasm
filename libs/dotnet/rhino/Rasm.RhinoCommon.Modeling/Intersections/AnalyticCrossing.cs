using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [MODELS] --------------------------------------------------------------------------

public closed record CrossingShape {
    public sealed record Point(Point3d At, Seq<double> Parameters) : CrossingShape;
    public sealed record Linear(Line Value) : CrossingShape;
    public sealed record Circular(Circle Value) : CrossingShape;
    public sealed record Polygonal(Polyline Value) : CrossingShape;
    public sealed record Coincident : CrossingShape;
}

public readonly union BoxVolume(Box, BoundingBox);

public closed record AnalyticCrossing {
    public sealed record LineLine(Line First, Line Second) : AnalyticCrossing {
        public bool Finite { get; init; }
    }
    public sealed record LinePlane(Line Line, Plane Plane) : AnalyticCrossing;
    public sealed record LineCircle(Line Line, Circle Circle) : AnalyticCrossing;
    public sealed record LineSphere(Line Line, Sphere Sphere) : AnalyticCrossing;
    public sealed record LineCylinder(Line Line, Cylinder Cylinder) : AnalyticCrossing;
    public sealed record LineBox(Line Line, BoxVolume Box) : AnalyticCrossing;
    public sealed record PlanePlane(Plane First, Plane Second) : AnalyticCrossing;
    public sealed record PlanePlanePlane(Plane First, Plane Second, Plane Third) : AnalyticCrossing;
    public sealed record PlaneCircle(Plane Plane, Circle Circle) : AnalyticCrossing;
    public sealed record PlaneSphere(Plane Plane, Sphere Sphere) : AnalyticCrossing;
    public sealed record PlaneBox(Plane Plane, BoundingBox Box) : AnalyticCrossing;
    public sealed record CircleCircle(Circle First, Circle Second) : AnalyticCrossing;
    public sealed record ArcArc(Arc First, Arc Second) : AnalyticCrossing;
    public sealed record SphereSphere(Sphere First, Sphere Second) : AnalyticCrossing;

    // --- [RUN]

    public Fin<Seq<CrossingShape>> Run(Conditions conditions)
        => this switch {
            LineLine held => Cross(held.First, held.Second, () => Intersection.LineLine(held.First, held.Second, out double a, out double b, conditions.Tolerances.Absolute, held.Finite)
                ? [new CrossingShape.Point(held.First.PointAt(a), [a, b])]
                : []),
            LinePlane held => Cross(held.Line, held.Plane, () => Intersection.LinePlane(held.Line, held.Plane, out double t)
                ? [new CrossingShape.Point(held.Line.PointAt(t), [t])]
                : Within(conditions.Tolerances, held.Plane, held.Line.From) && Within(conditions.Tolerances, held.Plane, held.Line.To) ? [new CrossingShape.Linear(held.Line)] : []),
            LineCircle held => Cross(held.Line, held.Circle, () => Intersection.LineCircle(held.Line, held.Circle, out double first, out Point3d at, out double second, out Point3d other) switch {
                LineCircleIntersection.None => [],
                LineCircleIntersection.Single => [new CrossingShape.Point(at, [first])],
                LineCircleIntersection.Multiple => [new CrossingShape.Point(at, [first]), new CrossingShape.Point(other, [second])],
            }),
            LineSphere held => Cross(held.Line, held.Sphere, () => Intersection.LineSphere(held.Line, held.Sphere, out Point3d at, out Point3d other) switch {
                LineSphereIntersection.None => [],
                LineSphereIntersection.Single => Points(at),
                LineSphereIntersection.Multiple => Points(at, other),
            }),
            LineCylinder held => Cross(held.Line, held.Cylinder, () => Intersection.LineCylinder(held.Line, held.Cylinder, out Point3d at, out Point3d other) switch {
                LineCylinderIntersection.None => [],
                LineCylinderIntersection.Single => Points(at),
                LineCylinderIntersection.Multiple => Points(at, other),
                LineCylinderIntersection.Overlap => [new CrossingShape.Coincident()],
            }),
            LineBox held => held.Box switch {
                Box box => Cross(held.Line, box, () => Chord(held.Line, Intersection.LineBox(held.Line, box, conditions.Tolerances.Absolute, out Interval span), span)),
                BoundingBox bounds => Cross(held.Line, bounds, () => Chord(held.Line, Intersection.LineBox(held.Line, bounds, conditions.Tolerances.Absolute, out Interval span), span)),
            },
            PlanePlane held => Cross(held.First, held.Second, () => Intersection.PlanePlane(held.First, held.Second, out Line line)
                ? [new CrossingShape.Linear(line)]
                : held.First.ZAxis.IsParallelTo(held.Second.ZAxis, conditions.Tolerances.Angle) is not 0 && Within(conditions.Tolerances, held.First, held.Second.Origin)
                    ? [new CrossingShape.Coincident()]
                    : []),
            PlanePlanePlane held => (Valid(held.First), Valid(held.Second), Valid(held.Third)).Apply((_, _, _) =>
                Intersection.PlanePlanePlane(held.First, held.Second, held.Third, out Point3d at) ? Points(at) : Seq<CrossingShape>()).As(),
            PlaneCircle held => Cross(held.Plane, held.Circle, () => Intersection.PlaneCircle(held.Plane, held.Circle, out double first, out double second) switch {
                PlaneCircleIntersection.None or PlaneCircleIntersection.Parallel => [],
                PlaneCircleIntersection.Tangent => [new CrossingShape.Point(held.Circle.PointAt(first), [first])],
                PlaneCircleIntersection.Secant => [new CrossingShape.Point(held.Circle.PointAt(first), [first]), new CrossingShape.Point(held.Circle.PointAt(second), [second])],
                PlaneCircleIntersection.Coincident => [new CrossingShape.Coincident()],
            }),
            PlaneSphere held => Cross(held.Plane, held.Sphere, () => Intersection.PlaneSphere(held.Plane, held.Sphere, out Circle circle) switch {
                PlaneSphereIntersection.None => [],
                PlaneSphereIntersection.Point => Points(circle.Center),
                PlaneSphereIntersection.Circle => [new CrossingShape.Circular(circle)],
            }),
            PlaneBox held => Cross(held.Plane, held.Box, () => Intersection.PlaneBoundingBox(held.Plane, held.Box, out Polyline polyline) ? [new CrossingShape.Polygonal(polyline)] : []),
            CircleCircle held => Cross(held.First, held.Second, () => Intersection.CircleCircle(held.First, held.Second, out Point3d at, out Point3d other) switch {
                CircleCircleIntersection.None => [],
                CircleCircleIntersection.Single => Points(at),
                CircleCircleIntersection.Multiple => Points(at, other),
                CircleCircleIntersection.Overlap => [new CrossingShape.Coincident()],
            }),
            ArcArc held => Cross(held.First, held.Second, () => Intersection.ArcArc(held.First, held.Second, out Point3d at, out Point3d other) switch {
                ArcArcIntersection.None => [],
                ArcArcIntersection.Single => Points(at),
                ArcArcIntersection.Multiple => Points(at, other),
                ArcArcIntersection.Overlap => [new CrossingShape.Coincident()],
            }),
            SphereSphere held => Cross(held.First, held.Second, () => Intersection.SphereSphere(held.First, held.Second, out Circle circle) switch {
                SphereSphereIntersection.None => [],
                SphereSphereIntersection.Point => Points(circle.Center),
                SphereSphereIntersection.Circle => [new CrossingShape.Circular(circle)],
                SphereSphereIntersection.Overlap => [new CrossingShape.Coincident()],
            }),
        };

    // --- [OPERANDS]

    private readonly union Operand(Line, Plane, Circle, Sphere, Cylinder, Arc, Box, BoundingBox);

    private static Fin<Seq<CrossingShape>> Cross(Operand first, Operand second, Func<Seq<CrossingShape>> intersect)
        => (Valid(first), Valid(second)).Apply((_, _) => intersect()).As();

    private static Fin<Unit> Valid(Operand operand)
        => operand switch {
            Line line => Fault.Unless(line.IsValid, RhinoReason.Invalid, line),
            Plane plane => Fault.Unless(plane.IsValid, RhinoReason.Invalid, plane),
            Sphere sphere => Fault.Unless(sphere.IsValid, RhinoReason.Invalid, sphere),
            Circle circle => Fault.Unless(circle.IsValid, RhinoReason.Invalid, circle),
            Cylinder cylinder => Fault.Unless(cylinder.IsValid, RhinoReason.Invalid, cylinder),
            Arc arc => Fault.Unless(arc.IsValid, RhinoReason.Invalid, arc),
            Box box => Fault.Unless(box.IsValid, RhinoReason.Invalid, box),
            BoundingBox bounds => Fault.Unless(bounds.IsValid, RhinoReason.Invalid, bounds),
        };

    private static Seq<CrossingShape> Chord(Line line, bool found, Interval span)
        => found ? [new CrossingShape.Linear(new Line(line.PointAt(span.T0), line.PointAt(span.T1)))] : [];

    private static Seq<CrossingShape> Points(params Seq<Point3d> at) => at.Map(static point => (CrossingShape)new CrossingShape.Point(point, [])).Strict();

    private static bool Within(Tolerances tolerances, Plane plane, Point3d point) => Math.Abs(plane.DistanceTo(point)) <= tolerances.Absolute;
}
