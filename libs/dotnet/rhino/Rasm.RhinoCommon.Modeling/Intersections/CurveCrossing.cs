using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.FileIO;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record CurveEventOther {
    public sealed record OnCurve(Interval Domain) : CurveEventOther;
    public sealed record OnSurface(Interval U, Interval V) : CurveEventOther;
    public sealed record OnMesh(int Face) : CurveEventOther;
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record CurveEvent {
    public Point3d Point
        => this switch {
            Touch touch => touch.OnCurve,
            Overlap overlap => overlap.OnCurve.Start,
        };

    public sealed record Touch(Point3d OnCurve, Point3d OnOther, double Parameter, Option<CurveEventOther> Other) : CurveEvent;
    public sealed record Overlap((Point3d Start, Point3d End) OnCurve, (Point3d Start, Point3d End) OnOther, Interval Domain, Option<CurveEventOther> Other) : CurveEvent;
}

public sealed record CurveEvents(Seq<CurveEvent> Events) {
    public Seq<int> Invalid { get; init; }

    public Option<string> Log { get; init; }

    public Fin<CurveEvent> Nearest(Point3d to, Option<Interval> within = default)
        => Optional(Events
                .Filter(found => within.ForAll(range => found switch {
                    CurveEvent.Touch touch => range.IncludesParameter(touch.Parameter),
                    CurveEvent.Overlap overlap => Interval.FromIntersection(range, overlap.Domain).IsValid,
                }))
                .MinBy(found => found.Point.DistanceTo(to)))
            .ToFin(Fault.Of(RhinoReason.Missing, (to, within)));
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record CurveCrossing {
    public sealed record WithCurve(Curve Other) : CurveCrossing;
    public sealed record WithSelf : CurveCrossing;
    public sealed record WithLine(Line Line) : CurveCrossing;
    public sealed record WithPlane(Plane Plane) : CurveCrossing;
    public sealed record WithSurface(Surface Surface) : CurveCrossing {
        public Option<Interval> Within { get; init; }
    }
    public sealed record WithFace(BrepFace Face) : CurveCrossing;
    public sealed record WithBrep(Brep Brep) : CurveCrossing;
    public sealed record WithMesh(Mesh Mesh) : CurveCrossing;

    // --- [RUN]

    public IO<CurveEvents> Run(Conditions conditions, Curve curve)
        => Products.OnGeometry(Guides.Add(curve), this switch {
            WithCurve held => Crossed(() => (Intersection.CurveCurveValidate(curve, held.Other, conditions.Tolerances.Absolute, conditions.Tolerances.Absolute, out int[] invalid, out TextLog log), invalid, log), Across),
            WithSelf => Crossed(() => (Intersection.CurveSelf(curve, conditions.Tolerances.Absolute), null, null), Across),
            WithLine held => Crossed(() => (Intersection.CurveLine(curve, held.Line, conditions.Tolerances.Absolute, conditions.Tolerances.Absolute), null, null), Across),
            WithPlane held => Crossed(() => (Intersection.CurvePlane(curve, held.Plane, conditions.Tolerances.Absolute), null, null), static _ => None),
            WithSurface held => Crossed(() => held.Within.Match(
                Some: range => (Intersection.CurveSurfaceValidate(curve, range, held.Surface, conditions.Tolerances.Absolute, conditions.Tolerances.Absolute, out int[] invalid, out TextLog log), invalid, log),
                None: () => (Intersection.CurveSurfaceValidate(curve, held.Surface, conditions.Tolerances.Absolute, conditions.Tolerances.Absolute, out int[] invalid, out TextLog log), invalid, log)), OnSurface),
            WithFace held => Solid(curve, () => (
                Intersection.CurveBrepFace(curve, held.Face, conditions.Tolerances.Absolute, out Curve[] overlaps, out Point3d[] points), overlaps,
                Conversions.Rows(points).Map(point => (At: point, Parameter: Parameter(curve, point))).Strict())),
            WithBrep held => Solid(curve, () => (
                Intersection.CurveBrep(curve, held.Brep, conditions.Tolerances.Absolute, out Curve[] overlaps, out Point3d[] points, out double[] parameters), overlaps,
                Conversions.Rows(points).Zip(Conversions.Rows(parameters), static (point, t) => (At: point, Parameter: Fin.Succ(t))).Strict())),
            WithMesh held => Sorted(conditions.Tolerances, curve, held.Mesh),
        });

    private Seq<GeometryBase> Guides
        => this switch {
            WithCurve held => [held.Other],
            WithSurface held => [held.Surface],
            WithFace held => [held.Face],
            WithBrep held => [held.Brep],
            WithMesh held => [held.Mesh],
            WithSelf or WithLine or WithPlane => [],
        };

    // --- [EVENTS]

    private static IO<CurveEvents> Crossed(Func<(CurveIntersections? Events, int[]? Invalid, TextLog? Log)> host, Func<IntersectionEvent, Option<CurveEventOther>> other)
        => (from answer in IO.lift(host)
            from log in Products.Acquired(IO.pure(Optional(answer.Log)))
            from events in Products.Acquired(IO.pure(Optional(answer.Events)))
            select new CurveEvents(events.ToSeq().Bind(static held => toSeq(held)).Map(found => Event(found, other(found))).Strict()) {
                Invalid = Conversions.Rows(answer.Invalid),
                Log = log.Bind(static held => Conversions.Present(held.ToString())),
            }).Bracket();

    private static CurveEvent Event(IntersectionEvent found, Option<CurveEventOther> other)
        => found.IsOverlap
            ? new CurveEvent.Overlap((found.PointA, found.PointA2), (found.PointB, found.PointB2), found.OverlapA, other)
            : new CurveEvent.Touch(found.PointA, found.PointB, found.ParameterA, other);

    private static Option<CurveEventOther> Across(IntersectionEvent found)
        => new CurveEventOther.OnCurve(found.IsOverlap ? found.OverlapB : new Interval(found.ParameterB, found.ParameterB));

    private static Option<CurveEventOther> OnSurface(IntersectionEvent found) {
        found.SurfacePointParameter(out double u, out double v);
        found.SurfaceOverlapParameter(out Interval across, out Interval along);
        return found.IsOverlap ? new CurveEventOther.OnSurface(across, along) : new CurveEventOther.OnSurface(new Interval(u, u), new Interval(v, v));
    }

    // --- [SOLIDS]

    private static IO<CurveEvents> Solid(Curve curve, Func<(bool Accepted, Curve[]? Overlaps, Seq<(Point3d At, Fin<double> Parameter)> Hits)> host)
        => (from answer in IO.lift(host)
            from overlaps in Products.Acquired(Products.Many(() => answer.Overlaps, required: false))
            from accepted in IO.lift(Fault.Unless(answer.Accepted, RhinoReason.Declined, curve.ObjectType))
            from touches in IO.lift(answer.Hits.Traverse(static hit => hit.Parameter.Map(t => (CurveEvent)new CurveEvent.Touch(hit.At, hit.At, t, None))).As())
            from shared in IO.lift(overlaps.Traverse(overlap =>
                (Parameter(curve, overlap.PointAtStart), Parameter(curve, overlap.PointAtEnd)).Apply((start, end) => (CurveEvent)new CurveEvent.Overlap(
                    (overlap.PointAtStart, overlap.PointAtEnd), (overlap.PointAtStart, overlap.PointAtEnd), new Interval(start, end), None))).As())
            select new CurveEvents(touches + shared)).Bracket();

    // --- [MESHES]

    private static IO<CurveEvents> Sorted(Tolerances tolerances, Curve curve, Mesh mesh)
        => (from polyline in Products.Acquired(Products.Of(() => curve.TryGetPolyline(out Polyline line) ? new PolylineCurve(line) : curve.ToPolyline(tolerances.Absolute, tolerances.Angle, 0d, 0d)))
            from crossed in IO.lift(() => (Points: Intersection.MeshPolylineSorted(mesh, polyline, out int[] faces), Faces: faces))
            from touches in IO.lift(Conversions.Rows(crossed.Points).Zip(Conversions.Rows(crossed.Faces)).Traverse(hit => Parameter(curve, hit.First).Map(t =>
                (CurveEvent)new CurveEvent.Touch(curve.PointAt(t), hit.First, t, new CurveEventOther.OnMesh(hit.Second)))).As())
            select new CurveEvents(touches)).Bracket();

    private static Fin<double> Parameter(Curve curve, Point3d point) => curve.ClosestPoint(point, out double t) ? t : Fault.Of(RhinoReason.Declined, point);
}
