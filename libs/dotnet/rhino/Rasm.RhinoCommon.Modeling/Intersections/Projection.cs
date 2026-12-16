using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RayHit(int Target, Option<ComponentIndex> Component, Point3d Point, Option<Vector3d> Normal, double Distance);

public sealed record RayCast(IterableNE<Ray3d> Rays) {
    [Range(1, 1000)]
    public int Reflections { get; init; } = 1;

    public bool HonorTrims { get; init; } = true;

    public IO<Seq<Seq<RayHit>>> Run(Seq<GeometryBase> targets)
        => (from reflections in IO.lift(Fault.Unless(Validator.TryValidateObject(this, new(this), validationResults: null, validateAllProperties: true), RhinoReason.OutOfRange, Reflections))
            from lowered in Products.Each(targets.Map(Lowered))
            let meshes = lowered.Choose(static row => row.Geometry is Mesh mesh ? Some((row.Target, Mesh: mesh)) : None).Strict()
            let shootable = lowered.Filter(static row => row.Geometry is not Mesh).Strict()
            from single in IO.lift(Fault.Unless(Reflections is 1 || meshes.IsEmpty, RhinoReason.Unsupported, (Reflections, ObjectType.Mesh)))
            let rays = toSeq(Rays).Strict()
            from cast in Products.OnGeometry(targets, IO.lift(Fin<Seq<Seq<RayHit>>> () => meshes
                .Traverse(K<Fin, (int Target, Mesh Mesh, Seq<double> Parameters)> ((int Target, Mesh Mesh) mesh) => Conversions.Required(Intersection.MeshRays(mesh.Mesh, rays, multithreaded: true), subject: (mesh.Target, ObjectType.Mesh))
                    .Map(answered => (mesh.Target, mesh.Mesh, Parameters: toSeq(answered))))
                .As()
                .Bind(Fin<Seq<Seq<RayHit>>> (parameters) => rays.Map(static (ray, at) => (Ray: ray, At: at)).Traverse(K<Fin, Seq<RayHit>> ((Ray3d Ray, int At) row) => Traced(row.Ray, row.At, shootable, parameters)).As())))
            select cast).Bracket();

    private static IO<(int Target, GeometryBase Geometry)> Lowered(GeometryBase target, int index)
        => target switch {
            Extrusion extrusion => Products.Acquired(Products.Of<GeometryBase>(() => extrusion.ToBrep(splitKinkyFaces: false))).Map(brep => (index, brep)),
            Mesh or Brep or Surface => IO.pure((index, target)),
            _ => IO.fail<(int Target, GeometryBase Geometry)>(Fault.Of(RhinoReason.Mismatched, target.ObjectType, index)),
        };

    private Fin<Seq<RayHit>> Traced(Ray3d ray, int at, Seq<(int Target, GeometryBase Geometry)> shootable, Seq<(int Target, Mesh Mesh, Seq<double> Parameters)> meshes)
        => Reflections switch {
            1 => toSeq((meshes.Choose(mesh => mesh.Parameters.At(at).Filter(static t => t >= 0d)
                        .Map(t => (mesh.Target, Geometry: (GeometryBase)mesh.Mesh, Point: ray.PointAt(t), Face: Option<int>.None))) + Shot(ray, 1, shootable))
                    .OrderBy(candidate => candidate.Point.DistanceTo(ray.Position))
                    .Take(1))
                    .Traverse(candidate => Hit(candidate, ray.Position.DistanceTo(candidate.Point))).As(),
            _ => Path(ray, shootable),
        };

    private Fin<Seq<RayHit>> Path(Ray3d ray, Seq<(int Target, GeometryBase Geometry)> shootable) {
        Seq<(int Target, GeometryBase Geometry, Point3d Point, Option<int> Face)> path = Shot(ray, Reflections, shootable);
        Seq<double> distances = path.Map(static step => step.Point).Zip(Seq(ray.Position) + path.Map(static step => step.Point), static (point, prior) => prior.DistanceTo(point))
            .Scan(0d, static (sum, length) => sum + length).Tail.Strict();
        return path.Zip(distances, static (step, distance) => (Step: step, Distance: distance)).Traverse(static row => Hit(row.Step, row.Distance)).As();
    }

    private Seq<(int Target, GeometryBase Geometry, Point3d Point, Option<int> Face)> Shot(Ray3d ray, int reflections, Seq<(int Target, GeometryBase Geometry)> shootable)
        => shootable.IsEmpty
            ? []
            : toSeq(Intersection.RayShoot(shootable.Map(static row => row.Geometry), ray, reflections, HonorTrims))
                .Map(found => (shootable[found.GeometryIndex].Target, shootable[found.GeometryIndex].Geometry, found.Point, Face: Conversions.Present(found.BrepFaceIndex)))
                .Strict();

    private static Fin<RayHit> Hit((int Target, GeometryBase Geometry, Point3d Point, Option<int> Face) candidate, double distance)
        => Closest.Foot(candidate.Geometry, candidate.Point, None).Map(foot => new RayHit(
            candidate.Target,
            candidate.Face.Map(static face => new ComponentIndex(ComponentIndexType.BrepFace, face)) | foot.Bind(static held => held.Component),
            candidate.Point,
            foot.Bind(static held => held.Normal),
            distance));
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
                { IsIdentity: true } => Fault.Of(RhinoReason.Invalid, Along),
                var xform => xform,
            };
    }
    public sealed record PulledToFace(BrepFace Face) : Projection {
        public bool Loose { get; init; }
    }
    public sealed record PulledToMesh(Mesh Mesh) : Projection {
        public bool Loose { get; init; }
    }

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
        => Products.OnGeometry(Guides + curves.Map(static GeometryBase (curve) => curve), this switch {
            OnMeshes held => Products.Many(() => Curve.ProjectToMesh(curves, held.Meshes, held.Direction, conditions.Tolerances.Absolute, held.Loose), required: false)
                .Map(static projected => new ProjectedCurves(projected)),
            OnBreps held => Products.Many(() => (
                    Curve.ProjectToBrep(curves, held.Breps, held.Direction, conditions.Tolerances.Absolute, held.Loose, out int[] sources, out int[] targets),
                    (Sources: Conversions.Rows(sources), Targets: Conversions.Rows(targets))), required: false)
                .Bind(projected => IO.lift(Fault.Unless(projected.Out.Sources.Count == projected.Values.Count && projected.Out.Targets.Count == projected.Values.Count,
                        RhinoReason.Mismatched, (projected.Values.Count, projected.Out.Sources.Count, projected.Out.Targets.Count))
                    .Map(_ => new ProjectedCurves(projected.Values) {
                        Sources = projected.Out.Sources.Map(static source => Seq(source)).Strict(),
                        Targets = projected.Out.Targets,
                    }))),
            OnPlane { Along.IsNone: true } held => Each(curves, curve => Products.Of(() => Curve.ProjectToPlane(curve, held.Plane)).Map(static projected => Seq(projected))),
            OnPlane held => IO.lift(held.Xform).Bind(xform => Each(curves, curve => (from copy in Products.Acquired(Products.Copied(curve))
                                                                                     from moved in Products.Accepted(() => copy.Transform(xform))
                                                                                     select Seq(copy)).BracketFail())),
            PulledToFace held => Each(curves, curve => Products.Many(() => Curve.PullToBrepFace(curve, held.Face, conditions.Tolerances.Absolute, held.Loose), required: false)),
            PulledToMesh held => Each(curves, curve => Products.Of<Curve>(() => curve.PullToMesh(held.Mesh, conditions.Tolerances.Absolute, held.Loose)).Map(static pulled => Seq(pulled))),
        });

    private static IO<ProjectedCurves> Each(Seq<Curve> curves, Func<Curve, IO<Seq<Curve>>> made)
        => Products.Transfer(curves.Map(made)).Map(static rows => Shapes<Curve>.Sourced(rows, static values => new ProjectedCurves(values)));

    // --- [POINTS]

    public IO<Seq<(Point3d Point, int Source)>> Points(Conditions conditions, Seq<Point3d> points)
        => Products.OnGeometry(Guides, IO.lift(() => this switch {
            OnMeshes held => Indexed(Intersection.ProjectPointsToMeshesEx(held.Meshes, points, held.Direction, conditions.Tolerances.Absolute, out int[] sources), sources),
            OnBreps held => Indexed(Intersection.ProjectPointsToBrepsEx(held.Breps, points, held.Direction, conditions.Tolerances.Absolute, out int[] sources), sources),
            OnPlane held => held.Xform.Map(xform => points.Map((point, source) => (Point: xform * point, Source: source)).Strict()),
            PulledToFace held => Paired(points, held.Face.PullPointsToFace(points, conditions.Tolerances.Absolute)),
            PulledToMesh held => Paired(points, held.Mesh.PullPointsToMesh(points)),
        }));

    private static Fin<Seq<(Point3d Point, int Source)>> Indexed(Point3d[]? projected, int[]? sources)
        => (Conversions.Required(projected), Conversions.Required(sources)).Apply(static (found, indices) => (Found: toSeq(found), Indices: toSeq(indices))).As()
            .Bind(static held => Fault.Unless(held.Found.Count == held.Indices.Count, RhinoReason.Mismatched, (held.Found.Count, held.Indices.Count))
                .Map(_ => held.Found.Zip(held.Indices, static (point, source) => (Point: point, Source: source)).Strict()));

    private static Fin<Seq<(Point3d Point, int Source)>> Paired(Seq<Point3d> points, Point3d[]? pulled)
        => Conversions.Required(pulled).Bind(found => Fault.Unless(found.Length == points.Count, RhinoReason.Mismatched, (found.Length, points.Count))
            .Map(_ => toSeq(found).Map(static (point, source) => (Point: point, Source: source)).Strict()));
}
