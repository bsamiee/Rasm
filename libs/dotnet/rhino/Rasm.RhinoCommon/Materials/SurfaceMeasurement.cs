using System.Numerics;
using Rasm.Geometry.Meshes;
using Rasm.Materials;
using Rasm.RhinoCommon.Display.Analysis;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Modeling.Meshes;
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

public sealed record MeasuredObject(
    Seq<Guid> Path, Transform Placement, Seq<ComponentIndex> Faces, Mesh Mesh, MeasuredSurface Surface, UInt128 Alone, UInt128 Among) : IDisposable {
    public Guid Owner => Path[0];

    internal Option<Guid> WallIdentity { get; init; }
    internal Guid Identity => WallIdentity.IfNone(Owner);
    internal Option<ComponentIndex> Part { get; init; }

    internal IO<PlacedObject> Current(RhinoDoc doc) => Instances.Current(doc, Owner, Part);

    public Seq<UInt128> Earlier { get; private init; }

    internal MeasuredObject After(MeasuredObject earlier, Func<MaterialProperty, float> error) {
        MeasuredSurface surface = Surface.After(earlier.Surface, error);
        bool stands = surface.Planes.ForAll(plane => earlier.Surface.Plane(plane.Property, plane.Radius).Exists(values => values.Digest == plane.Values.Digest));
        return this with { Surface = surface, Earlier = stands ? earlier.Among.Cons(earlier.Earlier).Distinct().Strict() : [] };
    }

    public void Dispose() => Mesh.Dispose();

    // --- [COLORS]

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
    private static readonly uint[] s_levelTriangles = [0u, 1u, 2u, 0u, 2u, 3u];
    private sealed record Wall(BoundedObject Body, Guid Identity, Seq<ComponentIndex> Faces, double Texel, UInt128 Alone, UInt128 Among);

    private sealed record Scene(Tolerances Tolerances, double Meters, Neighbors Neighbors, Option<double> Ground, Seq<BoundedObject> Bodies, Seq<Option<Wall>> Walls);

    private readonly record struct Standing(PlacedMesh Placed, Transform Stretch, Transform Turn);

    private sealed record Unwrapped(Wall Wall, Seq<MaterialProperty> Properties, int Index, Standing Own, AtlasMesh Atlas, MeshShape Shape);

    public int Most { get; init; } = 1 << 10;

    public ObjectTarget Shelter { get; init; } = ObjectTarget.All.Shaped;

    public Option<Guid> Viewport { get; init; }

    public bool GroundPlane { get; init; } = true;

    public Option<UnitsNet.Length> Ground { get; init; }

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

    public static IO<Unit> Dropped(Seq<MeasuredObject> measured, Seq<MeasuredObject> kept)
        => IO.lift(() => Calls.Disposed(toSeq(measured.Map(static wall => wall.Mesh)
            .Except<Mesh>(kept.Map(static wall => wall.Mesh), System.Collections.Generic.ReferenceEqualityComparer.Instance))));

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
           let paths = keys.ToLookup(static row => row.Path)
           let finest = Texel.Meters.ToDouble()
           select new Scene(tolerances, meters, neighbors, ground, bodies, asked.Map(wanted => toSeq(paths[wanted.Path]).Head.Map(row => {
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
            let prior = earlier.ToLookup(static held => (held.Path, held.Faces, held.Alone))
            let open = walls.Map((wall, index) => {
                Seq<Guid> path = asked[index].Path;
                Option<MeasuredObject> held = toSeq(prior[(path, wall.Faces, wall.Alone)]).Head;
                return (Wall: wall, Path: path, Earlier: held, Properties: Asked(wall, held));
            }).Strict()
            let changes = open.Filter(static plan => !plan.Properties.IsEmpty).Map(static plan => (plan.Wall, plan.Properties)).Strict()
            let changed = changes.Map(static plan => plan.Wall.Body).ToFrozenSet<BoundedObject>(System.Collections.Generic.ReferenceEqualityComparer.Instance)
            let among = changes.Filter(static plan => plan.Properties.Exists(SurfaceMeasures.ReadsNeighbors)).Strict()
            let needed = found.Bodies.Filter(body => changed.Contains(body)
                || (body.Counts && among.Exists(plan => found.Neighbors.Roles(found.Tolerances, plan.Wall.Body.Bounds, body.Bounds) is not NeighborRoles.None))).Strict()
            from meshes in PlacedMesh.Of(found.Tolerances, needed, open.Filter(static plan => !plan.Wall.Faces.IsEmpty)
                .Map(static plan => plan.Wall.Body.Object.Object.Id).Distinct().Strict())
            from fresh in needed.IsEmpty ? IO.pure(Seq<MeasuredObject>()) : Measured(found, meshes, changes).OffMainThread
            let renewed = fresh.ToLookup(static made => (made.Path, made.Faces))
            from complete in IO.lift(open.Map((plan, index) => (plan.Properties.IsEmpty
                    ? plan.Earlier
                    : toSeq(renewed[(plan.Path, plan.Wall.Faces)]).Head.Map(made => plan.Earlier.Map(held => made.After(held, Measures.Error)).IfNone(made)))
                .ToFin(Fault.Of(RhinoReason.Missing, plan.Path, index))).Traverse(identity).As())
            select complete).Bracket();

    private IO<Seq<MeasuredObject>> Measured(Scene found, Seq<PlacedMesh> meshes, Seq<(Wall Wall, Seq<MaterialProperty> Properties)> walls)
        => (from standing in IO.lift(meshes.Map(static placed => Split(placed.Body.Object.Placement).Map(split => new Standing(placed, split.Stretch, split.Turn))).Traverse(identity).As())
            let kinds = toSeq(standing.Map(static row => (row.Placed.Mesh, row.Stretch)).Distinct()).Strict()
            from shapes in Prepared(kinds.Map(kind => Body(kind.Mesh, kind.Stretch, found.Meters)) + found.Ground.Map(altitude => Floor(found, altitude)).ToSeq())
            let numbers = kinds.Map(static (kind, index) => (kind, index)).ToFrozenDictionary(static row => row.kind, static row => row.index)
            let placed = (standing.Map(row => Placement(row, row.Placed.Mesh, row.Stretch, shapes[numbers[(row.Placed.Mesh, row.Stretch)]], found.Meters))
                + found.Ground.Map(_ => new MeshPlacement(shapes[kinds.Count])).ToSeq()).Strict()
            let bodies = standing.Map(static (row, index) => (Row: row, Index: index))
                .ToLookup<(Standing Row, int Index), BoundedObject>(static row => row.Row.Placed.Body, System.Collections.Generic.ReferenceEqualityComparer.Instance)
            from laid in walls.MapM(asked => Laid(found, toSeq(bodies[asked.Wall.Body]).Head, asked.Wall, asked.Properties))
            from scenes in Apart(found, laid).MapM(together => {
                HashMap<int, Unwrapped> indexed = toHashMap(together.Map(static wall => (wall.Index, wall)));
                Seq<(MeshPlacement Place, Option<Unwrapped> Wall)> stood = placed.Map((row, index) => (Place: row, Wall: indexed.Find(index), Index: index))
                    .Filter(row => row.Wall.IsSome || row.Index >= standing.Count || standing[row.Index].Placed.Body.Counts).Map(static row => (row.Place, row.Wall)).Strict();
                return from scene in Scopes.Acquired(MeshScene.Of(stood.Map(row => row.Wall
                           .Map(wall => Placement(wall.Own, wall.Atlas.Mesh, Transform.Identity, wall.Shape, found.Meters)).IfNone(row.Place)).Strict()))
                       from drainage in Scopes.Acquired((Measures with { Properties = together.Bind(static wall => wall.Properties).Distinct().Strict() }).Drained(scene))
                       select stood.Map((row, index) => row.Wall.Map(wall => (Wall: wall with { Index = index }, Scene: scene, Drainage: drainage))).Somes().Strict();
            })
            from measured in Scopes.Transfer(scenes.Flatten().Map(row => Measured(row.Wall, row.Scene, row.Drainage)).Strict())
            select measured).Bracket();

    private static Seq<Seq<Unwrapped>> Apart(Scene found, Seq<Unwrapped> laid) {
        return laid.Fold(Seq<Seq<Unwrapped>>(), (scenes, wall) => toSeq(Range(0, scenes.Count))
            .Find(at => scenes[at].ForAll(held => held.Index != wall.Index && Spares(held, wall) && Spares(wall, held))).Match(
                Some: at => scenes.Map((held, index) => index == at ? held.Add(wall) : held).Strict(),
                None: () => scenes.Add([wall])));

        bool Spares(Unwrapped beside, Unwrapped wall)
            => beside.Wall.Body.Counts || found.Neighbors.Roles(found.Tolerances, wall.Wall.Body.Bounds, beside.Wall.Body.Bounds) is NeighborRoles.None;
    }

    private IO<Unwrapped> Laid(Scene found, Option<(Standing Row, int Index)> placement, Wall wall, Seq<MaterialProperty> properties)
        => from own in IO.lift(placement.ToFin(Fault.Of(RhinoReason.Missing, wall.Body.Object.Path)))
           from faces in IO.lift(wall.Faces.IsEmpty ? Option<Seq<int>>.None : Chosen(own.Row.Placed, wall.Faces).Map(static rows => Some(rows)))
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
                WallIdentity = Some(laid.Wall.Identity), Part = laid.Wall.Body.Object.Part,
            }).Bracket();

    private static IO<Seq<MeshShape>> Prepared(Seq<MeshBody> bodies)
        => Scopes.Acquired(MeshShape.Prepared(bodies.Strict()));

    private static Fin<Seq<int>> Chosen(PlacedMesh placed, Seq<ComponentIndex> faces) {
        FrozenSet<ComponentIndex> wanted = faces.ToFrozenSet();
        Seq<int> chosen = placed.Faces.Map(static (name, index) => (Name: name, Index: index)).Filter(row => row.Name.Exists(wanted.Contains)).Map(static row => row.Index).Strict();
        return Fault.Unless(!chosen.IsEmpty, RhinoReason.Missing, faces).Map(_ => chosen);
    }

    // --- [PLACES]

    public static Fin<(Transform Stretch, Transform Turn)> Split(Transform placement)
        => placement.IsIdentity ? (Transform.Identity, Transform.Identity)
            : Fault.Unless(placement.DecomposeAffine(out Vector3d _, out Transform turn, out Transform basis, out Vector3d sizes), RhinoReason.Invalid, placement).Map(_ => {
                Transform stretch = basis * Transform.Diagonal(sizes) * basis.Transpose();
                return (Enumerable.Range(0, 9).Aggregate(Transform.Identity, (rounded, entry) => {
                    rounded[entry / 3, entry % 3] = double.Round(stretch[entry / 3, entry % 3], 9, MidpointRounding.ToEven);
                    return rounded;
                }), turn);
            });

    internal static int DropUnplaced(Mesh mesh) => mesh.Faces.DeleteFaces([.. Enumerable.Range(0, mesh.Faces.Count).Where(face => mesh.TextureCoordinates[mesh.Faces[face].A].X < 0f)]);

    public static MeshBody Body(Mesh mesh, Transform stretch, double meters) {
        MeshBody body = MeshField.Body(mesh);
        return body with {
            Frame = Turned(stretch) * Matrix4x4.CreateScale((float)meters),
            Normals = mesh.Normals.Count == mesh.Vertices.Count ? new(mesh.Normals.Select(static normal => new Vector3(normal.X, normal.Y, normal.Z)).ToArray(), body.Triangles) : default,
            Coordinates = mesh.TextureCoordinates.Count == mesh.Vertices.Count ? new(mesh.TextureCoordinates.Select(static at => new Vector2(at.X, at.Y)).ToArray(), body.Triangles) : default,
        };
    }

    private static MeshBody Floor(Scene found, double altitude) {
        BoundingBox around = found.Bodies.Fold(BoundingBox.Empty, static (box, body) => BoundingBox.Union(box, body.Bounds));
        float reach = (float)((around.Diagonal.Length + found.Neighbors.Reach) * found.Meters);
        return Level(reach) with { Origin = (around.Center.X * found.Meters, around.Center.Y * found.Meters, altitude * found.Meters) };
    }

    public static MeshBody Level(float reach)
        => new(new Vector3[] { new(-reach, -reach, 0f), new(reach, -reach, 0f), new(reach, reach, 0f), new(-reach, reach, 0f) }, s_levelTriangles);

    private static MeshPlacement Placement(Standing standing, Mesh mesh, Transform stretch, MeshShape shape, double meters) {
        Transform placement = standing.Placed.Body.Object.Placement;
        Point3d origin = new Point3d(placement.M03, placement.M13, placement.M23) + (Vector3d)(standing.Turn * (stretch * mesh.GetBoundingBox(accurate: false).Center));
        return new(shape) { Frame = Turned(standing.Turn), Origin = (origin.X * meters, origin.Y * meters, origin.Z * meters) };
    }

    private static Matrix4x4 Turned(Transform linear) => new(
        (float)linear.M00, (float)linear.M10, (float)linear.M20, 0f,
        (float)linear.M01, (float)linear.M11, (float)linear.M21, 0f,
        (float)linear.M02, (float)linear.M12, (float)linear.M22, 0f,
        0f, 0f, 0f, 1f);
}
