using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RayHit(int Target, Option<ComponentIndex> Component, Point3d Point, Option<Vector3d> Normal, double Distance);

public sealed record RayCast(IterableNE<Ray3d> Rays) {
    [Range(1, 1000)]
    public int Reflections { get; init; } = 1;

    public bool HonorTrims { get; init; } = true;

    public bool Threaded { get; init; } = true;

    private sealed record Traced(int At, Option<Ray3d> Ray, Seq<RayHit> Hits) {
        internal Traced Advanced(Ray3d ray, RayHit hit, double offset, int remaining)
            => this with {
                Hits = Hits.Add(hit),
                Ray = hit.Normal.Filter(_ => remaining > 1)
                    .Map(normal => Transform.Mirror(hit.Point, normal) * ray.Direction)
                    .Filter(static direction => direction.IsValid && !direction.IsZero)
                    .Map(direction => new Ray3d(hit.Point + direction * (offset / direction.Length), direction)),
            };
    }

    public IO<Seq<Seq<RayHit>>> Run(Conditions conditions, Seq<GeometryBase> targets)
        => Calls.OnGeometry(targets,
            (from reflections in IO.lift(Fault.Unless(Reflections is >= 1 and <= 1000, RhinoReason.OutOfRange, Reflections))
             from rays in IO.lift(() => Calls.Each(toSeq(Rays), static (ray, index) =>
                 Fault.Unless(ray.Position.IsValid && ray.Direction.IsValid && !ray.Direction.IsZero, RhinoReason.Invalid, ray, index).Map(_ => ray)))
             from lowered in targets.Map(static (target, index) => (Target: target, Index: index)).MapM(row => row.Target switch {
                 Extrusion extrusion => Scopes.Acquired(Calls.Of<GeometryBase>(() => extrusion.ToBrep(splitKinkyFaces: false))),
                 Mesh or Brep or Surface => IO.pure(row.Target),
                 _ => IO.fail<GeometryBase>(Fault.Of(RhinoReason.Mismatched, row.Target.ObjectType, row.Index)),
             })
             let indexed = lowered.Map(static (geometry, index) => (Geometry: geometry, Index: index)).Strict()
             let meshes = indexed.Choose(static row => row.Geometry is Mesh mesh ? Some((row.Index, Mesh: mesh)) : None).Strict()
             let surfaces = indexed.Filter(static row => row.Geometry is not Mesh).Strict()
             let shootable = surfaces.Map(static row => row.Geometry).Strict()
             from token in cancelToken
             from paths in meshes.IsEmpty
                 ? IO.lift(() => rays.TraverseM(ray => token.IsCancellationRequested ? Errors.Cancelled
                     : Shot(ray, shootable, Reflections).FoldM(Seq<RayHit>(), (hits, shot) => SurfaceHit(shot, surfaces, hits, ray.Position).Map(hits.Add)).As()).As())
                 : IO.lift(() => TracedPaths(conditions.Tolerances.Absolute, rays, meshes, shootable, surfaces, token))
             select paths).Bracket());

    // --- [REFLECTIONS]

    private Seq<RayShootEvent> Shot(Ray3d ray, Seq<GeometryBase> shootable, int reflections)
        => shootable.IsEmpty ? [] : toSeq(Intersection.RayShoot(shootable, ray, reflections, HonorTrims));

    private Fin<Seq<Seq<RayHit>>> TracedPaths(double tolerance, Seq<Ray3d> rays, Seq<(int Index, Mesh Mesh)> meshes, Seq<GeometryBase> shootable,
        Seq<(GeometryBase Geometry, int Index)> surfaces, CancellationToken token)
        => Monad.recur<Fin, (int Left, Seq<Traced> Paths), Seq<Seq<RayHit>>>(
            (Reflections, rays.Map(static (ray, at) => new Traced(at, Some(ray), [])).Strict()),
            state => state.Paths.Choose(static path => path.Ray.Map(ray => (Path: path, Ray: ray))).Strict() switch {
                { IsEmpty: false } live when state.Left > 0 => Bounced(tolerance, meshes, shootable, surfaces, state.Left, live, token)
                    .Map(bounced => Next.Loop<(int Left, Seq<Traced> Paths), Seq<Seq<RayHit>>>((state.Left - 1, state.Paths.Filter(static path => path.Ray.IsNone) + bounced))),
                _ => Next.Done<(int Left, Seq<Traced> Paths), Seq<Seq<RayHit>>>(toSeq(state.Paths.OrderBy(static path => path.At)).Map(static path => path.Hits).Strict()),
            }).As();

    private Fin<Seq<Traced>> Bounced(double tolerance, Seq<(int Index, Mesh Mesh)> meshes, Seq<GeometryBase> shootable,
        Seq<(GeometryBase Geometry, int Index)> surfaces, int left, Seq<(Traced Path, Ray3d Ray)> live, CancellationToken token) {
        Seq<Ray3d> rays = live.Map(static row => row.Ray).Strict();
        return meshes.TraverseM(mesh => token.IsCancellationRequested
                ? Errors.Cancelled
                : Conversions.Required(Intersection.MeshRays(mesh.Mesh, rays, Threaded), subject: mesh.Index)
                    .Bind(values => Fault.Unless(values.Length == rays.Count, RhinoReason.Mismatched, (values.Length, rays.Count), mesh.Index)
                        .Map(_ => (mesh.Index, mesh.Mesh, Values: values)))).As()
            .Bind(parameters => Advanced(tolerance, shootable, surfaces, left, live, parameters));
    }

    private Fin<Seq<Traced>> Advanced(double tolerance, Seq<GeometryBase> shootable, Seq<(GeometryBase Geometry, int Index)> surfaces,
        int left, Seq<(Traced Path, Ray3d Ray)> live, Seq<(int Index, Mesh Mesh, double[] Values)> parameters)
        => Calls.Each(live, (row, at) => {
            (Traced path, Ray3d ray) = row;
            Option<(int Index, Mesh Mesh, double Parameter)> nearest = toSeq(parameters
                .Filter(mesh => mesh.Values[at] >= 0d)
                .Map(mesh => (mesh.Index, mesh.Mesh, Parameter: mesh.Values[at]))
                .OrderBy(static mesh => mesh.Parameter)).Head;
            Option<Fin<RayHit>> hit = Shot(ray, shootable, 1).Head
                .Filter(shot => nearest.ForAll(mesh => ray.Position.DistanceTo(shot.Point) < mesh.Parameter * ray.Direction.Length))
                .Map(shot => SurfaceHit(shot, surfaces, path.Hits, ray.Position))
                | nearest.Map(mesh => MeshHit(mesh.Index, mesh.Mesh, ray.PointAt(mesh.Parameter), path.Hits, ray.Position));
            return hit.Map(found => found.Map(held => path.Advanced(ray, held, tolerance, left))).IfNone(() => path with { Ray = None });
        });

    private static Fin<RayHit> MeshHit(int target, Mesh mesh, Point3d point, Seq<RayHit> hits, Point3d origin)
        => Conversions.Required(mesh.ClosestMeshPoint(point, 0d), target, point).Map(hit => {
            Vector3d normal = hit.GetTriangle(out int a, out int b, out int c)
                ? new Plane(mesh.Vertices.Point3dAt(a), mesh.Vertices.Point3dAt(b), mesh.Vertices.Point3dAt(c)).ZAxis
                : mesh.NormalAt(hit);
            return new RayHit(target, new ComponentIndex(ComponentIndexType.MeshFace, hit.FaceIndex), point,
                Conversions.Present(normal).Filter(static vector => !vector.IsZero), Distance(hits, origin, point));
        });

    private static Fin<RayHit> SurfaceHit(RayShootEvent shot, Seq<(GeometryBase Geometry, int Index)> surfaces, Seq<RayHit> hits, Point3d origin)
        => from target in Conversions.Required(surfaces.At(shot.GeometryIndex), subject: shot.GeometryIndex)
           from surface in target.Geometry switch {
               Brep brep => Conversions.Within(shot.BrepFaceIndex, brep.Faces.Count).Map(Surface (_) => brep.Faces[shot.BrepFaceIndex]),
               Surface held => held,
               _ => Fault.Of(RhinoReason.Mismatched, target.Geometry.ObjectType, target.Index),
           }
           select new RayHit(target.Index, Conversions.Present(surface.ComponentIndex()), shot.Point, Normal(surface, shot.Point), Distance(hits, origin, shot.Point));

    private static Option<Vector3d> Normal(Surface surface, Point3d point)
        => surface.ClosestPoint(point, out double u, out double v)
            ? Conversions.Present(surface.NormalAt(u, v) * (surface is BrepFace { OrientationIsReversed: true } ? -1d : 1d))
            : None;

    private static double Distance(Seq<RayHit> hits, Point3d origin, Point3d point)
        => hits.Last.Match(Some: previous => previous.Distance + previous.Point.DistanceTo(point), None: () => origin.DistanceTo(point));
}

public sealed record ProjectedCurves(params Seq<Curve> Values) : Shapes<Curve>(Values) {
    public Seq<int> Targets { get; init; }
}

public closed record Projection : IOperation<Seq<Curve>, ProjectedCurves> {
    public sealed record OnMeshes(Seq<Mesh> Meshes, Vector3d Direction) : Projection {
        public bool Loose { get; init; }
    }
    public sealed record OnBreps(Seq<Brep> Breps, Vector3d Direction) : Projection {
        public bool Loose { get; init; }
    }
    public sealed record OnPlane(Plane Plane) : Projection {
        public Option<Vector3d> Along { get; init; }

        internal Fin<Transform> Xform
            => Along.Map(along => Transform.ProjectAlong(Plane, along)).IfNone(() => Transform.PlanarProjection(Plane)) switch {
                var xform when xform.IsValid && !xform.IsIdentity => xform,
                _ => Fault.Of(RhinoReason.Invalid, (Plane, Along)),
            };
    }
    public sealed record PulledToFace(BrepFace Face) : Projection {
        public bool Loose { get; init; }
    }
    public sealed record PulledToMesh(Mesh Mesh) : Projection {
        public bool Loose { get; init; }
    }

    private Fin<Unit> Directed
        => this switch {
            OnMeshes { Direction: var direction } => Fault.Unless(direction.IsValid && !direction.IsZero, RhinoReason.Invalid, direction),
            OnBreps { Direction: var direction } => Fault.Unless(direction.IsValid && !direction.IsZero, RhinoReason.Invalid, direction),
            OnPlane or PulledToFace or PulledToMesh => unit,
        };

    private Seq<GeometryBase> Guides
        => this switch {
            OnMeshes held => held.Meshes.Map(static GeometryBase (mesh) => mesh),
            OnBreps held => held.Breps.Map(static GeometryBase (brep) => brep),
            PulledToFace held => [held.Face],
            PulledToMesh held => [held.Mesh],
            OnPlane => [],
        };

    // --- [CURVES]

    public IO<ProjectedCurves> Run(Conditions conditions, Seq<Curve> curves)
        => Calls.OnGeometry(Guides + curves.Map(static GeometryBase (curve) => curve), IO.lift(() => Directed).Bind(_ => this switch {
            OnMeshes held => Each(curves, curve => Calls.Many(
                () => Curve.ProjectToMesh([curve], held.Meshes, held.Direction, conditions.Tolerances.Absolute, held.Loose), minimum: 0)),
            OnBreps held => (from answer in IO.lift(() => (
                                 Values: Curve.ProjectToBrep(curves, held.Breps, held.Direction, conditions.Tolerances.Absolute, held.Loose, out int[] sources, out int[] targets),
                                 Sources: Conversions.Rows(sources), Targets: Conversions.Rows(targets)))
                             from made in Scopes.Acquired(Calls.Many(() => answer.Values, minimum: 0))
                             from paired in IO.lift(Fault.Unless(answer.Sources.Count == made.Count && answer.Targets.Count == made.Count,
                                 RhinoReason.Mismatched, (made.Count, answer.Sources.Count, answer.Targets.Count)))
                             from indices in IO.lift(Calls.Each(answer.Sources.Zip(answer.Targets), (pair, _) =>
                                 (Conversions.Within(pair.First, curves.Count), Conversions.Within(pair.Second, held.Breps.Count)).Apply(static (_, _) => unit).As()))
                             select new ProjectedCurves(made) {
                                 Sources = answer.Sources.Map(static source => Seq(source)).Strict(),
                                 Targets = answer.Targets,
                             }).BracketFail(),
            OnPlane { Along.IsNone: true } held => Each(curves, curve => Calls.Of(() => Curve.ProjectToPlane(curve, held.Plane)).Map(static projected => Seq(projected))),
            OnPlane held => IO.lift(held.Xform).Bind(xform => Each(curves, curve =>
                Scopes.Transfer(Calls.Copied(curve), copy => Calls.Accepted(() => copy.Transform(xform)).Map(_ => Seq(copy))))),
            PulledToFace held => Each(curves, curve => Calls.Many(() => Curve.PullToBrepFace(curve, held.Face, conditions.Tolerances.Absolute, held.Loose), minimum: 0)),
            PulledToMesh held => Each(curves, curve => Calls.Of(() => curve.PullToMesh(held.Mesh, conditions.Tolerances.Absolute, held.Loose)).Map(static pulled => Seq(pulled))),
        }));

    private static IO<ProjectedCurves> Each(Seq<Curve> curves, Func<Curve, IO<Seq<Curve>>> made)
        => Scopes.Transfer(curves.Map(made)).Map(static rows => Shapes<Curve>.Sourced(rows, static values => new ProjectedCurves(values)));

    // --- [POINTS]

    public IO<Seq<(Point3d Point, int Source)>> Points(Conditions conditions, Seq<Point3d> points)
        => Calls.OnGeometry(Guides, IO.lift(() => Directed.Bind(_ => this switch {
            OnMeshes held => points.IsEmpty
                ? Seq<(Point3d Point, int Source)>()
                : Indexed(points.Count, Intersection.ProjectPointsToMeshesEx(held.Meshes, points, held.Direction, conditions.Tolerances.Absolute, out int[] sources), sources),
            OnBreps held => points.IsEmpty
                ? Seq<(Point3d Point, int Source)>()
                : Indexed(points.Count, Intersection.ProjectPointsToBrepsEx(held.Breps, points, held.Direction, conditions.Tolerances.Absolute, out int[] sources), sources),
            OnPlane held => held.Xform.Bind(xform => Calls.Each(points, (point, source) => Placed(xform, point, source))),
            PulledToFace held => points.IsEmpty ? Seq<(Point3d Point, int Source)>() : Paired(points, held.Face.PullPointsToFace(points, conditions.Tolerances.Absolute)),
            PulledToMesh held => points.IsEmpty ? Seq<(Point3d Point, int Source)>() : Paired(points, held.Mesh.PullPointsToMesh(points)),
        })));

    private static Fin<(Point3d Point, int Source)> Placed(Transform xform, Point3d point, int source)
        => (point, xform * point) switch {
            ( { IsValid: true }, { IsValid: true } projected) => (Point: projected, Source: source),
            _ => Fault.Of(RhinoReason.Invalid, point, source),
        };

    private static Fin<Seq<(Point3d Point, int Source)>> Indexed(int count, Point3d[]? projected, int[]? sources)
        => from found in Conversions.Required(projected)
           from indices in Conversions.Required(sources)
           from paired in Fault.Unless(found.Length == indices.Length, RhinoReason.Mismatched, (found.Length, indices.Length))
           from rows in Calls.Each(toSeq(indices), (source, index) => Conversions.Within(source, count).Map(_ => (Point: found[index], Source: source)))
           select rows;

    private static Fin<Seq<(Point3d Point, int Source)>> Paired(Seq<Point3d> points, Point3d[]? pulled)
        => Conversions.Required(pulled).Bind(found => Fault.Unless(found.Length == points.Count, RhinoReason.Mismatched, (found.Length, points.Count))
            .Map(_ => toSeq(found).Map(static (point, source) => (Point: point, Source: source)).Strict()));
}
