using System.Runtime.Versioning;
using Rasm.Geometry;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rasm.RhinoCommon.Units;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ClosestPoint(Point3d Point, Option<ComponentIndex> Component, Seq<double> Parameters, Option<Vector3d> Normal) {
    public Option<Vector3d> Tangent { get; init; }
}

public sealed record ClosestPair(ClosestPoint OnSubject, ClosestPoint OnOther) {
    public int Candidate { get; init; }

    public double Distance => OnSubject.Point.DistanceTo(OnOther.Point);
}

public sealed record Closest(params Seq<GeometryBase> To) {
    public Option<double> Within { get; init; }

    public bool Threaded { get; init; } = true;

    // --- [PAIRS]

    public IO<Option<ClosestPair>> Run(Conditions conditions, GeometryBase subject)
        => from reach in IO.lift(Reach(Within))
           from present in IO.lift(Fault.Unless(!To.IsEmpty, RhinoReason.Missing, nameof(To)))
           from pairs in Operations.Detached(To.Add(subject), held => held[^1] is Curve curve
               ? Beside(curve, held.Init.Strict(), reach).Map(static pair => Seq(pair))
               : Calls.Each(held.Init.Map((other, index) => Apart(conditions, held[^1], other, reach).Map(pair => pair.Map(found => found with { Candidate = index })))))
           let nearest = pairs.Fold(Option<ClosestPair>.None, Nearest).Filter(pair => Within.ForAll(limit => pair.Distance <= limit))
           from found in IO.lift(nearest.IsSome || Within.IsSome ? Fin.Succ(nearest) : Fault.Of(RhinoReason.Missing, subject.ObjectType))
           select found;

    private IO<Option<ClosestPair>> Apart(Conditions conditions, GeometryBase subject, GeometryBase other, double reach)
        => (subject, other) switch {
            (Curve curve, _) => Beside(curve, [other], reach),
            (Point point, _) => IO.lift(() => Foot(other, point.Location, Within).Map(foot => foot.Map(on => new ClosestPair(new ClosestPoint(point.Location, None, [], None), on)))),
            (PointCloud cloud, not (Point or Curve)) => IO.lift(environment => {
                ParallelQuery<int> points = ParallelEnumerable.Range(0, cloud.Count).WithCancellation(environment.Token);
                return (Threaded ? points : points.WithDegreeOfParallelism(1))
                    .Select(index => Foot(other, cloud.PointAt(index), Within).MapFail(error => error.Indexed(index))
                        .Map(foot => foot.Map(on => new ClosestPair(OnCloud(cloud, index), on))))
                    .Aggregate(Fin.Succ(Option<ClosestPair>.None), Combine, Combine, static nearest => nearest);
            }),
            (_, Curve or Point or PointCloud) => Apart(conditions, other, subject, reach).Map(static pair => pair.Map(static held => held with { OnSubject = held.OnOther, OnOther = held.OnSubject })),
            (Mesh first, Mesh second) => IO.lift(() => Native.Available ? Measured(first, second) : Fault.Of(RhinoReason.Unavailable, nameof(Closest))),
            _ => (from first in Crossing.Meshed(conditions, subject)
                  from second in Crossing.Meshed(conditions, other)
                  from near in (this with { Within = None }).Apart(conditions, first, second, 0d)
                  from exact in near.Traverse(pair => Settled(conditions.Tolerances, subject, other, pair.OnSubject.Point)).As()
                  select exact).Bracket(),
        };

    private static Option<ClosestPair> Nearest(Option<ClosestPair> held, Option<ClosestPair> next) => held.Exists(pair => next.ForAll(other => pair.Distance <= other.Distance)) ? held : next;

    private static Fin<Option<ClosestPair>> Combine(Fin<Option<ClosestPair>> held, Fin<Option<ClosestPair>> next)
        => held.Bind(first => next.Map(second => Nearest(first, second)));

    private static IO<ClosestPair> Settled(Tolerances tolerances, GeometryBase subject, GeometryBase other, Point3d start)
        => Monad.recur<IO, Option<ClosestPair>, ClosestPair>(None, prior =>
            IO.lift(() => from onOther in Required(other, prior.Map(static pair => pair.OnSubject.Point).IfNone(start))
                          from onSubject in Required(subject, onOther.Point)
                          let next = new ClosestPair(onSubject, onOther)
                          let distance = next.Distance
                          let improvement = prior.Map(static pair => pair.Distance).IfNone(double.PositiveInfinity) - distance
                          select distance > 0d && improvement > tolerances.AccuracyAt(distance)
                              ? Next.Loop<Option<ClosestPair>, ClosestPair>(Some(next))
                              : Next.Done<Option<ClosestPair>, ClosestPair>(improvement < 0d ? prior.IfNone(next) : next))).As();

    private static IO<Option<ClosestPair>> Beside(Curve curve, Seq<GeometryBase> candidates, double reach)
        => from token in cancelToken
           from indexed in IO.lift(() => Native.Available ? SpatialSearch.Indexed(candidates.Add(curve), token) : unit)
           from found in IO.lift(Fin<Option<ClosestPair>> () => {
               bool hit = curve.ClosestPoints(candidates, out Point3d onCurve, out Point3d onOther, out int which, reach);
               return hit switch {
                   false => Option<ClosestPair>.None,
                   true when which < 0 || which >= candidates.Count => Fault.Of(RhinoReason.Mismatched, candidates.Count, which),
                   true => (Foot(curve, onCurve, None), Foot(candidates[which], onOther, None)).Apply((subject, other) => Some(new ClosestPair(
                       subject.IfNone(new ClosestPoint(onCurve, None, [], None)), other.IfNone(new ClosestPoint(onOther, None, [], None))) { Candidate = which })).As(),
               };
           })
           select found;

    [SupportedOSPlatform("macos")]
    private unsafe Fin<Option<ClosestPair>> Measured(Mesh first, Mesh second)
        => Native.Value<rhino_mesh_proximity>((first.ObjectType, second.ObjectType), pair => NativeMethods.rhino_meshes_closest_points_read(
                (ON_Geometry*)Interop.NativeGeometryConstPointer(first), (ON_Geometry*)Interop.NativeGeometryConstPointer(second),
                Conversions.Unset(Within.Filter(double.IsFinite)), Threaded, pair), first, second).Found
            .Map(found => found.Map(pair => new ClosestPair(Located(first, pair.a), Located(second, pair.b))));

    private static ClosestPoint Located(Mesh mesh, rhino_mesh_location at)
        => new(at.point, Some(new ComponentIndex(ComponentIndexType.MeshFace, at.face)), LanguageExt.Seq.createRange((ReadOnlySpan<double>)at.weights),
            Conversions.Present(mesh.NormalAt(at.face, at.weights[0], at.weights[1], at.weights[2], at.weights[3])));

    // --- [FEET]

    public static Fin<Option<ClosestPoint>> Foot(GeometryBase subject, Point3d point, Option<double> within)
        => from reach in Reach(within)
           from valid in Fault.Unless(point.IsValid, RhinoReason.Invalid, point)
           from foot in Reached(subject, point, reach)
           select foot.Filter(held => held.Point.IsValid && within.ForAll(limit => held.Point.DistanceTo(point) <= limit));

    public static Fin<double> Distance(GeometryBase subject, Point3d point, bool signed = false)
        => from foot in Required(subject, point)
           let reach = foot.Point.DistanceTo(point)
           select signed && foot.Normal.Exists(normal => (point - foot.Point) * normal < 0d) ? -reach : reach;

    public static IO<T> Field<T>(GeometryBase source, Func<ScalarField, IO<T>> sampled, bool signed = false)
        => (from measured in Calls.OnGeometry([source], IO.pure(source).Bind(static geometry => geometry switch {
            Extrusion { CapCount: > 0 } or BrepFace => BrepConversion.Scoped(geometry).Map(static GeometryBase (brep) => brep),
            { IsDocumentControlled: true } => Scopes.Acquired(Calls.Copied(geometry)),
            _ => IO.pure(geometry),
        }))
            let box = measured.GetBoundingBox(accurate: true)
            from bounds in IO.lift(() => box.ToBounds())
            from reachable in IO.lift(() => Distance(measured, box.Center))
            from value in sampled(new ScalarField.Function(point => Distance(measured, point.ToPoint3d(), signed).IfFail(double.NaN), bounds, MinimumSlope: 1d))
            select value).Bracket();

    private static Fin<ClosestPoint> Required(GeometryBase subject, Point3d point) => Foot(subject, point, None).Bind(foot => foot.ToFin(Fault.Of(RhinoReason.Missing, (subject.ObjectType, point))));

    private static Fin<Option<ClosestPoint>> Reached(GeometryBase subject, Point3d point, double reach)
        => subject switch {
            Curve curve => curve.ClosestPoint(point, out double t, reach) && curve.PointAt(t) is var at
                ? Some(new ClosestPoint(at, curve is PolyCurve polycurve ? Some(new ComponentIndex(ComponentIndexType.PolycurveSegment, polycurve.SegmentIndex(t))) : None,
                    [t], None) { Tangent = Conversions.Present(curve.TangentAt(t)).Filter(static direction => !direction.IsZero) })
                : None,
            BrepFace face => face.ClosestPointOnFace(point, out double u, out double v, reach) && face.PointAt(u, v) is var at
                ? Some(new ClosestPoint(at, Some(new ComponentIndex(ComponentIndexType.BrepFace, face.FaceIndex)), [u, v], Conversions.Present(face.OrientedNormalAt(u, v))))
                : None,
            Extrusion { CapCount: > 0 } extrusion => Capped(extrusion, point, reach),
            Surface surface => surface.ClosestPoint(point, out double u, out double v) && surface.PointAt(u, v) is var at
                ? Some(new ClosestPoint(at, None, [u, v], Conversions.Present(surface.NormalAt(u, v))))
                : None,
            Brep brep => brep.ClosestPoint(point, out Point3d at, out ComponentIndex component, out double s, out double t, reach, out Vector3d direction)
                ? Some(component.ComponentIndexType is ComponentIndexType.BrepEdge
                    ? new ClosestPoint(at, component, [s], Mean(brep.Edges[component.Index], at)) { Tangent = Conversions.Present(direction) }
                    : new ClosestPoint(at, component, [s, t], Conversions.Present(direction)))
                : None,
            Mesh mesh => Optional(mesh.ClosestMeshPoint(point, reach)).Map(found => new ClosestPoint(
                found.Point, Some(found.ComponentIndex), found.ComponentIndex.ComponentIndexType switch {
                    ComponentIndexType.MeshFace => toSeq(found.T),
                    ComponentIndexType.MeshTopologyEdge => [found.EdgeParameter],
                    _ => [],
                }, Conversions.Present(mesh.NormalAt(found)))),
            SubD subd => subd.ClosestPoint(point, out Point3d at, out SubDComponentParameter on, reach)
                ? Some(new ClosestPoint(at, Some(on.ComponentIndex),
                    on.IsFaceParameter ? [on.FaceCornerIndex, on.FaceCornerParameters.X, on.FaceCornerParameters.Y] : on.IsEdgeParameter ? [on.EdgeParameter] : [],
                    Conversions.Present(subd.Evaluate(on, out _, out Vector3d normal), normal)))
                : None,
            Point held => Some(new ClosestPoint(held.Location, None, [], None)),
            PointCloud cloud => Conversions.Present(cloud.ClosestPoint(point)).Map(index => OnCloud(cloud, index)),
            _ => Fault.Of(RhinoReason.Mismatched, subject.ObjectType),
        };

    private static ClosestPoint OnCloud(PointCloud cloud, int index)
        => new(cloud.PointAt(index), Some(new ComponentIndex(ComponentIndexType.PointCloudPoint, index)), [], cloud.ContainsNormals ? Conversions.Present(cloud[index].Normal) : None);

    private static Option<Vector3d> Mean(BrepEdge edge, Point3d at) {
        Vector3d mean = edge.AdjacentFaces().Select(index => edge.Brep.Faces[index])
            .Select(face => face.ClosestPoint(at, out double u, out double v) ? face.OrientedNormalAt(u, v) : Vector3d.Zero)
            .Aggregate(Vector3d.Zero, static (sum, normal) => sum + normal);
        return Conversions.Present(mean.Unitize(), mean);
    }

    private static Fin<Option<ClosestPoint>> Capped(Extrusion extrusion, Point3d point, double reach) {
        using Brep? brep = extrusion.ToBrep(splitKinkyFaces: false);
        return Conversions.Required(brep).Bind(solid => Reached(solid, point, reach));
    }

    internal static Fin<double> Reach(Option<double> within)
        => within.Match(
            Some: static reach => Fault.Unless(reach > 0d, RhinoReason.OutOfRange, reach).Map(_ => double.IsPositiveInfinity(reach) ? 0d : reach),
            None: static () => 0d);
}
