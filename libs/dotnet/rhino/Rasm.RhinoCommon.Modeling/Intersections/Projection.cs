using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rasm.Traversals;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RayHit(int Target, Option<ComponentIndex> Component, Point3d Point, Option<Vector3d> Normal, double SegmentLength, double PriorDistance = 0d) {
    public Seq<int> MeshFaces { get; init; }

    public double Distance => PriorDistance + SegmentLength;
}

public sealed record RayCast(IterableNE<Ray3d> Rays) {
    private const int MaximumReflections = 1000;

    [Range(1, MaximumReflections)]
    public int Reflections { get; init; } = 1;

    public bool HonorTrims { get; init; } = true;

    public bool Threaded { get; init; } = true;

    public Func<int, Seq<int>, Option<int>> SelectFace { get; init; } = static (_, faces) => faces.Head;

    private Fin<Seq<Ray3d>> Validated => Calls.Each(toSeq(Rays), static (ray, index) =>
        Fault.Unless(ray.Position.IsValid && ray.Direction.IsValid && !ray.Direction.IsZero, RhinoReason.Invalid, ray, index).Map(_ => ray));

    public IO<Seq<Option<double>>> Distances(Mesh mesh)
        => Calls.OnGeometry([mesh], IO.lift(() => Validated.Bind(rays => Parameters(mesh, rays)
            .Map(values => rays.Map((ray, index) => Conversions.Present(values[index] >= 0d, values[index] * ray.Direction.Length)).Strict()))));

    private Fin<double[]> Parameters(Mesh mesh, Seq<Ray3d> rays, Option<int> index = default)
        => Conversions.Required(Intersection.MeshRays(mesh, rays, Threaded), index)
            .Bind(values => Fault.Unless(values.Length == rays.Count, RhinoReason.Mismatched, (values.Length, rays.Count), index).Map(_ => values));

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
            (from reflections in IO.lift(Fault.Unless(Reflections is >= 1 and <= MaximumReflections, RhinoReason.OutOfRange, Reflections))
             from rays in IO.lift(() => Validated)
             from lowered in targets.Map(static (target, index) => (Target: target, Index: index)).MapM(row => row.Target switch {
                 Extrusion => BrepConversion.Scoped(row.Target).Map(static GeometryBase (brep) => brep),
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

    private Seq<RayShootEvent> Shot(Ray3d ray, Seq<GeometryBase> shootable, int reflections) => shootable.IsEmpty ? [] : toSeq(Intersection.RayShoot(shootable, ray, reflections, HonorTrims));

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
        return meshes.TraverseM(mesh => token.IsCancellationRequested ? Errors.Cancelled : Parameters(mesh.Mesh, rays, mesh.Index)).As()
            .Bind(parameters => Calls.Each(live, (row, at) => {
                (Traced path, Ray3d ray) = row;
                Option<(double Parameter, int Row)> nearest = parameters.Map((values, index) => (Parameter: values[at], Row: index))
                    .Filter(static candidate => candidate.Parameter >= 0d)
                    .Min<Seq, (double, int)>();
                Option<Fin<RayHit>> hit = Shot(ray, shootable, 1).Head
                    .Filter(shot => nearest.ForAll(mesh => ray.Position.DistanceTo(shot.Point) < mesh.Parameter * ray.Direction.Length))
                    .Map(shot => SurfaceHit(shot, surfaces, path.Hits, ray.Position))
                    || nearest.Map(candidate => MeshHit(meshes[candidate.Row], ray, path.Hits));
                return hit.Map(found => found.Map(held => path.Advanced(ray, held, tolerance, left))).IfNone(() => path with { Ray = None });
            }));
    }

    private Fin<RayHit> MeshHit((int Index, Mesh Mesh) target, Ray3d ray, Seq<RayHit> hits) {
        Mesh mesh = target.Mesh;
        double parameter = Intersection.MeshRay(mesh, ray, out int[] faces);
        Option<Vector3d> Normal(int a, int b, int c)
            => Conversions.Present(new Plane(mesh.Vertices.Point3dAt(a), mesh.Vertices.Point3dAt(b), mesh.Vertices.Point3dAt(c)).ZAxis).Filter(static normal => !normal.IsZero);

        Option<Vector3d> At(int index, Point3d point) {
            MeshFace face = mesh.Faces[index];
            return face.IsTriangle ? Normal(face.A, face.B, face.C) : Optional(mesh.ClosestMeshPoint(point, 0d))
                .Filter(witness => witness.FaceIndex == index).Bind(witness => witness.GetTriangle(out int a, out int b, out int c) ? Normal(a, b, c) : None);
        }

        return from found in Fault.Unless(parameter is >= 0d and < double.PositiveInfinity, RhinoReason.Declined, ray, target.Index)
               let indices = Conversions.Rows(faces)
               from present in Fault.Unless(!indices.IsEmpty, RhinoReason.Missing, ray, target.Index)
               let chosen = SelectFace(target.Index, indices)
               from selected in Fault.Unless(chosen.ForAll(index => indices.Exists(face => face == index)), RhinoReason.Mismatched, chosen, target.Index)
               let point = ray.PointAt(parameter)
               let component = chosen.Map(static index => new ComponentIndex(ComponentIndexType.MeshFace, index))
               select Hit(target.Index, component, point, chosen.Bind(index => At(index, point)), hits, ray.Position) with { MeshFaces = indices };
    }

    private static Fin<RayHit> SurfaceHit(RayShootEvent shot, Seq<(GeometryBase Geometry, int Index)> surfaces, Seq<RayHit> hits, Point3d origin)
        => Conversions.Required(surfaces.At(shot.GeometryIndex), subject: shot.GeometryIndex).Bind(target => {
            Fin<Surface> face = target.Geometry switch {
                Brep brep => Conversions.Within(shot.BrepFaceIndex, brep.Faces.Count).Map(Surface (_) => brep.Faces[shot.BrepFaceIndex]),
                Surface held => held,
                _ => Fault.Of(RhinoReason.Mismatched, target.Geometry.ObjectType, target.Index),
            };
            return face.Map(surface => Hit(target.Index, Conversions.Present(surface.ComponentIndex()), shot.Point,
                surface.ClosestPoint(shot.Point, out double u, out double v) ? Conversions.Present(surface.OrientedNormalAt(u, v)) : None,
                hits, origin));
        });

    private static RayHit Hit(int target, Option<ComponentIndex> component, Point3d point, Option<Vector3d> normal, Seq<RayHit> hits, Point3d origin) {
        double length = hits.Last.Map(static previous => previous.Point).IfNone(origin).DistanceTo(point);
        return new RayHit(target, component, point, normal, length, hits.Last.Map(static previous => previous.Distance).IfNone(0d));
    }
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
                { IsValid: true, IsIdentity: false } xform => xform,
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
        => Calls.OnGeometry([.. Guides, .. curves], IO.lift(() => Directed).Bind(_ => this switch {
            OnMeshes held => Each(curves, curve => Calls.Many(
                () => Curve.ProjectToMesh([curve], held.Meshes, held.Direction, conditions.Tolerances.Absolute, held.Loose), minimum: 0)),
            OnBreps held => (from answer in Scopes.Captured(() => (
                                 Values: Curve.ProjectToBrep(curves, held.Breps, held.Direction, conditions.Tolerances.Absolute, held.Loose, out int[] sources, out int[] targets),
                                 Sources: sources, Targets: targets), static made => made.Values ?? [])
                             from made in Calls.Many(() => answer.Values, minimum: 0)
                             let sources = Conversions.Rows(answer.Sources)
                             let targets = Conversions.Rows(answer.Targets)
                             from paired in IO.lift(Fault.Unless(sources.Count == made.Count && targets.Count == made.Count, RhinoReason.Mismatched, (made.Count, sources.Count, targets.Count)))
                             from indices in IO.lift(Calls.Each(sources.Zip(targets), (pair, _) =>
                                 (Conversions.Within(pair.First, curves.Count), Conversions.Within(pair.Second, held.Breps.Count)).Apply(static (_, _) => unit).As()))
                             select new ProjectedCurves(made) { Sources = sources.Map(static source => Seq(source)).Strict(), Targets = targets }).BracketFail(),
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
            OnPlane held => held.Xform.Bind(xform => Calls.Each(points, (point, source) => Conversions.Present(point).Map(valid => xform * valid).Bind(Conversions.Present)
                .Match<Fin<(Point3d Point, int Source)>>(projected => (projected, source), () => Fault.Of(RhinoReason.Invalid, point, source)))),
            OnMeshes or OnBreps or PulledToFace or PulledToMesh when points.IsEmpty => Seq<(Point3d Point, int Source)>(),
            OnMeshes held => Indexed(points.Count,
                Intersection.ProjectPointsToMeshesEx(held.Meshes, points, held.Direction, conditions.Tolerances.Absolute, out int[] sources), sources),
            OnBreps held => Indexed(points.Count,
                Intersection.ProjectPointsToBrepsEx(held.Breps, points, held.Direction, conditions.Tolerances.Absolute, out int[] sources), sources),
            PulledToFace held => Paired(points, held.Face.PullPointsToFace(points, conditions.Tolerances.Absolute)),
            PulledToMesh held => Paired(points, held.Mesh.PullPointsToMesh(points)),
        })));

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
