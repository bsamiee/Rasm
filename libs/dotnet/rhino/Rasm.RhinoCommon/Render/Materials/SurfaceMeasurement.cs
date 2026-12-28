using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.Geometry.Meshes;
using Rasm.Materials;
using Rasm.Materials.Meshes;
using Rasm.Materials.Surroundings;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.Storage.Digests;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MeasuredObject(
    Seq<Guid> Path, Transform Placement, Seq<ComponentIndex> Faces, Mesh Mesh, MeasuredSurface Surface, UInt128 Alone, UInt128 Among) : IDisposable {
    public Guid Owner => Path[0];

    public void Dispose() => Mesh.Dispose();
}

[SupportedOSPlatform("macos")]
public sealed record SurfaceMeasurement(UnitsNet.Length Texel, SurfaceMeasures Measures) {
    private sealed record Wall(BoundedObject Body, Seq<ComponentIndex> Faces, double Texel, UInt128 Alone, UInt128 Among);

    private sealed record Scene(Tolerances Tolerances, double Meters, Neighbors Neighbors, Option<double> Ground, Seq<BoundedObject> Bodies, Seq<Option<Wall>> Walls);

    private readonly record struct Standing(PlacedMesh Placed, Transform Stretch, Transform Turn);

    [Description("Texels along the longest side of an object at most. A larger one is measured in texels twice as wide, or four times, whatever is measured with it")]
    public int Most { get; init; } = 1 << 10;

    public ObjectTarget Shelter { get; init; } = new Neighbors(0d).Among;

    public Option<Guid> Viewport { get; init; }

    public bool GroundPlane { get; init; } = true;

    // --- [CHANGES]

    public IO<Seq<(MeasuredObject Measured, Seq<material_property> Properties)>> Stale(RhinoDoc doc, Seq<MeasuredObject> measured)
        => measured.IsEmpty ? IO.pure(Seq<(MeasuredObject, Seq<material_property>)>())
            : from found in Found(doc, measured.Map(static held => held.Owner), measured.Map(static held => (held.Path, held.Faces)))
              select found.Walls.Zip(measured, (wall, held) => (held, wall.Map(stands => Asked(stands, Some(held))).IfNone(Measures.Properties)))
                  .Filter(static row => !row.Item2.IsEmpty).Strict();

    private Seq<material_property> Asked(Wall wall, Option<MeasuredObject> earlier)
        => Measures.Properties.Filter(property => earlier.ForAll(held => !held.Surface.Planes.Exists(plane => plane.Property == property)
            || (SurfaceMeasures.ReadsNeighbors(property) ? held.Among != wall.Among : held.Alone != wall.Alone))).Strict();

    private IO<Scene> Found(RhinoDoc doc, Seq<Guid> owners, Seq<(Seq<Guid> Path, Seq<ComponentIndex> Faces)> asked)
        => from tolerances in Tolerances.Read(doc)
           from meters in IO.lift(() => Quantities.From(1d, doc.ModelUnits).Meters.ToDouble())
           let fall = Measures.Rain.fall
           let neighbors = new Neighbors(Measures.Reach / meters) {
               Rain = fall == Vector3.Zero ? new Vector3d(-Measures.Up.X, -Measures.Up.Y, -Measures.Up.Z) : new Vector3d(fall.X, fall.Y, fall.Z),
               Gap = Some(Measures.Gap / meters), Among = Shelter, Viewport = Viewport,
           }
           from scene in neighbors.Find(tolerances, doc, new ObjectTarget.Ids(owners.Distinct().Strict()))
           from ground in RenderSettingsSource.Read(doc, settings => use(() => settings.GroundPlane).Map(plane => (GroundPlane && plane.Enabled, plane.AutoAltitude) switch {
               (false, _) => Option<double>.None,
               (true, true) => Conversions.Present(doc.Objects.BoundingBox.IsValid, doc.Objects.BoundingBox.Min.Z),
               (true, false) => Some(plane.Altitude),
           }).Bracket())
           let bodies = scene.Subject + scene.Around
           from keys in IO.lift(() => bodies.Map(static body => (Body: body, body.Object.Path, Key: Key(body))).Strict()).OnMainThread
           select new Scene(tolerances, meters, neighbors, ground, bodies, asked.Map(wanted => keys.Find(row => row.Path == wanted.Path).Map(row => {
               double finest = Texel.Meters.ToDouble();
               double texel = finest * double.Exp2(double.Max(0d, double.Ceiling(double.Log2(row.Body.Bounds.Diagonal.MaximumCoordinate * meters / (finest * Most)))));
               UInt128 alone = ContentKeys.Of(nameof(MeasuredObject), hash => hash.Integer(row.Key).Integer(Measures.Digest).Number(texel)
                   .Rows(wanted.Faces, static (rows, face) => rows.Integer((int)face.ComponentIndexType).Integer(face.Index)));
               Seq<UInt128> others = toSeq(keys.Filter(other => other.Path != row.Path && neighbors.Roles(tolerances, row.Body.Bounds, other.Body.Bounds) is not NeighborRoles.None)
                   .Map(static other => other.Key).Order()).Strict();
               return new Wall(row.Body, wanted.Faces, texel, alone, ContentKeys.Of(nameof(Neighbors), hash => hash.Integer(alone).Rows(ground.ToSeq(), static (rows, altitude) => rows.Number(altitude)).Rows(others, static (rows, key) => rows.Integer(key))));
           })).Strict());

    private static UInt128 Key(BoundedObject body)
        => ContentKeys.Of(nameof(BoundedObject), hash => body.Object.Path.Fold(hash, static (rows, id) => rows.Id(id))
            .Integer(body.Object.Object.Geometry.DataCRC(0u))
            .Rows(toSeq(Range(0, 12)), (rows, entry) => rows.Number(body.Object.Placement[entry / 4, entry % 4])));

    // --- [MEASURES]

    public IO<Seq<MeasuredObject>> Measure(RhinoDoc doc, Seq<ReachedSurface> surfaces, Seq<MeasuredObject> earlier = default)
        => (from asked in IO.lift(() => surfaces.Map(static surface => (surface.Placed.Path, surface.Faces)).Strict())
            from found in Found(doc, asked.Map(static row => row.Path[0]), asked)
            from walls in IO.lift(found.Walls.Map((wall, index) => wall.ToFin(Fault.Of(RhinoReason.Missing, asked[index].Path, index))).Traverse(identity).As())
            let plans = walls.Map((wall, index) => (Wall: wall, Path: asked[index].Path,
                Earlier: earlier.Find(held => held.Path == asked[index].Path && held.Faces == wall.Faces && held.Alone == wall.Alone))).Strict()
            let open = plans.Map(plan => (plan.Wall, plan.Path, plan.Earlier, Properties: Asked(plan.Wall, plan.Earlier))).Strict()
            let among = open.Filter(static plan => plan.Properties.Exists(SurfaceMeasures.ReadsNeighbors)).Strict()
            let needed = found.Bodies.Filter(body => open.Exists(plan => !plan.Properties.IsEmpty && ReferenceEquals(plan.Wall.Body, body))
                || among.Exists(plan => found.Neighbors.Roles(found.Tolerances, plan.Wall.Body.Bounds, body.Bounds) is not NeighborRoles.None)).Strict()
            from meshes in PlacedMesh.Of(found.Tolerances, needed)
            from fresh in needed.IsEmpty ? IO.pure(Seq<MeasuredObject>()) : IO.liftAsync(environment => Task.Run(() =>
                Measured(found, meshes, open.Filter(static plan => !plan.Properties.IsEmpty).Map(static plan => (plan.Wall, plan.Properties)).Strict())
                    .RunAsync(environment).AsTask(), environment.Token))
            from complete in IO.lift(open.Map((plan, index) => (plan.Properties.IsEmpty
                    ? plan.Earlier
                    : fresh.Find(made => made.Path == plan.Path && made.Faces == plan.Wall.Faces).Map(made => made with { Surface = Joined(made.Surface, plan.Earlier, plan.Properties) }))
                .ToFin(Fault.Of(RhinoReason.Missing, plan.Path, index))).Traverse(identity).As())
            select complete).Bracket();

    private static MeasuredSurface Joined(MeasuredSurface fresh, Option<MeasuredObject> earlier, Seq<material_property> replaced)
        => fresh with {
            Planes = earlier.Map(held => held.Surface.Planes.Filter(plane => !replaced.Exists(property => property == plane.Property))).IfNone([]) + fresh.Planes,
        };

    private IO<Seq<MeasuredObject>> Measured(Scene found, Seq<PlacedMesh> meshes, Seq<(Wall Wall, Seq<material_property> Properties)> walls)
        => (from standing in IO.lift(meshes.Map(static placed => Split(placed.Body.Object.Placement).Map(split => new Standing(placed, split.Stretch, split.Turn))).Traverse(identity).As())
            let kinds = toSeq(standing.Map(static row => (row.Placed.Mesh, row.Stretch)).Distinct()).Strict()
            from shapes in Prepared(kinds.Map(kind => Body(kind.Mesh, kind.Stretch, found.Meters)) + found.Ground.Map(altitude => Floor(found, altitude)).ToSeq())
            let numbers = kinds.Map(static (kind, index) => (kind, index)).ToFrozenDictionary(static row => row.kind, static row => row.index)
            let placed = standing.Map(row => Placement(row, row.Placed.Mesh, row.Stretch, shapes[numbers[(row.Placed.Mesh, row.Stretch)]], found.Meters)).Strict()
            let floor = found.Ground.Map(_ => new MeshPlacement(shapes[kinds.Count])).ToSeq()
            from measured in Scopes.Transfer(walls.Map(asked => Measured(found, standing, placed + floor, asked.Wall, asked.Properties)))
            select measured).Bracket();

    private IO<MeasuredObject> Measured(Scene found, Seq<Standing> standing, Seq<MeshPlacement> placed, Wall wall, Seq<material_property> properties)
        => (from own in IO.lift(standing.Map(static (row, index) => (Row: row, Index: index)).Find(row => ReferenceEquals(row.Row.Placed.Body, wall.Body))
                .ToFin(Fault.Of(RhinoReason.Missing, wall.Body.Object.Path)))
            from faces in IO.lift(wall.Faces.IsEmpty ? Fin.Succ(Option<Seq<int>>.None) : Chosen(own.Row.Placed, wall.Faces).Map(static rows => Some(rows)))
            from stretched in Scopes.Acquired(Calls.Copied(own.Row.Placed.Mesh))
            from sized in unless(own.Row.Stretch.IsIdentity, Stretched(stretched, own.Row.Stretch)).As()
            from laid in Scopes.Acquired(new SurfaceAtlas(wall.Texel / found.Meters) {
                Faces = faces, Up = new Vector3d(Measures.Up.X, Measures.Up.Y, Measures.Up.Z), Crease = Measures.Crease,
            }.Run(found.Tolerances, stretched))
            from shapes in Prepared(Seq(Body(laid.Mesh, Transform.Identity, found.Meters)))
            from scene in Scopes.Acquired(MeshScene.Of(placed.Map((row, index) =>
                index == own.Index ? Placement(own.Row, laid.Mesh, Transform.Identity, shapes[0], found.Meters) : row with { Identity = (uint)index }).Strict()))
            from atlas in Scopes.Acquired(shapes[0].Atlas(new() { slot = uint.MaxValue, width = (uint)laid.Texels.Width, height = (uint)laid.Texels.Height }))
            from surface in (Measures with { Properties = properties }).Over(scene, own.Index, atlas)
            from mesh in Scopes.Transfer(laid.Mesh.DuplicateMesh, copy => Unstretched(copy, own.Row.Stretch).Map(_ => copy))
            select new MeasuredObject(wall.Body.Object.Path, wall.Body.Object.Placement, wall.Faces, mesh, surface, wall.Alone, wall.Among)).Bracket();

    private static IO<Seq<MeshShape>> Prepared(Seq<MeshBody> bodies)
        => Scopes.Acquired(MeshShape.Prepared(bodies.Strict()), static made => IO.lift(() => made.Iter(static shape => shape.Dispose())));

    private static Fin<Seq<int>> Chosen(PlacedMesh placed, Seq<ComponentIndex> faces) {
        FrozenSet<ComponentIndex> wanted = faces.ToFrozenSet();
        Seq<int> chosen = placed.Faces.Map(static (name, index) => (Name: name, Index: index)).Filter(row => row.Name.Exists(wanted.Contains)).Map(static row => row.Index).Strict();
        return Fault.Unless(!chosen.IsEmpty, RhinoReason.Missing, faces).Map(_ => chosen);
    }

    // --- [PLACES]

    private static Fin<(Transform Stretch, Transform Turn)> Split(Transform placement)
        => placement.IsIdentity ? (Transform.Identity, Transform.Identity)
            : Fault.Unless(placement.DecomposeAffine(out Vector3d _, out Transform turn, out Transform basis, out Vector3d sizes), RhinoReason.Invalid, placement).Map(_ => {
                Transform stretch = basis * Transform.Diagonal(sizes) * basis.Transpose();
                return (Enumerable.Range(0, 9).Aggregate(Transform.Identity, (rounded, entry) => {
                    rounded[entry / 3, entry % 3] = double.Round(stretch[entry / 3, entry % 3], 9);
                    return rounded;
                }), turn);
            });

    private static IO<Unit> Stretched(Mesh mesh, Transform stretch)
        => from sized in Calls.Accepted(() => mesh.Transform(stretch))
           from turned in when(stretch.Determinant < 0d, IO.lift(() => mesh.Flip(vertexNormals: true, faceNormals: true, faceOrientation: true, ngonsBoundaryDirection: true))).As()
           select turned;

    private static IO<Unit> Unstretched(Mesh mesh, Transform stretch)
        => stretch.IsIdentity ? unitIO
            : IO.lift(Fault.Unless(stretch.TryGetInverse(out Transform inverse), RhinoReason.Invalid, stretch).Map(_ => inverse)).Bind(back => Stretched(mesh, back));

    private static Point3d Middle(Mesh mesh) => mesh.GetBoundingBox(accurate: false).Center;

    internal static MeshBody Body(Mesh mesh, Transform stretch, double meters) {
        Point3d middle = Middle(mesh);
        uint[] triangles = MemoryMarshal.Cast<int, uint>(mesh.Faces.ToIntArray(asTriangles: true)).ToArray();
        return new(mesh.Vertices.ToPoint3dArray().Select(point => new Vector3((float)(point.X - middle.X), (float)(point.Y - middle.Y), (float)(point.Z - middle.Z))).ToArray(), triangles) {
            Frame = Turned(stretch) * Matrix4x4.CreateScale((float)meters),
            Normals = mesh.Normals.Count == mesh.Vertices.Count ? new(mesh.Normals.Select(static normal => new Vector3(normal.X, normal.Y, normal.Z)).ToArray(), triangles) : default,
            Coordinates = mesh.TextureCoordinates.Count == mesh.Vertices.Count ? new(mesh.TextureCoordinates.Select(static at => new Vector2(at.X, at.Y)).ToArray(), triangles) : default,
        };
    }

    private static MeshBody Floor(Scene found, double altitude) {
        BoundingBox around = found.Bodies.Fold(BoundingBox.Empty, static (box, body) => BoundingBox.Union(box, body.Bounds));
        float reach = (float)((around.Diagonal.Length + found.Neighbors.Reach) * found.Meters);
        return new(new Vector3[] { new(-reach, -reach, 0f), new(reach, -reach, 0f), new(reach, reach, 0f), new(-reach, reach, 0f) }, new uint[] { 0u, 1u, 2u, 0u, 2u, 3u }) {
            Origin = (around.Center.X * found.Meters, around.Center.Y * found.Meters, altitude * found.Meters),
        };
    }

    private static MeshPlacement Placement(Standing standing, Mesh mesh, Transform stretch, MeshShape shape, double meters) {
        Transform placement = standing.Placed.Body.Object.Placement;
        Point3d origin = new Point3d(placement.M03, placement.M13, placement.M23) + (Vector3d)(standing.Turn * (stretch * Middle(mesh)));
        return new(shape) { Frame = Turned(standing.Turn), Origin = (origin.X * meters, origin.Y * meters, origin.Z * meters) };
    }

    private static Matrix4x4 Turned(Transform linear) => new(
        (float)linear.M00, (float)linear.M10, (float)linear.M20, 0f,
        (float)linear.M01, (float)linear.M11, (float)linear.M21, 0f,
        (float)linear.M02, (float)linear.M12, (float)linear.M22, 0f,
        0f, 0f, 0f, 1f);
}
