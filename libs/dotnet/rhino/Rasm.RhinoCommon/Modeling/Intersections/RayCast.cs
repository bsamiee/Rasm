using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RayHit(int Target, Option<ComponentIndex> Component, Point3d Point, Option<Vector3d> Normal, double SegmentLength, double PriorDistance = 0d) {
    public Seq<int> MeshFaces { get; init; }

    public double Distance => PriorDistance + SegmentLength;
}

public sealed record RayCast(IterableNE<Ray3d> Rays) {
    [Range(1, int.MaxValue)]
    public int Reflections { get; init; } = 1;

    public bool HonorTrims { get; init; } = true;
    public bool Threaded { get; init; } = true;
    public Func<int, Seq<int>, Option<int>> SelectFace { get; init; } = static (_, faces) => faces.Head;

    private Fin<Seq<Ray3d>> Validated => Calls.Each(toSeq(Rays), static (ray, index) =>
        Fault.Unless(ray.Position.IsValid && ray.Direction.IsValid && !ray.Direction.IsZero, RhinoReason.Invalid, ray, index).Map(_ => ray));

    public IO<Seq<Option<double>>> Distances(Mesh mesh)
        => Calls.OnGeometry([mesh], IO.lift(() => Validated.Bind(rays => Parameters(mesh, [.. rays])
            .Map(values => rays.Map((ray, index) => Conversions.Present(values[index] >= 0d, values[index] * ray.Direction.Length)).Strict()))));

    private Fin<double[]> Parameters(Mesh mesh, Ray3d[] rays, Option<int> index = default)
        => Conversions.Required(Intersection.MeshRays(mesh, rays, Threaded), index)
            .Bind(values => Fault.Unless(values.Length == rays.Length, RhinoReason.Mismatched, (values.Length, rays.Length), index).Map(_ => values));

    public IO<Seq<Seq<RayHit>>> Run(Conditions conditions, Seq<GeometryBase> targets)
        => Calls.OnGeometry(targets,
            (from reflections in IO.lift(Fault.Unless(Reflections > 0, RhinoReason.OutOfRange, Reflections))
             from rays in IO.lift(() => Validated)
             from lowered in targets.Map(static (target, index) => (Target: target, Index: index)).MapM(row => row.Target switch {
                 Extrusion or SubD => BrepConversion.Scoped(row.Target).Map(static GeometryBase (brep) => brep),
                 Mesh or Brep or Surface => IO.pure(row.Target),
                 _ => IO.fail<GeometryBase>(Fault.Of(RhinoReason.Mismatched, row.Target.ObjectType, row.Index)),
             })
             let indexed = lowered.Map(static (geometry, index) => (Geometry: geometry, Index: index)).Strict()
             let meshes = indexed.Choose(static row => row.Geometry is Mesh mesh ? Some((row.Index, Mesh: mesh)) : None).Strict()
             let surfaces = indexed.Filter(static row => row.Geometry is not Mesh).Strict()
             let shootable = surfaces.Map(static row => row.Geometry).Strict()
             from paths in Enumerable.Range(0, Reflections).FoldWhileM(rays.Map(static ray => (Ray: Some(ray), Hits: Seq<RayHit>())).Strict(), (prior, _) =>
                 IO.lift(() => Bounced(conditions.Tolerances.Absolute, meshes, surfaces, shootable, prior))
                     .Map<Next<Seq<(Option<Ray3d> Ray, Seq<RayHit> Hits)>, Seq<(Option<Ray3d> Ray, Seq<RayHit> Hits)>>>(static next =>
                         next.Exists(static path => path.Ray.IsSome) ? Loop(next) : Pure(next)))
             select paths.Map(static path => path.Hits).Strict()).Bracket());

    private Fin<Seq<(Option<Ray3d> Ray, Seq<RayHit> Hits)>> Bounced(
        double tolerance, Seq<(int Index, Mesh Mesh)> meshes, Seq<(GeometryBase Geometry, int Index)> surfaces, Seq<GeometryBase> shootable, Seq<(Option<Ray3d> Ray, Seq<RayHit> Hits)> paths) {
        Ray3d[] live = meshes.IsEmpty ? [] : [.. paths.Choose(static path => path.Ray)];
        return meshes.TraverseM(Cast).As().Bind(parameters => Calls.Each(
            paths.Zip(paths.Scan(0, static (at, path) => path.Ray.IsSome ? at + 1 : at)), (row, _) => row.First.Ray.Match(
                Some: ray => Struck(ray, parameters, row.Second, row.First.Hits).Map(hit => (
                    Ray: hit.Bind(found => found.Normal.Map(normal => Transform.Mirror(found.Point, normal) * ray.Direction)
                        .Filter(static direction => direction.IsValid && !direction.IsZero)
                        .Map(direction => new Ray3d(found.Point + direction * (tolerance / direction.Length), direction))),
                    Hits: row.First.Hits + hit.ToSeq())),
                None: () => row.First)));

        Fin<(double[] Values, Option<int[]> Faces)> Cast((int Index, Mesh Mesh) target)
            => live is [var one]
                ? (new[] { Intersection.MeshRay(target.Mesh, one, out int[] faces) }, Some(faces))
                : Parameters(target.Mesh, live, target.Index).Map(static values => (values, Option<int[]>.None));

        Fin<Option<RayHit>> Struck(Ray3d ray, Seq<(double[] Values, Option<int[]> Faces)> parameters, int at, Seq<RayHit> hits) {
            Option<(double Parameter, int Row)> nearest = parameters.Map((batch, index) => (Parameter: batch.Values[at], Row: index))
                .Filter(static candidate => candidate.Parameter >= 0d).Min<Seq, (double, int)>();
            Option<RayShootEvent> shot = (shootable.IsEmpty ? [] : toSeq(Intersection.RayShoot(shootable, ray, 1, HonorTrims))).Head
                .Filter(found => nearest.ForAll(mesh => ray.Position.DistanceTo(found.Point) < mesh.Parameter * ray.Direction.Length));
            Option<Fin<RayHit>> hit = shot.Map(found => SurfaceHit(found, surfaces, hits, ray.Position)) || nearest.Map(candidate => {
                (int Index, Mesh Mesh) target = meshes[candidate.Row];
                (double parameter, int[] faces) = parameters[candidate.Row].Faces.Match(
                    Some: known => (candidate.Parameter, known),
                    None: () => (Intersection.MeshRay(target.Mesh, ray, out int[] indices), indices));
                return MeshHit(target, ray, hits, parameter, faces);
            });
            return hit.Traverse(identity).As();
        }
    }

    private Fin<RayHit> MeshHit((int Index, Mesh Mesh) target, Ray3d ray, Seq<RayHit> hits, double parameter, int[] faces) {
        Mesh mesh = target.Mesh;
        static Option<Vector3d> Normal(Mesh source, int a, int b, int c)
            => Conversions.Present(new Plane(source.Vertices.Point3dAt(a), source.Vertices.Point3dAt(b), source.Vertices.Point3dAt(c)).ZAxis).Filter(static normal => !normal.IsZero);

        Option<Vector3d> At(int index, Point3d point) {
            MeshFace face = mesh.Faces[index];
            return face.IsTriangle ? Normal(mesh, face.A, face.B, face.C) : Triangle(mesh, index) || Selected();

            Option<Vector3d> Triangle(Mesh source, int at)
                => Optional(source.ClosestMeshPoint(point, 0d)).Filter(witness => witness.FaceIndex == at)
                    .Bind(witness => witness.GetTriangle(out int a, out int b, out int c) ? Normal(source, a, b, c) : None);

            Option<Vector3d> Selected() {
                using Mesh? single = Mesh.CreateFromFilteredFaceList(mesh, MeshEdit.Mask(mesh.Faces.Count, [index]));
                return single is null ? None : Triangle(single, 0);
            }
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
