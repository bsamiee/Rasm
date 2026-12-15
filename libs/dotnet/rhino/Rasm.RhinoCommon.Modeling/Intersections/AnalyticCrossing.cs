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

public closed record AnalyticCrossing {
    public sealed record LineLine(Line First, Line Second) : AnalyticCrossing {
        public bool Finite { get; init; }
    }
    public sealed record LinePlane(Line Line, Plane Plane) : AnalyticCrossing;
    public sealed record LineCircle(Line Line, Circle Circle) : AnalyticCrossing;
    public sealed record LineSphere(Line Line, Sphere Sphere) : AnalyticCrossing;
    public sealed record LineCylinder(Line Line, Cylinder Cylinder) : AnalyticCrossing;
    public sealed record LineBox(Line Line, Box Box) : AnalyticCrossing;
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
        => Inputs.Traverse(static input => Fault.Unless(input.Valid, RhinoReason.Invalid, input.Value)).As().Map(_ => Crossed(conditions.Tolerances));

    private Seq<(object Value, bool Valid)> Inputs
        => this switch {
            LineLine held => [(held.First, held.First.IsValid), (held.Second, held.Second.IsValid)],
            LinePlane held => [(held.Line, held.Line.IsValid), (held.Plane, held.Plane.IsValid)],
            LineCircle held => [(held.Line, held.Line.IsValid), (held.Circle, held.Circle.IsValid)],
            LineSphere held => [(held.Line, held.Line.IsValid), (held.Sphere, held.Sphere.IsValid)],
            LineCylinder held => [(held.Line, held.Line.IsValid), (held.Cylinder, held.Cylinder.IsValid)],
            LineBox held => [(held.Line, held.Line.IsValid), (held.Box, held.Box.IsValid)],
            PlanePlane held => [(held.First, held.First.IsValid), (held.Second, held.Second.IsValid)],
            PlanePlanePlane held => [(held.First, held.First.IsValid), (held.Second, held.Second.IsValid), (held.Third, held.Third.IsValid)],
            PlaneCircle held => [(held.Plane, held.Plane.IsValid), (held.Circle, held.Circle.IsValid)],
            PlaneSphere held => [(held.Plane, held.Plane.IsValid), (held.Sphere, held.Sphere.IsValid)],
            PlaneBox held => [(held.Plane, held.Plane.IsValid), (held.Box, held.Box.IsValid)],
            CircleCircle held => [(held.First, held.First.IsValid), (held.Second, held.Second.IsValid)],
            ArcArc held => [(held.First, held.First.IsValid), (held.Second, held.Second.IsValid)],
            SphereSphere held => [(held.First, held.First.IsValid), (held.Second, held.Second.IsValid)],
        };

    private Seq<CrossingShape> Crossed(Tolerances tolerances)
        => this switch {
            LineLine held => Intersection.LineLine(held.First, held.Second, out double a, out double b, tolerances.Absolute, held.Finite)
                ? [new CrossingShape.Point(held.First.PointAt(a), [a, b])]
                : [],
            LinePlane held => (Intersection.LinePlane(held.Line, held.Plane, out double t), Within(tolerances, held.Plane, held.Line.From) && Within(tolerances, held.Plane, held.Line.To)) switch {
                (true, _) => [new CrossingShape.Point(held.Line.PointAt(t), [t])],
                (false, true) => [new CrossingShape.Linear(held.Line)],
                (false, false) => [],
            },
            LineCircle held => Intersection.LineCircle(held.Line, held.Circle, out double first, out Point3d at, out double second, out Point3d other) switch {
                LineCircleIntersection.None => [],
                LineCircleIntersection.Single => [new CrossingShape.Point(at, [first])],
                LineCircleIntersection.Multiple => [new CrossingShape.Point(at, [first]), new CrossingShape.Point(other, [second])],
            },
            LineSphere held => Intersection.LineSphere(held.Line, held.Sphere, out Point3d at, out Point3d other) switch {
                LineSphereIntersection.None => [],
                LineSphereIntersection.Single => Hits(1, at, other),
                LineSphereIntersection.Multiple => Hits(2, at, other),
            },
            LineCylinder held => Intersection.LineCylinder(held.Line, held.Cylinder, out Point3d at, out Point3d other) switch {
                LineCylinderIntersection.None => [],
                LineCylinderIntersection.Single => Hits(1, at, other),
                LineCylinderIntersection.Multiple => Hits(2, at, other),
                LineCylinderIntersection.Overlap => [new CrossingShape.Coincident()],
            },
            LineBox held => Intersection.LineBox(held.Line, held.Box, tolerances.Absolute, out Interval span)
                ? [new CrossingShape.Linear(new Line(held.Line.PointAt(span.T0), held.Line.PointAt(span.T1)))]
                : [],
            PlanePlane held => (Intersection.PlanePlane(held.First, held.Second, out Line line), held.First.ZAxis.IsParallelTo(held.Second.ZAxis, tolerances.Angle) is not 0 && Within(tolerances, held.First, held.Second.Origin)) switch {
                (true, _) => [new CrossingShape.Linear(line)],
                (false, true) => [new CrossingShape.Coincident()],
                (false, false) => [],
            },
            PlanePlanePlane held => Intersection.PlanePlanePlane(held.First, held.Second, held.Third, out Point3d at) ? Hits(1, at, at) : [],
            PlaneCircle held => Intersection.PlaneCircle(held.Plane, held.Circle, out double first, out double second) switch {
                PlaneCircleIntersection.None or PlaneCircleIntersection.Parallel => [],
                PlaneCircleIntersection.Tangent => [new CrossingShape.Point(held.Circle.PointAt(first), [first])],
                PlaneCircleIntersection.Secant => [new CrossingShape.Point(held.Circle.PointAt(first), [first]), new CrossingShape.Point(held.Circle.PointAt(second), [second])],
                PlaneCircleIntersection.Coincident => [new CrossingShape.Coincident()],
            },
            PlaneSphere held => Intersection.PlaneSphere(held.Plane, held.Sphere, out Circle circle) switch {
                PlaneSphereIntersection.None => [],
                PlaneSphereIntersection.Point => Hits(1, circle.Center, circle.Center),
                PlaneSphereIntersection.Circle => [new CrossingShape.Circular(circle)],
            },
            PlaneBox held => Intersection.PlaneBoundingBox(held.Plane, held.Box, out Polyline polyline) ? [new CrossingShape.Polygonal(polyline)] : [],
            CircleCircle held => Intersection.CircleCircle(held.First, held.Second, out Point3d at, out Point3d other) switch {
                CircleCircleIntersection.None => [],
                CircleCircleIntersection.Single => Hits(1, at, other),
                CircleCircleIntersection.Multiple => Hits(2, at, other),
                CircleCircleIntersection.Overlap => [new CrossingShape.Coincident()],
            },
            ArcArc held => Intersection.ArcArc(held.First, held.Second, out Point3d at, out Point3d other) switch {
                ArcArcIntersection.None => [],
                ArcArcIntersection.Single => Hits(1, at, other),
                ArcArcIntersection.Multiple => Hits(2, at, other),
                ArcArcIntersection.Overlap => [new CrossingShape.Coincident()],
            },
            SphereSphere held => Intersection.SphereSphere(held.First, held.Second, out Circle circle) switch {
                SphereSphereIntersection.None => [],
                SphereSphereIntersection.Point => Hits(1, circle.Center, circle.Center),
                SphereSphereIntersection.Circle => [new CrossingShape.Circular(circle)],
                SphereSphereIntersection.Overlap => [new CrossingShape.Coincident()],
            },
        };

    private static Seq<CrossingShape> Hits(int count, Point3d first, Point3d second) => Seq(first, second).Take(count).Map(static at => (CrossingShape)new CrossingShape.Point(at, [])).Strict();

    private static bool Within(Tolerances tolerances, Plane plane, Point3d point) => Math.Abs(plane.DistanceTo(point)) <= tolerances.Absolute;
}
