using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Geometry.Meshes;
using Rasm.Materials;
using Rasm.Materials.Meshes;
using Rasm.RhinoCommon.Display.Analysis;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Units;
using Rasm.Storage.Digests;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What was measured on an object. Two numbers stand for what it was measured from, itself alone and among its neighbors. They hold what the model stores and nothing computed of it, so every machine that opens the model has the same ones")]
public sealed record MeasuredObject(
    Seq<Guid> Path, Transform Placement, Seq<ComponentIndex> Faces, Mesh Mesh, MeasuredSurface Surface, UInt128 Alone, UInt128 Among) : IDisposable {
    public Guid Owner => Path[0];

    internal Guid Identity { get; init; } = Path[0];
    internal Option<ComponentIndex> Part { get; init; }

    internal IO<PlacedObject> Current(RhinoDoc doc) => Instances.Current(doc, Owner, Part);

    [Description("What it stood among before, with the values it has now. An edit that moves none of them adds one, and any other leaves none")]
    public Seq<UInt128> Earlier { get; private init; }

    internal MeasuredObject After(MeasuredObject earlier, Func<MaterialProperty, float> error) {
        MeasuredSurface surface = Surface.After(earlier.Surface, error);
        bool stands = surface.Planes.ForAll(plane => earlier.Surface.Plane(plane.Property, plane.Radius).Exists(values => values.Digest == plane.Values.Digest));
        return this with { Surface = surface, Earlier = stands ? earlier.Among.Cons(earlier.Earlier).Distinct().Strict() : [] };
    }

    public void Dispose() => Mesh.Dispose();

    // --- [COLORS]

    [Description("Colors walls by what was measured on them, in every view of the model for as long as the scope lasts. Answers the colors with the range they were fitted to")]
    public static IO<ColorScale> Show(RhinoDoc document, Seq<MeasuredObject> walls, MaterialProperty property, ColorScale colors, int lane = 0, float radius = 0f)
        => from drawn in Colored(walls, property, colors, lane, radius)
           from shown in new ViewConduit(document) { Graphics = Atom(Seq(drawn.Graphic)) }.Enable()
           select drawn.Colors;

    public static IO<(ColorScale Colors, Graphic Graphic)> Colored(Seq<MeasuredObject> walls, MaterialProperty property, ColorScale colors, int lane = 0, float radius = 0f)
        => (from plain in IO.lift(() => walls.Map((wall, index) => wall.Surface.Lane(property, lane, radius)
                .ToFin(Fault.Of(RhinoReason.Missing, (property, lane, radius), index)).Map(values => new MeasuredTexture(values, colors))).Traverse(identity).As())
            let fitted = colors.Fitted(plain.Choose(static texture => texture.Domain).Strict())
            from graphics in walls.Zip(plain).Strict().MapM(row =>
                from mesh in Scopes.Acquired(Calls.Copied(row.First.Mesh, static copy => ignore(SurfaceMeasurement.DropUnplaced(copy))))
                from shaded in (row.Second with { Colors = fitted }).On(mesh)
                select (Graphic)new Graphic.Held(new DrawState { ModelTransform = row.First.Placement, StandsFor = row.First.Path }, [shaded]))
            select (fitted, (Graphic)new Graphic.Held(new DrawState { ZBiasMode = ZBiasMode.TowardsCamera }, graphics))).OffMainThread;
}

public sealed record SurfaceMeasurement(UnitsNet.Length Texel, SurfaceMeasures Measures) {
    private sealed record Wall(BoundedObject Body, Guid Identity, Seq<ComponentIndex> Faces, double Texel, UInt128 Alone, UInt128 Among);

    private sealed record Scene(Tolerances Tolerances, double Meters, Neighbors Neighbors, Option<double> Ground, Seq<BoundedObject> Bodies, Seq<Option<Wall>> Walls);

    private readonly record struct Standing(PlacedMesh Placed, Transform Stretch, Transform Turn);

    private sealed record Unwrapped(Wall Wall, Seq<MaterialProperty> Properties, int Index, Standing Own, AtlasMesh Atlas, MeshShape Shape);

    [Description("Texels along the longest side of an object at most. A larger one is measured in texels twice as wide, or four times, whatever is measured with it")]
    public int Most { get; init; } = 1 << 10;

    public ObjectTarget Shelter { get; init; } = ObjectTarget.All.Shaped;

    public Option<Guid> Viewport { get; init; }

    [Description("Whether Rhino's ground plane is the ground, where it is on and no other height is stated")]
    public bool GroundPlane { get; init; } = true;

    [Description("Height of the ground over the origin of the model, in place of Rhino's ground plane")]
    public Option<UnitsNet.Length> Ground { get; init; }

    [Description("Height of the ground objects are measured over, in units of the model. None where there is no ground")]
    public IO<Option<double>> Level(RhinoDoc doc)
        => Ground.Match(
            Some: height => IO.lift(() => Some(Quantities.As(height, doc.ModelUnits))),
            None: () => RenderSettingsSource.Read(doc, settings => use(() => settings.GroundPlane).Map(plane => (GroundPlane && plane.Enabled, plane.AutoAltitude) switch {
                (false, _) => Option<double>.None,
                (true, true) => Conversions.Present(doc.Objects.BoundingBox.IsValid, doc.Objects.BoundingBox.Min.Z),
                (true, false) => Some(plane.Altitude),
            }).Bracket()));

    // --- [CHANGES]

    public IO<Seq<(MeasuredObject Measured, Seq<MaterialProperty> Properties)>> Stale(RhinoDoc doc, Seq<MeasuredObject> measured)
        => measured.IsEmpty ? IO.pure(Seq<(MeasuredObject, Seq<MaterialProperty>)>())
            : from found in Found(doc, measured.Map(static held => held.Owner), measured.Map(static held => (held.Path, held.Faces)))
              select found.Walls.Zip(measured, (wall, held) => (held, wall.Map(stands => Asked(stands, Some(held))).IfNone(Measures.Properties)))
                  .Filter(static row => !row.Item2.IsEmpty).Strict();

    [Description("Disposes what an earlier measurement holds alone. An object that stayed as it was keeps its mesh in the next one")]
    public static IO<Unit> Dropped(Seq<MeasuredObject> measured, Seq<MeasuredObject> kept)
        => IO.lift(() => Calls.Disposed(measured.Filter(wall => !kept.Exists(held => ReferenceEquals(held.Mesh, wall.Mesh)))));

    private Seq<MaterialProperty> Asked(Wall wall, Option<MeasuredObject> earlier)
        => Measures.Properties.Filter(property => earlier.ForAll(held => !held.Surface.Planes.Exists(plane => plane.Property == property)
            || (SurfaceMeasures.ReadsNeighbors(property) ? held.Among != wall.Among : held.Alone != wall.Alone))).Strict();

    private IO<Scene> Found(RhinoDoc doc, Seq<Guid> owners, Seq<(Seq<Guid> Path, Seq<ComponentIndex> Faces)> asked)
        => from tolerances in Tolerances.Read(doc)
           from meters in IO.lift(() => Quantities.From(1d, doc.ModelUnits).Meters.ToDouble())
           let fall = Measures.Rain.Fall
           let neighbors = new Neighbors(Measures.Reach.Meters.ToDouble() / meters) {
               Rain = fall == Vector3.Zero ? new Vector3d(-Measures.Up.X, -Measures.Up.Y, -Measures.Up.Z) : new Vector3d(fall.X, fall.Y, fall.Z),
               Gap = Some(Measures.Gap.Meters.ToDouble() / meters), Among = Shelter, Viewport = Viewport,
           }
           from scene in neighbors.Find(tolerances, doc, new ObjectTarget.Ids(owners.Distinct().Strict()))
           from ground in Level(doc)
           let bodies = scene.Subject + scene.Around
           from ids in PlacedRecord.Ids(bodies.Map(static body => body.Object).Strict())
           from keys in IO.lift(() => bodies.Zip(ids, static (body, id) => (Body: body, body.Object.Path, Identity: id, Key: Key(body, id))).Strict()).OnMainThread
           select new Scene(tolerances, meters, neighbors, ground, bodies, asked.Map(wanted => keys.Find(row => row.Path == wanted.Path).Map(row => {
               double finest = Texel.Meters.ToDouble();
               double texel = finest * double.Exp2(double.Max(0d, double.Ceiling(double.Log2(row.Body.Bounds.Diagonal.MaximumCoordinate * meters / (finest * Most)))));
               UInt128 alone = ContentKeys.Of("MeasuredObject", hash => hash.Integer(row.Key).Integer(Measures.Digest).Number(texel)
                   .Rows(wanted.Faces, static (rows, face) => rows.Integer((int)face.ComponentIndexType).Integer(face.Index)));
               Seq<UInt128> others = toSeq(keys.Filter(other => other.Body.Counts && other.Path != row.Path && neighbors.Roles(tolerances, row.Body.Bounds, other.Body.Bounds) is not NeighborRoles.None)
                   .Map(static other => other.Key).Order()).Strict();
               return new Wall(row.Body, row.Identity, wanted.Faces, texel, alone, ContentKeys.Of("Neighbors", hash => hash.Integer(alone).Rows(ground.ToSeq(), (rows, altitude) => rows.Number(double.Round(altitude / tolerances.Absolute, MidpointRounding.ToEven))).Rows(others, static (rows, key) => rows.Integer(key))));
           })).Strict());

    private static UInt128 Key(BoundedObject body, Guid id)
        => ContentKeys.Of("BoundedObject", hash => hash.Id(id)
            .Integer(body.Object.Object.Geometry.DataCRC(0u))
            .Rows(toSeq(Range(0, 12)), (rows, entry) => rows.Number(double.Round(body.Object.Placement[entry / 4, entry % 4], 9, MidpointRounding.ToEven))));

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
                || (body.Counts && among.Exists(plan => found.Neighbors.Roles(found.Tolerances, plan.Wall.Body.Bounds, body.Bounds) is not NeighborRoles.None))).Strict()
            from meshes in PlacedMesh.Of(found.Tolerances, needed, open.Filter(static plan => !plan.Wall.Faces.IsEmpty)
                .Map(static plan => plan.Wall.Body.Object.Object.Id).Distinct().Strict())
            from fresh in needed.IsEmpty ? IO.pure(Seq<MeasuredObject>())
                : Measured(found, meshes, open.Filter(static plan => !plan.Properties.IsEmpty).Map(static plan => (plan.Wall, plan.Properties)).Strict()).OffMainThread
            from complete in IO.lift(open.Map((plan, index) => (plan.Properties.IsEmpty
                    ? plan.Earlier
                    : fresh.Find(made => made.Path == plan.Path && made.Faces == plan.Wall.Faces).Map(made => plan.Earlier.Map(held => made.After(held, Measures.Error)).IfNone(made)))
                .ToFin(Fault.Of(RhinoReason.Missing, plan.Path, index))).Traverse(identity).As())
            select complete).Bracket();

    private IO<Seq<MeasuredObject>> Measured(Scene found, Seq<PlacedMesh> meshes, Seq<(Wall Wall, Seq<MaterialProperty> Properties)> walls)
        => (from standing in IO.lift(meshes.Map(static placed => Split(placed.Body.Object.Placement).Map(split => new Standing(placed, split.Stretch, split.Turn))).Traverse(identity).As())
            let kinds = toSeq(standing.Map(static row => (row.Placed.Mesh, row.Stretch)).Distinct()).Strict()
            from shapes in Prepared(kinds.Map(kind => Body(kind.Mesh, kind.Stretch, found.Meters)) + found.Ground.Map(altitude => Floor(found, altitude)).ToSeq())
            let numbers = kinds.Map(static (kind, index) => (kind, index)).ToFrozenDictionary(static row => row.kind, static row => row.index)
            let placed = (standing.Map(row => Placement(row, row.Placed.Mesh, row.Stretch, shapes[numbers[(row.Placed.Mesh, row.Stretch)]], found.Meters))
                + found.Ground.Map(_ => new MeshPlacement(shapes[kinds.Count])).ToSeq()).Strict()
            from laid in walls.MapM(asked => Laid(found, standing, asked.Wall, asked.Properties))
            from scenes in Apart(found, laid).MapM(together => {
                Seq<(MeshPlacement Place, Option<Unwrapped> Wall)> stood = placed.Map((row, index) => (Place: row, Wall: together.Find(wall => wall.Index == index), Index: index))
                    .Filter(row => row.Wall.IsSome || row.Index >= standing.Count || standing[row.Index].Placed.Body.Counts).Map(static row => (row.Place, row.Wall)).Strict();
                return from scene in Scopes.Acquired(MeshScene.Of(stood.Map(row => row.Wall
                           .Map(wall => Placement(wall.Own, wall.Atlas.Mesh, Transform.Identity, wall.Shape, found.Meters)).IfNone(row.Place)).Strict()))
                       from drainage in Scopes.Acquired((Measures with { Properties = together.Bind(static wall => wall.Properties).Distinct().Strict() }).Drained(scene))
                       select stood.Map((row, index) => row.Wall.Map(wall => (Wall: wall with { Index = index }, Scene: scene, Drainage: drainage))).Somes().Strict();
            })
            from measured in Scopes.Transfer(scenes.Flatten().Map(row => Measured(row.Wall, row.Scene, row.Drainage)).Strict())
            select measured).Bracket();

    [Description("One scene serves every object. An object asked for twice, by other faces each time, stands in a scene of its own for each, and one that counts as no shelter stands apart from those it would shelter")]
    private static Seq<Seq<Unwrapped>> Apart(Scene found, Seq<Unwrapped> laid) {
        return laid.Fold(Seq<Seq<Unwrapped>>(), (scenes, wall) => toSeq(Range(0, scenes.Count))
            .Find(at => scenes[at].ForAll(held => held.Index != wall.Index && Spares(held, wall) && Spares(wall, held))).Match(
                Some: at => scenes.Map((held, index) => index == at ? held.Add(wall) : held).Strict(),
                None: () => scenes.Add([wall])));

        bool Spares(Unwrapped beside, Unwrapped wall)
            => beside.Wall.Body.Counts || found.Neighbors.Roles(found.Tolerances, wall.Wall.Body.Bounds, beside.Wall.Body.Bounds) is NeighborRoles.None;
    }

    private IO<Unwrapped> Laid(Scene found, Seq<Standing> standing, Wall wall, Seq<MaterialProperty> properties)
        => from own in IO.lift(standing.Map(static (row, index) => (Row: row, Index: index)).Find(row => ReferenceEquals(row.Row.Placed.Body, wall.Body))
                .ToFin(Fault.Of(RhinoReason.Missing, wall.Body.Object.Path)))
           from faces in IO.lift(wall.Faces.IsEmpty ? Fin.Succ(Option<Seq<int>>.None) : Chosen(own.Row.Placed, wall.Faces).Map(static rows => Some(rows)))
           from stretched in Scopes.Acquired(Calls.Copied(own.Row.Placed.Mesh))
           from sized in PlacedMesh.Moved(stretched, own.Row.Stretch)
           from atlas in Scopes.Acquired(new SurfaceAtlas(wall.Texel / found.Meters) {
               Faces = faces, Up = new Vector3d(Measures.Up.X, Measures.Up.Y, Measures.Up.Z), Crease = Measures.Crease.Radians.ToDouble(),
           }.Run(found.Tolerances, stretched))
           from shapes in Prepared(Seq(Body(atlas.Mesh, Transform.Identity, found.Meters)))
           select new Unwrapped(wall, properties, own.Index, own.Row, atlas, shapes[0]);

    private IO<MeasuredObject> Measured(Unwrapped laid, MeshScene scene, Option<MeshDrainage> drainage)
        => (from atlas in Scopes.Acquired(laid.Shape.Atlas(new(laid.Atlas.Texels.Width, laid.Atlas.Texels.Height)))
            from surface in (Measures with { Properties = laid.Properties }).Over(scene, laid.Index, atlas, drainage: drainage)
            from mesh in Scopes.Transfer(laid.Atlas.Mesh.DuplicateMesh, copy =>
                IO.lift(Fin<Transform> () => laid.Own.Stretch.TryGetInverse(out Transform back) ? back : Fault.Of(RhinoReason.Invalid, laid.Own.Stretch)).Bind(back => PlacedMesh.Moved(copy, back)).Map(_ => copy))
            select new MeasuredObject(laid.Wall.Body.Object.Path, laid.Wall.Body.Object.Placement, laid.Wall.Faces, mesh, surface, laid.Wall.Alone, laid.Wall.Among) {
                Identity = laid.Wall.Identity, Part = laid.Wall.Body.Object.Part,
            }).Bracket();

    private static IO<Seq<MeshShape>> Prepared(Seq<MeshBody> bodies)
        => Scopes.Acquired(MeshShape.Prepared(bodies.Strict()), static made => IO.lift(() => made.Iter(static shape => shape.Dispose())));

    private static Fin<Seq<int>> Chosen(PlacedMesh placed, Seq<ComponentIndex> faces) {
        FrozenSet<ComponentIndex> wanted = faces.ToFrozenSet();
        Seq<int> chosen = placed.Faces.Map(static (name, index) => (Name: name, Index: index)).Filter(row => row.Name.Exists(wanted.Contains)).Map(static row => row.Index).Strict();
        return Fault.Unless(!chosen.IsEmpty, RhinoReason.Missing, faces).Map(_ => chosen);
    }

    // --- [PLACES]

    [Description("A placement as the stretch that comes first and the turn that follows. Copies of one mesh that differ by the turn alone share one shape")]
    public static Fin<(Transform Stretch, Transform Turn)> Split(Transform placement)
        => placement.IsIdentity ? (Transform.Identity, Transform.Identity)
            : Fault.Unless(placement.DecomposeAffine(out Vector3d _, out Transform turn, out Transform basis, out Vector3d sizes), RhinoReason.Invalid, placement).Map(_ => {
                Transform stretch = basis * Transform.Diagonal(sizes) * basis.Transpose();
                return (Enumerable.Range(0, 9).Aggregate(Transform.Identity, (rounded, entry) => {
                    rounded[entry / 3, entry % 3] = double.Round(stretch[entry / 3, entry % 3], 9, MidpointRounding.ToEven);
                    return rounded;
                }), turn);
            });

    private static Point3d Middle(Mesh mesh) => mesh.GetBoundingBox(accurate: false).Center;

    [Description("Leaves out the faces that have no place in the maps of a mesh")]
    internal static int DropUnplaced(Mesh mesh) => mesh.Faces.DeleteFaces([.. Enumerable.Range(0, mesh.Faces.Count).Where(face => mesh.TextureCoordinates[mesh.Faces[face].A].X < 0f)]);

    [Description("A mesh as shapes are made of, in single numbers from its middle. The stretch and the meters of a model unit are in its frame")]
    public static MeshBody Body(Mesh mesh, Transform stretch, double meters) {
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
        return Level(reach) with { Origin = (around.Center.X * found.Meters, around.Center.Y * found.Meters, altitude * found.Meters) };
    }

    [Description("A square that faces up, as far as the reach on each side of its middle")]
    public static MeshBody Level(float reach)
        => new(new Vector3[] { new(-reach, -reach, 0f), new(reach, -reach, 0f), new(reach, reach, 0f), new(-reach, reach, 0f) }, new uint[] { 0u, 1u, 2u, 0u, 2u, 3u });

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
