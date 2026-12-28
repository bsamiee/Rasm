using System.ComponentModel;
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

public sealed record BoundedObject(PlacedObject Object, BoundingBox Bounds) {
    [Description("Whether it is one of those that can surround another. A subject that is not is measured itself and shelters nothing")]
    public bool Counts { get; init; } = true;
}

public sealed record PlacedScene(Seq<BoundedObject> Subject, Seq<BoundedObject> Around);

public sealed record Neighbors([property: Range(0d, double.MaxValue)] double Reach) {
    public Vector3d Rain { get; init; } = -Vector3d.ZAxis;

    public Option<double> Gap { get; init; }

    public Option<Guid> Viewport { get; init; }

    public ObjectTarget Among { get; init; } = ObjectTarget.All.Shaped;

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
        BoundingBox touched = subject;
        touched.Inflate(gap);
        BoundingBox swept = new(new Point3d(other.Min - near.Max), new Point3d(other.Max - near.Min));
        double Upstream(Point3d corner) => -((Vector3d)corner * Rain) / Rain.Length;
        return (BoundingBox.Intersection(near, other).IsValid ? NeighborRoles.Near : NeighborRoles.None)
            | (BoundingBox.Intersection(touched, other).IsValid ? NeighborRoles.Touching : NeighborRoles.None)
            | (Intersection.LineBox(new Line(Point3d.Origin, -Rain), swept, RhinoMath.ZeroTolerance, out _) && other.GetCorners().Max(Upstream) > subject.GetCorners().Min(Upstream) + gap
                ? NeighborRoles.Upwind : NeighborRoles.None);
    }

    private static IO<Seq<BoundedObject>> Bodies(Seq<RhinoObject> objects, Func<PlacedObject, bool> shown, Func<BoundingBox, bool> reached)
        => Instances.Placed(objects, placed => shown(placed) && Bounds(placed).Exists(reached) ? BlockEntry.Open : BlockEntry.None)
            .Map(static placed => placed.Choose(static piece => Bounds(piece).Map(box => new BoundedObject(piece, box))).Strict());

    private static Option<BoundingBox> Bounds(PlacedObject placed) {
        BoundingBox box = placed.Object switch {
            InstanceObject instance => RhinoObject.GetTightBoundingBox([instance], out BoundingBox tight) ? tight : BoundingBox.Unset,
            var item when item.IsMeshable(MeshType.Render) => item.Geometry?.GetBoundingBox(accurate: false) ?? BoundingBox.Unset,
            _ => BoundingBox.Unset,
        };
        bool valid = box.IsValid && (placed.Placement.IsIdentity || box.Transform(placed.Placement));
        return Conversions.Present(valid, box);
    }
}

public static class SurfaceParts {
    extension(Mesh mesh) {
        [Description("The vertices of each face as triangles, in drawing order, with a shared corner repeated on every triangle it belongs to")]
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
    }

    extension(SubD subd) {
        [Description("The face of the SubD that gave this patch of its unpacked Brep")]
        public Option<ComponentIndex> FaceOf(BrepFace patch) {
            uint id = patch.ProxyBrepSubDFaceId switch {
                0 when subd.ClosestPoint(patch.PointAt(patch.Domain(0).Mid, patch.Domain(1).Mid), out Point3d _, out SubDComponentParameter parameter) => parameter.ActiveFaceId,
                var known => known,
            };
            return Conversions.Present(id is not 0u, new ComponentIndex(ComponentIndexType.SubdFace, (int)id));
        }
    }
}

public sealed record PlacedMesh(BoundedObject Body, Mesh Mesh, Seq<Option<ComponentIndex>> Faces) {
    private sealed record Part(Mesh Mesh, Func<int, Option<ComponentIndex>> Name);

    public IO<Mesh> InWorld => Scopes.Transfer(Mesh.DuplicateMesh, placed => Moved(placed, Body.Object.Placement).Map(_ => placed));

    [Description("Moves a mesh. Where the motion mirrors it, as a mirrored block does, its front stays its front")]
    public static IO<Unit> Moved(Mesh mesh, Transform motion)
        => unless(motion.IsIdentity, Calls.Accepted(() => mesh.Transform(motion)) >> when(motion.Determinant < 0d, Turned(mesh)).As()).As();

    public static IO<Seq<PlacedMesh>> Of(Conditions conditions, Seq<BoundedObject> bodies, Seq<Guid> divided = default)
        => toSeq(bodies.Map(static body => body.Object.Object).DistinctBy(static item => item.RuntimeSerialNumber))
            .MapM(item => Scopes.Acquired(Parts(item, divided.Exists(id => id == item.Id)).Bind(parts => Closed(conditions.Tolerances, parts)).Bracket(), static made => IO.lift(made.Mesh.Dispose))
                .Map(made => (item.RuntimeSerialNumber, made)))
            .Map(static rows => toHashMap(rows))
            .Map(meshes => bodies.Choose(body => meshes.Find(body.Object.Object.RuntimeSerialNumber).Filter(static made => made.Mesh.Faces.Count > 0)
                .Map(made => new PlacedMesh(body, made.Mesh, made.Faces))).Strict());

    // --- [PARTS]

    private static IO<Seq<Part>> Parts(RhinoObject item, bool divided)
        => IO.lift(() => divided && item.Geometry is SubD or Extrusion ? Seq<Part>() : Rendered(item)).Bind(static parts => parts.MapM(static part => Scopes.Acquired(Calls.Copied(part.Mesh)).Map(copy => part with { Mesh = copy }))).OnMainThread
            .Bind(parts => parts.IsEmpty ? Tessellated(item, divided) : IO.pure(parts));

    private static Seq<Part> Rendered(RhinoObject item)
        => item.Geometry switch {
            Brep brep => toSeq(brep.Faces).Choose(static face => Optional(face.GetMesh(MeshType.Render)).Map(mesh => Whole(mesh, face.ComponentIndex()))).Strict(),
            { ObjectType: ObjectType.Mesh } => Conversions.Rows(item.GetMeshes(MeshType.Render)).Map(static mesh => new Part(mesh, static face => new ComponentIndex(ComponentIndexType.MeshFace, face))).Strict(),
            _ => Conversions.Rows(item.GetMeshes(MeshType.Render)).Map(static mesh => Whole(mesh, None)).Strict(),
        };

    private static IO<Seq<Part>> Tessellated(RhinoObject item, bool divided)
        => from source in (from geometry in Scopes.Acquired(Calls.Copied(item.Geometry))
                           from meshing in use(() => item.GetRenderMeshParameters())
                           select (Geometry: geometry, Meshing: meshing)).OnMainThread
           from parts in source.Geometry switch {
               SubD subd when divided => use(static () => SubDToBrepOptions.DefaultUnpacked)
                   .Bind(options => Scopes.Acquired(Calls.Of(() => subd.ToBrep(options))))
                   .Bind(brep => Patches(brep, source.Meshing, face => subd.FaceOf(face))),
               Extrusion extrusion when divided => Scopes.Acquired(Calls.Of(() => extrusion.ToBrep(splitKinkyFaces: false)))
                   .Bind(brep => Patches(brep, source.Meshing, face => extrusion.Sides.Find(side => extrusion.GetBrepFormComponentIndex(side) == face.ComponentIndex()))),
               Brep brep => Patches(brep, source.Meshing, static face => Some(face.ComponentIndex())),
               _ => MeshRequest.Tessellate(source.Geometry, MeshType.Render, Some(source.Meshing)).Map(static meshes => meshes.Map(static mesh => Whole(mesh, None)).Strict()),
           }
           select parts;

    private static IO<Seq<Part>> Patches(Brep brep, MeshingParameters meshing, Func<BrepFace, Option<ComponentIndex>> name)
        => MeshRequest.Tessellate(brep, MeshType.Render, Some(meshing)).Bind(meshes => meshes.Count == brep.Faces.Count
            ? IO.pure(meshes.Map((mesh, index) => Whole(mesh, name(brep.Faces[index]))).Strict())
            : toSeq(brep.Faces).MapM(face => MeshRequest.Tessellate(face, MeshType.Render, Some(meshing))
                .Map(parts => parts.Map(mesh => Whole(mesh, name(face))).Strict())).Map(static rows => rows.Flatten().Strict()));

    private static Part Whole(Mesh mesh, Option<ComponentIndex> component) => new(mesh, _ => component);

    // --- [SEAMS]

    private static IO<(Mesh Mesh, Seq<Option<ComponentIndex>> Faces)> Closed(Tolerances tolerances, Seq<Part> parts)
        => from raw in use(static () => new Mesh())
           from appended in IO.lift(() => raw.Append(parts.Map(static part => part.Mesh)))
           let names = parts.Bind(static part => toSeq(Range(0, part.Mesh.Faces.Count)).Map(part.Name)).Strict()
           from closed in Scopes.Transfer(raw.DuplicateMesh, mesh =>
               from split in IO.lift(mesh.Faces.ConvertQuadsToTriangles)
               from healed in unless(mesh.IsClosed, IO.lift(() => ignore(mesh.HealNakedEdges(tolerances.Absolute)))).As()
               from unified in IO.lift(() => mesh.UnifyNormals())
               from rebuilt in when(unified > 0 || mesh.Normals.Count != mesh.Vertices.Count, IO.lift(mesh.RebuildNormals)).As()
               from turned in when(mesh.SolidOrientation() < 0, Turned(mesh)).As()
               from faces in IO.lift(() => Named(raw, names, mesh))
               select (Mesh: mesh, Faces: faces))
           select closed;

    private static IO<Unit> Turned(Mesh mesh)
        => IO.lift(() => mesh.Flip(vertexNormals: true, faceNormals: true, faceOrientation: true, ngonsBoundaryDirection: true));

    private static Seq<Option<ComponentIndex>> Named(Mesh raw, Seq<Option<ComponentIndex>> names, Mesh mesh)
        => (Same: raw.Faces.Count == mesh.Faces.Count, names.Distinct().Strict()) switch {
            (true, _) => names,
            (false, [var only]) => toSeq(Range(0, mesh.Faces.Count)).Map(_ => only).Strict(),
            _ => toSeq(Range(0, mesh.Faces.Count)).Map(face => Optional(raw.ClosestMeshPoint(mesh.Faces.GetFaceCenter(face), 0d)).Bind(found => names[found.FaceIndex])).Strict(),
        };
}
