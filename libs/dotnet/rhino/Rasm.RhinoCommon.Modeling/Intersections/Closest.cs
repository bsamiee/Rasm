using System.ComponentModel;
using System.Runtime.Versioning;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Place on a shape, by the component it lies on and the parameters there. The normal on an edge of a solid is the mean of its faces")]
public sealed record ClosestPoint(Point3d Point, Option<ComponentIndex> Component, Seq<double> Parameters, Option<Vector3d> Normal) {
    public Option<Vector3d> Tangent { get; init; }
}

public sealed record ClosestPair(ClosestPoint OnSubject, ClosestPoint OnOther) {
    public int Candidate { get; init; }

    public double Distance => OnSubject.Point.DistanceTo(OnOther.Point);

    internal ClosestPair Swapped() => this with { OnSubject = OnOther, OnOther = OnSubject };
}

[Description("Where a shape comes nearest to any of a number of others, whatever kind each of them is")]
public sealed record Closest(params Seq<GeometryBase> To) {
    [Description("Distance beyond which nothing counts")]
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
            (PointCloud cloud, _) => IO.lift(() => Foot(other, cloud.PointAt(0), None).Map(_ => ParallelEnumerable.Range(0, cloud.Count)
                .Select(index => Foot(other, cloud.PointAt(index), Within).ToOption().Flatten().Map(on => new ClosestPair(OnCloud(cloud, index), on)))
                .Aggregate(Option<ClosestPair>.None, Nearest, Nearest, static nearest => nearest))),
            (_, Curve or Point or PointCloud) => Apart(conditions, other, subject, reach).Map(static pair => pair.Map(static held => held.Swapped())),
            (Mesh first, Mesh second) => IO.lift(() => Native.Available ? Measured(first, second) : Fault.Of(RhinoReason.Unavailable, nameof(Closest))),
            _ => (from first in Crossing.Meshed(conditions, subject)
                  from second in Crossing.Meshed(conditions, other)
                  from near in (this with { Within = None }).Apart(conditions, first, second, 0d)
                  from exact in IO.lift(() => near.Traverse(pair => Settled(conditions.Tolerances.Absolute, subject, other, pair.OnSubject.Point)).As())
                  select exact).Bracket(),
        };

    private static Option<ClosestPair> Nearest(Option<ClosestPair> held, Option<ClosestPair> next) => held.Exists(pair => next.ForAll(other => pair.Distance <= other.Distance)) ? held : next;

    [Description("Goes back and forth between two exact shapes until neither place moves the other nearer")]
    private static Fin<ClosestPair> Settled(double tolerance, GeometryBase subject, GeometryBase other, Point3d start) {
        const int Steps = 64;
        return Nearer(start).Bind(first => Onward(first, Steps));

        Fin<ClosestPair> Nearer(Point3d at)
            => from onOther in Required(other, at)
               from onSubject in Required(subject, onOther.Point)
               select new ClosestPair(onSubject, onOther);

        Fin<ClosestPair> Onward(ClosestPair held, int left)
            => Nearer(held.OnSubject.Point).Bind(next => left is 0 || held.Distance - next.Distance <= tolerance / Steps ? next : Onward(next, left - 1));
    }

    private IO<Option<ClosestPair>> Beside(Curve curve, Seq<GeometryBase> candidates, double reach)
        => from token in cancelToken
           from indexed in IO.lift(() => Native.Available ? Search.Indexed(candidates.Add(curve), token) : unit)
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
        => Native.Value<rhino_mesh_proximity>((first.ObjectType, second.ObjectType), pair => ModelingNative.rhino_meshes_closest_points_read(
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

    [Description("Distance of a place from a shape. Signed, it is negative behind the side the shape's normals look to")]
    public static Fin<double> Distance(GeometryBase subject, Point3d point, bool signed = false)
        => from foot in Required(subject, point)
           let reach = foot.Point.DistanceTo(point)
           select signed && foot.Normal.Exists(normal => (point - foot.Point) * normal < 0d) ? -reach : reach;

    [Description("That distance everywhere, to be read while the shape is held. MeshField.Of over it says how far a scan strays from the solid it was built after")]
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
