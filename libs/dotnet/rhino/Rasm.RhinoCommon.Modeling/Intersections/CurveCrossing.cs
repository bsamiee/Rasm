using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rhino.FileIO;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union CurveEventOther(Interval, (Interval U, Interval V), int);

public sealed record CurveEvent(Interval Domain, (Point3d Start, Point3d End) OnCurve, (Point3d Start, Point3d End) OnOther, Option<CurveEventOther> Other) {
    internal CurveEvent(double at, Point3d onCurve, Point3d onOther, Option<CurveEventOther> other)
        : this(new Interval(at, at), (onCurve, onCurve), (onOther, onOther), other) { }

    public bool Overlaps => !Domain.IsSingleton;

    public Seq<double> Parameters => Overlaps ? [Domain.T0, Domain.T1] : [Domain.T0];
}

public sealed record CurveEvents(Seq<CurveEvent> Events) {
    public Seq<int> Invalid { get; init; }

    public Option<string> Log { get; init; }

    public Fin<(CurveEvent Event, double Parameter, Point3d Point)> Nearest(Curve source, Point3d to, Option<Interval> within = default)
        => from valid in Fault.Unless(to.IsValid, RhinoReason.Invalid, to)
           let domain = within.Match(Some: interval => Interval.FromIntersection(source.Domain, interval), None: () => source.Domain)
           from nearest in Events.Fold(Option<(CurveEvent Event, double Parameter, Point3d Point)>.None, (held, found) =>
               Witness(source, Interval.FromIntersection(domain, found.Domain), to)
                   .Filter(next => held.ForAll(best => next.Point.DistanceToSquared(to) < best.Point.DistanceToSquared(to)))
                   .Map(next => (Event: found, next.Parameter, next.Point)) | held)
               .ToFin(Fault.Of(RhinoReason.Missing, (to, within)))
           select nearest;

    private static Option<(double Parameter, Point3d Point)> Witness(Curve source, Interval span, Point3d to) {
        using Curve? piece = span.IsIncreasing && span != source.Domain ? source.Trim(span) : null;
        return span switch {
            { IsSingleton: true } => Some((span.T0, source.PointAt(span.T0))),
            { IsIncreasing: true } when (span == source.Domain ? source : piece) is { } shared && shared.ClosestPoint(to, out double at) && span.IncludesParameter(at)
                => Some((at, source.PointAt(at))),
            _ => None,
        };
    }
}

public readonly union CurveCutter(Curve, Line, Plane, Surface, Brep, Mesh) {
    internal Seq<GeometryBase> Geometry
        => this switch {
            Curve curve => [curve],
            Surface surface => [surface],
            Brep brep => [brep],
            Mesh mesh => [mesh],
            Line or Plane or null => [],
        };
}

public sealed record CurveCrossing(Option<CurveCutter> Cutter) {
    public CurveCrossing(CurveCutter cutter) : this(Some(cutter)) { }

    public Option<Interval> Within { get; init; }

    public Option<double> OverlapTolerance { get; init; }

    private bool Overlaps
        => Cutter.Exists(static cutter => cutter switch {
            Curve or Line => true,
            Surface surface => surface is not BrepFace,
            Plane or Brep or Mesh or null => false,
        });

    public IO<CurveEvents> Run(Conditions conditions, Curve curve) {
        double tolerance = conditions.Tolerances.Absolute;
        return Calls.OnGeometry(Cutter.ToSeq().Bind(static cutter => cutter.Geometry).Add(curve),
            (from supported in IO.lift(Fault.Unless(Overlaps || OverlapTolerance.IsNone, RhinoReason.Unsupported, this))
             from overlap in IO.lift(Fault.Ensure(OverlapTolerance.IfNone(tolerance), static value => value is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange))
             from span in IO.lift(() => curve.Subdomain(Within))
             from piece in span == curve.Domain ? IO.pure(curve) : Scopes.Acquired(Calls.Of(() => curve.Trim(span)))
             from events in Cutter.Match(
                 Some: cutter => Met(conditions.Tolerances, piece, cutter, overlap),
                 None: () => Crossed(() => (Intersection.CurveSelf(piece, tolerance), null, null), Across))
             select events).Bracket());
    }

    private static IO<CurveEvents> Met(Tolerances tolerances, Curve curve, CurveCutter cutter, double overlap) {
        double tolerance = tolerances.Absolute;
        return cutter switch {
            Curve other => Crossed(() => (Intersection.CurveCurveValidate(curve, other, tolerance, overlap, out int[] invalid, out TextLog log), invalid, log), Across),
            Line line => Crossed(() => (Intersection.CurveLine(curve, line, tolerance, overlap), null, null), Across),
            Plane plane => Crossed(() => (Intersection.CurvePlane(curve, plane, tolerance), null, null), static _ => None),
            Surface surface => surface is BrepFace face
                ? Solid(curve, () => (Intersection.CurveBrepFace(curve, face, tolerance, out Curve[] curves, out Point3d[] points), curves, points, null))
                : Crossed(() => (Intersection.CurveSurfaceValidate(curve, surface, tolerance, overlap, out int[] invalid, out TextLog log), invalid, log), OnSurface),
            Brep brep => Solid(curve, () => (Intersection.CurveBrep(curve, brep, tolerance, out Curve[] curves, out Point3d[] points, out double[] parameters), curves, points, parameters)),
            Mesh mesh => Sorted(tolerances, curve, mesh),
            null => IO.fail<CurveEvents>(Fault.Of(RhinoReason.Missing, nameof(CurveCutter))),
        };
    }

    private static IO<CurveEvents> Crossed(Func<(CurveIntersections? Events, int[]? Invalid, TextLog? Log)> host, Func<IntersectionEvent, Option<CurveEventOther>> other)
        => IO.lift(() => {
            (CurveIntersections? events, int[]? invalid, TextLog? log) = host();
            using CurveIntersections? crossings = events;
            using TextLog? report = log;
            return new CurveEvents(Conversions.Rows(crossings).Map(found => found.IsOverlap
                ? new CurveEvent(found.OverlapA, (found.PointA, found.PointA2), (found.PointB, found.PointB2), other(found))
                : new CurveEvent(found.ParameterA, found.PointA, found.PointB, other(found))).Strict()) {
                Invalid = Conversions.Rows(invalid),
                Log = Conversions.Present(report?.ToString()),
            };
        });

    private static Option<CurveEventOther> Across(IntersectionEvent found) => Some<CurveEventOther>(found.IsOverlap ? found.OverlapB : new Interval(found.ParameterB, found.ParameterB));

    private static Option<CurveEventOther> OnSurface(IntersectionEvent found) => found.IsOverlap ? Overlap(found) : Touch(found);

    private static CurveEventOther Overlap(IntersectionEvent found) {
        found.SurfaceOverlapParameter(out Interval u, out Interval v);
        return (u, v);
    }

    private static CurveEventOther Touch(IntersectionEvent found) {
        found.SurfacePointParameter(out double u, out double v);
        return (new Interval(u, u), new Interval(v, v));
    }

    private static IO<CurveEvents> Solid(Curve curve, Func<(bool Accepted, Curve[]? Overlaps, Point3d[]? Points, double[]? Parameters)> host)
        => (from answer in Scopes.Captured(host, static result => result.Overlaps ?? [])
            from accepted in IO.lift(Fault.Unless(answer.Accepted, RhinoReason.Declined, curve.ObjectType))
            from overlaps in Calls.Many(() => answer.Overlaps, minimum: 0)
            let points = Conversions.Rows(answer.Points)
            from paired in IO.lift(Fault.Unless(answer.Parameters is null || points.Count == answer.Parameters.Length,
                RhinoReason.Mismatched, (points.Count, answer.Parameters?.Length ?? 0)))
            from touches in IO.lift(Calls.Each(points, (point, index) =>
                (answer.Parameters is { } parameters ? parameters[index] : Parameter(curve, point))
                    .Map(t => new CurveEvent(t, point, point, None))))
            from shared in IO.lift(overlaps.Traverse(overlap => {
                (Point3d start, Point3d end) = (overlap.PointAtStart, overlap.PointAtEnd);
                return (Parameter(curve, start), Parameter(curve, end)).Apply((a, b) => new CurveEvent(new Interval(a, b), (start, end), (start, end), None)).As();
            }).As())
            select new CurveEvents(touches + shared)).Bracket();

    private static IO<CurveEvents> Sorted(Tolerances tolerances, Curve curve, Mesh mesh)
        => (from polyline in curve is PolylineCurve supplied
                ? IO.pure(supplied)
                : Scopes.Acquired(Calls.Of(() => curve.TryGetPolyline(out Polyline line) ? new PolylineCurve(line) : curve.ToPolyline(tolerances.Absolute, tolerances.Angle, 0d, 0d)))
            from crossed in IO.lift(() => (Points: Conversions.Rows(Intersection.MeshPolylineSorted(mesh, polyline, out int[] faces)), Faces: Conversions.Rows(faces)))
            from paired in IO.lift(Fault.Unless(crossed.Points.Count == crossed.Faces.Count, RhinoReason.Mismatched, (crossed.Points.Count, crossed.Faces.Count)))
            from touches in IO.lift(Calls.Each(crossed.Points, (point, index) => Parameter(curve, point)
                .Map(t => new CurveEvent(t, curve.PointAt(t), point, Some<CurveEventOther>(crossed.Faces[index])))))
            select new CurveEvents(touches)).Bracket();

    private static Fin<double> Parameter(Curve curve, Point3d point) => curve.ClosestPoint(point, out double t) ? t : Fault.Of(RhinoReason.Declined, point);
}
