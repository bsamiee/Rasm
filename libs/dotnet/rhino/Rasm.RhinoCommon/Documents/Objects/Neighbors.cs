using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum NeighborRoles {
    None = 0,
    Near = 1 << 0,
    Upwind = 1 << 1,
    Touching = 1 << 2,
}

public sealed record BoundedObject(PlacedObject Object, BoundingBox Bounds, MeshType MeshType = MeshType.Render) {
    public bool Counts { get; init; } = true;
    internal (uint Serial, MeshType Type) MeshKey => (Object.Object.RuntimeSerialNumber, MeshType);
}

public sealed record PlacedScene(Seq<BoundedObject> Subject, Seq<BoundedObject> Around);

public sealed record Neighbors([property: Range(0d, double.MaxValue)] double Reach) {
    public Vector3d Rain { get; init; } = -Vector3d.ZAxis;
    public Option<double> Gap { get; init; }
    public Option<Guid> Viewport { get; init; }
    public ObjectTarget Among { get; init; } = ObjectTarget.All.Shaped;
    public bool Accurate { get; init; }
    public MeshType MeshType { get; init; } = MeshType.Render;

    public IO<PlacedScene> Find(Conditions conditions, RhinoDoc doc, ObjectTarget subject)
        => (from valid in IO.lift((
                Fault.Unless(Reach is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, Reach),
                Fault.Unless(Rain is { IsValid: true, IsZero: false }, RhinoReason.Invalid, Rain),
                Fault.Unless(Gap.ForAll(static gap => gap is >= 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, Gap))
                .Apply(static (_, _, _) => unit).As())
            from chosen in subject.In(doc)
            from bodies in Bodies(chosen, placed => placed.Within.IsEmpty || placed.Shows(Viewport), static _ => true)
            from present in IO.lift(Fault.Unless(!bodies.IsEmpty, RhinoReason.Missing, subject))
            let bounds = bodies.Fold(BoundingBox.Empty, static (box, body) => BoundingBox.Union(box, body.Bounds))
            let serials = chosen.Map(static item => item.RuntimeSerialNumber).ToFrozenSet()
            from others in Among.In(doc)
            from around in Bodies(others.Filter(item => !serials.Contains(item.RuntimeSerialNumber)).Strict(), placed => placed.Shows(Viewport),
                box => Roles(conditions.Tolerances, bounds, box) is not NeighborRoles.None)
            let counted = others.Map(static item => item.Id).ToFrozenSet()
            select new PlacedScene(bodies.Map(body => body with { Counts = counted.Contains(body.Object.Path[0]) && body.Object.Shows(Viewport) }).Strict(), around)).OnMainThread;

    public NeighborRoles Roles(Tolerances tolerances, BoundingBox subject, BoundingBox other) {
        double gap = Gap.IfNone(tolerances.Absolute);
        BoundingBox near = subject;
        near.Inflate(Reach);
        BoundingBox swept = new(new Point3d(other.Min - near.Max), new Point3d(other.Max - near.Min));
        double Upstream(Point3d corner) => -((Vector3d)corner * Rain) / Rain.Length;
        return (near.IsDisjoint(other) ? NeighborRoles.None : NeighborRoles.Near)
            | (subject.IsDisjoint(other, gap) ? NeighborRoles.None : NeighborRoles.Touching)
            | (Intersection.LineBox(new Line(Point3d.Origin, -Rain), swept, tolerances.Absolute, out _) && other.GetCorners().Max(Upstream) > subject.GetCorners().Min(Upstream) + gap
                ? NeighborRoles.Upwind : NeighborRoles.None);
    }

    private IO<Seq<BoundedObject>> Bodies(Seq<RhinoObject> objects, Func<PlacedObject, bool> shown, Func<BoundingBox, bool> reached)
        => Instances.Placed(objects, placed => shown(placed) && Bounds(placed).Exists(reached) ? BlockEntry.Open : BlockEntry.None)
            .Map(placed => placed.Choose(piece => Bounds(piece).Map(box => new BoundedObject(piece, box, MeshType))).Strict());

    private Option<BoundingBox> Bounds(PlacedObject placed) {
        BoundingBox box = placed.Object switch {
            InstanceObject instance => RhinoObject.GetTightBoundingBox([instance], out BoundingBox tight) ? tight : BoundingBox.Unset,
            var item when item.IsMeshable(MeshType) && item.Geometry is { } shape
                => Accurate ? shape.GetBoundingBox(placed.Placement) : shape.GetBoundingBox(accurate: false),
            _ => BoundingBox.Unset,
        };
        bool valid = box.IsValid && (placed.Placement.IsIdentity || (Accurate && placed.Object is not InstanceObject) || box.Transform(placed.Placement));
        return Conversions.Present(valid, box);
    }
}

public sealed record PlacedMesh(BoundedObject Body, Mesh Mesh, Seq<Option<ComponentIndex>> Faces) {
    private sealed record Part(Mesh Mesh, Func<int, Option<ComponentIndex>> Name);

    public IO<Mesh> InWorld => Scopes.Transfer(Mesh.DuplicateMesh, placed => Moved(placed, Body.Object.Placement).Map(_ => placed));

    public static IO<Unit> Moved(Mesh mesh, Transform motion)
        => unless(motion.IsIdentity, Calls.Accepted(() => mesh.Transform(motion)) >> when(motion.Determinant < 0d, Turned(mesh)).As()).As();

    public static IO<Seq<PlacedMesh>> Of(Conditions conditions, Seq<BoundedObject> bodies, Seq<Guid> divided = default, bool healNakedEdges = true)
        => toSeq(bodies.DistinctBy(static body => body.MeshKey))
            .MapM(body => Scopes.Acquired(Parts(body.Object.Object, body.MeshType, divided.Exists(id => id == body.Object.Object.Id))
                    .Bind(parts => Closed(conditions.Tolerances, parts, healNakedEdges)).Bracket(), static made => IO.lift(made.Mesh.Dispose))
                .Map(made => (body.MeshKey, made)))
            .Map(static rows => toHashMap(rows))
            .Map(meshes => bodies.Choose(body => meshes.Find(body.MeshKey).Filter(static made => made.Mesh.Faces.Count > 0)
                .Map(made => new PlacedMesh(body, made.Mesh, made.Faces))).Strict());

    private static IO<Unit> Turned(Mesh mesh)
        => IO.lift(() => Conversions.Flip(mesh));

    // --- [PARTS]

    private static IO<Seq<Part>> Parts(RhinoObject item, MeshType type, bool divided)
        => IO.lift(() => divided && item.Geometry is SubD or Extrusion ? Seq<Part>() : Rendered(item, type))
            .Bind(static parts => parts.MapM(static part => Scopes.Acquired(Calls.Copied(part.Mesh)).Map(copy => part with { Mesh = copy }))).OnMainThread
            .Bind(parts => parts.IsEmpty ? Tessellated(item, type, divided) : IO.pure(parts));

    private static Seq<Part> Rendered(RhinoObject item, MeshType type)
        => item.Geometry switch {
            Brep brep => toSeq(brep.Faces).Choose(face => Optional(face.GetMesh(type)).Map(mesh => Whole(mesh, face.ComponentIndex()))).Strict(),
            { ObjectType: ObjectType.Mesh } => Conversions.Rows(item.GetMeshes(type)).Map(static mesh => new Part(mesh, static face => new ComponentIndex(ComponentIndexType.MeshFace, face))).Strict(),
            _ => Conversions.Rows(item.GetMeshes(type)).Map(static mesh => Whole(mesh, None)).Strict(),
        };

    private static IO<Seq<Part>> Tessellated(RhinoObject item, MeshType type, bool divided)
        => (from geometry in Scopes.Acquired(Calls.Copied(item.Geometry))
            from meshing in use(() => type is MeshType.Analysis ? MeshingParameters.DefaultAnalysisMesh : item.GetRenderMeshParameters())
            select (Geometry: geometry, Meshing: meshing)).OnMainThread.Bind(source => source.Geometry switch {
                SubD subd when divided => use(static () => SubDToBrepOptions.DefaultUnpacked)
                    .Bind(options => Scopes.Acquired(Calls.Of(() => subd.ToBrep(options))))
                    .Bind(brep => Patches(brep, type, source.Meshing, face => subd.FaceOf(face))),
                Extrusion extrusion when divided => Scopes.Acquired(Calls.Of(() => extrusion.ToBrep(splitKinkyFaces: false)))
                    .Bind(brep => Patches(brep, type, source.Meshing, face => extrusion.SideOf(face.ComponentIndex()))),
                Brep brep => Patches(brep, type, source.Meshing, static face => Some(face.ComponentIndex())),
                _ => MeshRequest.Tessellate(source.Geometry, type, Some(source.Meshing)).Map(static meshes => meshes.Map(static mesh => Whole(mesh, None)).Strict()),
            });

    private static IO<Seq<Part>> Patches(Brep brep, MeshType type, MeshingParameters meshing, Func<BrepFace, Option<ComponentIndex>> name)
        => MeshRequest.Tessellate(brep, type, Some(meshing)).Bind(meshes => meshes.Count == brep.Faces.Count
            ? IO.pure(meshes.Map((mesh, index) => Whole(mesh, name(brep.Faces[index]))).Strict())
            : toSeq(brep.Faces).MapM(face => MeshRequest.Tessellate(face, type, Some(meshing))
                .Map(parts => parts.Map(mesh => Whole(mesh, name(face))).Strict())).Map(static rows => rows.Flatten().Strict()));

    private static Part Whole(Mesh mesh, Option<ComponentIndex> component) => new(mesh, _ => component);

    // --- [SEAMS]

    private static IO<(Mesh Mesh, Seq<Option<ComponentIndex>> Faces)> Closed(Tolerances tolerances, Seq<Part> parts, bool healNakedEdges)
        => from raw in use(static () => new Mesh())
           from appended in IO.lift(() => raw.Append(parts.Map(static part => part.Mesh)))
           let names = parts.Bind(static part => toSeq(Range(0, part.Mesh.Faces.Count)).Map(part.Name)).Strict()
           from closed in Scopes.Transfer(raw.DuplicateMesh, mesh =>
               from split in IO.lift(mesh.Faces.ConvertQuadsToTriangles)
               from healed in when(healNakedEdges && !mesh.IsClosed, IO.lift(() => ignore(mesh.HealNakedEdges(tolerances.Absolute)))).As()
               from unified in IO.lift(() => mesh.UnifyNormals())
               from rebuilt in when(unified > 0 || mesh.Normals.Count != mesh.Vertices.Count, IO.lift(mesh.RebuildNormals)).As()
               from turned in when(Conversions.SignedVolume(mesh) < 0d, Turned(mesh)).As()
               from faces in IO.lift(() => Named(raw, names, mesh))
               select (Mesh: mesh, Faces: faces))
           select closed;

    private static Seq<Option<ComponentIndex>> Named(Mesh raw, Seq<Option<ComponentIndex>> names, Mesh mesh)
        => (Same: raw.Faces.Count == mesh.Faces.Count, names.Distinct().Strict()) switch {
            (true, _) => names,
            (false, [var only]) => toSeq(Range(0, mesh.Faces.Count)).Map(_ => only).Strict(),
            _ => toSeq(Range(0, mesh.Faces.Count)).Map(face => Optional(raw.ClosestMeshPoint(mesh.Faces.GetFaceCenter(face), 0d)).Bind(found => names[found.FaceIndex])).Strict(),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SurfaceParts {
    extension(Mesh mesh) {
        public Seq<Point3d> TriangleCorners {
            get {
                Point3d[] points = mesh.Vertices.ToPoint3dArray();
                return toSeq(mesh.Faces.ToIntArray(asTriangles: true)).Map(vertex => points[vertex]).Strict();
            }
        }
    }

    extension(Extrusion extrusion) {
        public Seq<ComponentIndex> Sides => [
            .. Enumerable.Range(0, extrusion.ProfileCount).Select(static index => new ComponentIndex(ComponentIndexType.ExtrusionWallSurface, index)),
            .. Conversions.Present(extrusion.IsCappedAtBottom, new ComponentIndex(ComponentIndexType.ExtrusionCapSurface, 0)).ToSeq(),
            .. Conversions.Present(extrusion.IsCappedAtTop, new ComponentIndex(ComponentIndexType.ExtrusionCapSurface, 1)).ToSeq(),
        ];

        public Option<ComponentIndex> SideOf(ComponentIndex face) => extrusion.Sides.Find(side => extrusion.GetBrepFormComponentIndex(side) == face);
    }

    extension(SubD subd) {
        public Option<ComponentIndex> FaceOf(BrepFace patch) {
            uint id = patch.ProxyBrepSubDFaceId switch {
                0 when subd.ClosestPoint(patch.PointAt(patch.Domain(0).Mid, patch.Domain(1).Mid), out Point3d _, out SubDComponentParameter parameter) => parameter.ActiveFaceId,
                var known => known,
            };
            return Conversions.Present(id is not 0u, new ComponentIndex(ComponentIndexType.SubdFace, (int)id));
        }
    }
}
