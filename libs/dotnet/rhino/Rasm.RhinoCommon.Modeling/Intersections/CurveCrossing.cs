using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rhino.FileIO;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union CurveEventOther(Interval, (Interval U, Interval V), int);

public closed record CurveEvent {
    public sealed record Touch(Point3d OnCurve, Point3d OnOther, double Parameter, Option<CurveEventOther> Other) : CurveEvent;
    public sealed record Overlap((Point3d Start, Point3d End) OnCurve, (Point3d Start, Point3d End) OnOther, Interval Domain, Option<CurveEventOther> Other) : CurveEvent;

    public Point3d Point
        => this switch {
            Touch touch => touch.OnCurve,
            Overlap overlap => overlap.OnCurve.Start,
        };
}

public sealed record CurveEvents(Seq<CurveEvent> Events) {
    public Seq<int> Invalid { get; init; }

    public Option<string> Log { get; init; }

    public Fin<CurveEvent> NearestEndpoint(Point3d to, Option<Interval> within = default)
        => Fault.Unless(to.IsValid, RhinoReason.Invalid, to).Bind(_ => Optional(Events
                .Filter(found => within.ForAll(range => found switch {
                    CurveEvent.Touch touch => range.IncludesParameter(touch.Parameter),
                    CurveEvent.Overlap overlap => Interval.FromIntersection(range, overlap.Domain).IsValid,
                }))
                .MinBy(found => found switch {
                    CurveEvent.Touch touch => touch.OnCurve.DistanceToSquared(to),
                    CurveEvent.Overlap overlap => double.Min(overlap.OnCurve.Start.DistanceToSquared(to), overlap.OnCurve.End.DistanceToSquared(to)),
                }))
            .ToFin(Fault.Of(RhinoReason.Missing, (to, within))));

    public Fin<(CurveEvent Event, double Parameter, Point3d Point)> Nearest(Curve source, Point3d to, Option<Interval> within = default)
        => from valid in Fault.Unless(to.IsValid, RhinoReason.Invalid, to)
           let domain = within.Match(Some: interval => Interval.FromIntersection(source.Domain, interval), None: () => source.Domain)
           from nearest in Events.Fold(Option<(CurveEvent Event, double Parameter, Point3d Point)>.None, (held, found) =>
               Witness(source, found, domain, to)
                   .Filter(next => held.ForAll(best => next.Point.DistanceToSquared(to) < best.Point.DistanceToSquared(to)))
                   .Map(next => (Event: found, next.Parameter, next.Point)) | held)
               .ToFin(Fault.Of(RhinoReason.Missing, (to, within)))
           select nearest;

    private static Option<(double Parameter, Point3d Point)> Witness(Curve source, CurveEvent found, Interval domain, Point3d to)
        => found switch {
            CurveEvent.Touch touch => Conversions.Present(domain.IsValid && domain.IncludesParameter(touch.Parameter), (touch.Parameter, touch.OnCurve)),
            CurveEvent.Overlap overlap => Interval.FromIntersection(domain, overlap.Domain) switch {
                { IsIncreasing: true } span => OnOverlap(source, span, to),
                { IsSingleton: true } station => Some((station.T0, source.PointAt(station.T0))),
                _ => None,
            },
        };

    private static Option<(double Parameter, Point3d Point)> OnOverlap(Curve source, Interval span, Point3d to) {
        using Curve? piece = span == source.Domain ? null : source.Trim(span);
        Curve? overlap = span == source.Domain ? source : piece;
        return overlap is not null && overlap.ClosestPoint(to, out double at) && span.IncludesParameter(at)
            ? Some((at, source.PointAt(at)))
            : None;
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

public closed record CurveCrossing {
    public sealed record WithSelf : CurveCrossing;

    public sealed record With(CurveCutter Cutter) : CurveCrossing {
        public Option<Interval> Within { get; init; }

        public Option<double> OverlapTolerance { get; init; }

        internal bool Overlaps
            => Cutter switch {
                Curve or Line => true,
                Surface surface => surface is not BrepFace,
                Plane or Brep or Mesh or null => false,
            };
    }

    public IO<CurveEvents> Run(Conditions conditions, Curve curve) {
        double tolerance = conditions.Tolerances.Absolute;
        return this switch {
            WithSelf => Calls.OnGeometry([curve], Crossed(() => (Intersection.CurveSelf(curve, tolerance), null, null), Across)),
            With crossing => Calls.OnGeometry(crossing.Cutter.Geometry.Add(curve),
                (from supported in IO.lift(Fault.Unless(crossing.Overlaps || crossing.OverlapTolerance.IsNone, RhinoReason.Unsupported, crossing))
                 from overlap in IO.lift(Fault.Ensure(crossing.OverlapTolerance.IfNone(tolerance), static value => value is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange))
                 from span in IO.lift(() => curve.Subdomain(crossing.Within))
                 from piece in span == curve.Domain ? IO.pure(curve) : Scopes.Acquired(Calls.Of(() => curve.Trim(span)))
                 from events in crossing.Cutter switch {
                     Curve other => Crossed(() => (Intersection.CurveCurveValidate(piece, other, tolerance, overlap, out int[] invalid, out TextLog log), invalid, log), Across),
                     Line line => Crossed(() => (Intersection.CurveLine(piece, line, tolerance, overlap), null, null), Across),
                     Plane plane => Crossed(() => (Intersection.CurvePlane(piece, plane, tolerance), null, null), static _ => None),
                     Surface surface => surface is BrepFace face
                         ? Solid(piece, () => (Intersection.CurveBrepFace(piece, face, tolerance, out Curve[] curves, out Point3d[] points), curves, points, null))
                         : Crossed(() => (Intersection.CurveSurfaceValidate(piece, surface, tolerance, overlap, out int[] invalid, out TextLog log), invalid, log), OnSurface),
                     Brep brep => Solid(piece, () => (Intersection.CurveBrep(piece, brep, tolerance, out Curve[] curves, out Point3d[] points, out double[] parameters),
                         curves, points, parameters)),
                     Mesh mesh => Sorted(conditions.Tolerances, piece, mesh),
                     null => IO.fail<CurveEvents>(Fault.Of(RhinoReason.Missing, nameof(CurveCutter))),
                 }
                 select events).Bracket()),
        };
    }

    private static IO<CurveEvents> Crossed(Func<(CurveIntersections? Events, int[]? Invalid, TextLog? Log)> host, Func<IntersectionEvent, Option<CurveEventOther>> other)
        => IO.lift(() => {
            (CurveIntersections? events, int[]? invalid, TextLog? log) = host();
            using CurveIntersections? crossings = events;
            using TextLog? report = log;
            return new CurveEvents(Conversions.Rows(crossings).Map(CurveEvent (found) => found.IsOverlap
                ? new CurveEvent.Overlap((found.PointA, found.PointA2), (found.PointB, found.PointB2), found.OverlapA, other(found))
                : new CurveEvent.Touch(found.PointA, found.PointB, found.ParameterA, other(found))).Strict()) {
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
                    .Map(CurveEvent (t) => new CurveEvent.Touch(point, point, t, None))))
            from shared in IO.lift(overlaps.Traverse(overlap => {
                (Point3d start, Point3d end) = (overlap.PointAtStart, overlap.PointAtEnd);
                return (Parameter(curve, start), Parameter(curve, end)).Apply(CurveEvent (a, b) =>
                    new CurveEvent.Overlap((start, end), (start, end), new Interval(a, b), None)).As();
            }).As())
            select new CurveEvents(touches + shared)).Bracket();

    private static IO<CurveEvents> Sorted(Tolerances tolerances, Curve curve, Mesh mesh)
        => (from polyline in curve is PolylineCurve supplied
                ? IO.pure(supplied)
                : Scopes.Acquired(Calls.Of(() => curve.TryGetPolyline(out Polyline line) ? new PolylineCurve(line) : curve.ToPolyline(tolerances.Absolute, tolerances.Angle, 0d, 0d)))
            from crossed in IO.lift(() => (Points: Conversions.Rows(Intersection.MeshPolylineSorted(mesh, polyline, out int[] faces)), Faces: Conversions.Rows(faces)))
            from paired in IO.lift(Fault.Unless(crossed.Points.Count == crossed.Faces.Count, RhinoReason.Mismatched, (crossed.Points.Count, crossed.Faces.Count)))
            from touches in IO.lift(Calls.Each(crossed.Points, (point, index) => Parameter(curve, point)
                .Map(CurveEvent (t) => new CurveEvent.Touch(curve.PointAt(t), point, t, Some<CurveEventOther>(crossed.Faces[index])))))
            select new CurveEvents(touches)).Bracket();

    private static Fin<double> Parameter(Curve curve, Point3d point) => curve.ClosestPoint(point, out double t) ? t : Fault.Of(RhinoReason.Declined, point);
}
