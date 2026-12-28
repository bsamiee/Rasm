using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ClosestPoint(Point3d Point, Option<ComponentIndex> Component, Seq<double> Parameters, Option<Vector3d> Normal) {
    public Option<Vector3d> Tangent { get; init; }
}

public sealed record ClosestPair(ClosestPoint OnSubject, ClosestPoint OnOther, double Distance) {
    public Option<int> Candidate { get; init; }
}

public readonly union ClosestTarget(Point3d, Mesh, Seq<GeometryBase>);

public sealed record Closest(ClosestTarget To) {
    public Option<double> Within { get; init; }

    public bool Threaded { get; init; } = true;

    // --- [PAIRS]

    public IO<Option<ClosestPair>> Run(GeometryBase subject)
        => ((To, subject) switch {
            (Point3d point, _) => Calls.OnGeometry([subject], IO.lift(() => Foot(subject, point, Within)
                .Map(foot => foot.Map(on => new ClosestPair(on, new ClosestPoint(point, None, [], None), on.Point.DistanceTo(point)))))),
            (Mesh other, Mesh mesh) => Calls.OnGeometry([mesh, other], IO.lift(() => Native.Available
                ? Measured(mesh, other)
                : Fault.Of(RhinoReason.Unavailable, nameof(Closest)))),
            (Mesh other, Curve curve) => Calls.OnGeometry([curve, other], Paired(curve, [other])),
            (Seq<GeometryBase> candidates, Curve curve) => Calls.OnGeometry(candidates.Add(curve), Paired(curve, candidates)),
            (null, _) => IO.fail<Option<ClosestPair>>(Fault.Of(RhinoReason.Missing, nameof(To))),
            _ => IO.fail<Option<ClosestPair>>(Fault.Of(RhinoReason.Mismatched, subject.ObjectType)),
        }).Bind(found => IO.lift(found.IsSome || Within.IsSome ? Fin.Succ(found) : Fault.Of(RhinoReason.Missing, subject.ObjectType)));

    private IO<Option<ClosestPair>> Paired(Curve curve, Seq<GeometryBase> candidates)
        => from reach in IO.lift(Reach(Within))
           from token in cancelToken
           from indexed in IO.lift(() => Native.Available ? Search.Indexed(candidates.Add(curve), token) : unit)
           from found in IO.lift(Fin<Option<ClosestPair>> () => {
               bool hit = curve.ClosestPoints(candidates, out Point3d onCurve, out Point3d onObject, out int which, reach);
               return hit switch {
                   false => Option<ClosestPair>.None,
                   true when which < 0 || which >= candidates.Count => Fault.Of(RhinoReason.Mismatched, candidates.Count, which),
                   true => (Foot(curve, onCurve, None), Foot(candidates[which], onObject, None))
                       .Apply((subject, other) => Some(new ClosestPair(subject.IfNone(new ClosestPoint(onCurve, None, [], None)),
                           other.IfNone(new ClosestPoint(onObject, None, [], None)), onCurve.DistanceTo(onObject)) { Candidate = which })).As(),
               };
           })
           select found.Filter(pair => Within.ForAll(limit => pair.Distance <= limit));

    [SupportedOSPlatform("macos")]
    private unsafe Fin<Option<ClosestPair>> Measured(Mesh first, Mesh second)
        => Reach(Within).Bind(_ => Native.Value<rhino_mesh_proximity>((first.ObjectType, second.ObjectType), pair => ModelingNative.rhino_meshes_closest_points_read(
                (ON_Geometry*)Interop.NativeGeometryConstPointer(first), (ON_Geometry*)Interop.NativeGeometryConstPointer(second),
                Conversions.Unset(Within.Filter(double.IsFinite)), Threaded, pair), first, second).Found)
            .Map(found => found.Map(pair => new ClosestPair(Located(first, pair.a), Located(second, pair.b), pair.a.point.DistanceTo(pair.b.point))));

    private static ClosestPoint Located(Mesh mesh, rhino_mesh_location at)
        => new(at.point, Some(new ComponentIndex(ComponentIndexType.MeshFace, at.face)), LanguageExt.Seq.createRange((ReadOnlySpan<double>)at.weights),
            Conversions.Present(mesh.NormalAt(at.face, at.weights[0], at.weights[1], at.weights[2], at.weights[3])));

    // --- [FEET]

    public static Fin<Option<ClosestPoint>> Foot(GeometryBase subject, Point3d point, Option<double> within)
        => from reach in Reach(within)
           from valid in Fault.Unless(point.IsValid, RhinoReason.Invalid, point)
           from foot in Reached(subject, point, reach)
           select foot.Filter(held => held.Point.IsValid && within.ForAll(limit => held.Point.DistanceTo(point) <= limit));

    public static Fin<double> Distance(GeometryBase subject, Point3d point)
        => Foot(subject, point, None).Bind(foot => foot.Map(held => held.Point.DistanceTo(point)).ToFin(Fault.Of(RhinoReason.Missing, (subject.ObjectType, point))));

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
            Brep brep => brep.ClosestPoint(point, out Point3d at, out ComponentIndex component, out double s, out double t, reach, out Vector3d normal)
                ? Some(component.ComponentIndexType is ComponentIndexType.BrepEdge
                    ? new ClosestPoint(at, component, [s], None) { Tangent = Conversions.Present(normal) }
                    : new ClosestPoint(at, component, [s, t], Conversions.Present(normal)))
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
            PointCloud cloud => Conversions.Present(cloud.ClosestPoint(point)).Map(index => new ClosestPoint(
                cloud.PointAt(index), Some(new ComponentIndex(ComponentIndexType.PointCloudPoint, index)), [],
                cloud.ContainsNormals ? Conversions.Present(cloud[index].Normal) : None)),
            _ => Fault.Of(RhinoReason.Mismatched, subject.ObjectType),
        };

    private static Fin<Option<ClosestPoint>> Capped(Extrusion extrusion, Point3d point, double reach) {
        using Brep? brep = extrusion.ToBrep(splitKinkyFaces: false);
        return Conversions.Required(brep).Bind(solid => Reached(solid, point, reach));
    }

    internal static Fin<double> Reach(Option<double> within)
        => within.Match(
            Some: static reach => Fault.Unless(reach > 0d, RhinoReason.OutOfRange, reach).Map(_ => double.IsPositiveInfinity(reach) ? 0d : reach),
            None: static () => 0d);
}
