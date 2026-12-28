using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using Rasm.Geometry.Meshes;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Forming;
using Rasm.Materials.Interchange;
using Rasm.Materials.Layouts;
using Rasm.Materials.Maps;
using Rasm.Materials.Meshes;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("""
    What is laid with an object in the wall around it: the openings of that wall and the rings over them, each in the axes it was drawn in, which take meters into the model with z into the wall.
    An object that is a wall states its own. A stone set into one names the wall, and takes its draw, its kept units, its lots and the strokes near it
    """)]
public sealed record WallSetting(params Seq<Placed<LayoutZone>> Zones) {
    public Option<PlacedObject> Wall { get; init; }

    public Option<WallStone> Stone { get; init; }

    [Description("Number of what it stands in, as the arch of a stone. Objects of one wall with the same number share one material, their maps side by side")]
    public Option<uint> Set { get; init; }

    [Description("Faces of the object that can be seen. Omit for all. The others get no maps")]
    public Seq<ComponentIndex> Sides { get; init; }
}

[Description("A stone on the face of a wall")]
public sealed record WallStone(
    [property: Description("Its middle, its longer side, and z into the wall")] Rhino.Geometry.Plane Face,
    [property: Description("Width of its brick there with the joint, in units of the model")] double Width,
    [property: Description("The zone as its other sides take it before they are turned, where its brick is as long as the stone is deep")] Placed<LayoutZone> Side);

[Description("Forms procedural materials on the objects that wear them, from what is measured around each. An object gets a material of its own, and the design stays one for all of them. Whatever the measurement asks for, only what a finish reads is measured")]
public sealed record ObjectForming(SurfaceMeasurement Measurement) {
    private sealed record Sheet(LaidSheet On) : MaterialPlacement(TextureMappingType.MeshMappingPrimitive) {
        public override IO<Seq<TexturePlacement>> Laid(RhinoDoc doc, Option<UnitsNet.Length> repeat, int channel, Seq<(GeometryBase Shape, Transform Motion)> shapes)
            => On.Rows.MapM(row =>
                from faces in IO.lift(() => Textured(row.Object.Measured.Mesh).Filter(static face => face.ForAll(static corner => corner.Lengths is { X: >= 0d, Y: >= 0d }))
                    .Map(face => face.Map(corner => (corner.At, On.At(row.Place, corner.Lengths))).Strict()).Strict())
                from mapping in MeshMapping(new Rhino.Geometry.Plane(row.Object.Measured.Mesh.GetBoundingBox(accurate: false).Center, Vector3d.XAxis, Vector3d.YAxis), Transform.Identity, 1d, faces)
                select new TexturePlacement(channel, mapping));
    }

    [Description("An object to form, with the wall around it and what was measured on it")]
    private sealed record Subject(ReachedSurface Surface, Option<MaterialFinish> Finish, WallSetting Setting, MeasuredObject Measured) : IDisposable {
        public void Dispose() => Measured.Dispose();
    }

    [Description("What a set of objects wears: the material that holds their maps, those of them that show another, and where the maps lie")]
    private sealed record Dressing(MaterialFinish Finish, string Name, Option<FormedMaterial> Held, Seq<SurfaceTarget> Strays, FormedSurface Surface);

    [Description("Objects with the maps they are to have. Their faces lie where Surface says, and lay where Worn says")]
    private sealed record Ready(LaidSheet Laid, Dressing Worn, FormedSurface Surface, FinishMaps Maps, Seq<PixelExtent> Stages) {
        internal bool Moved => Worn.Surface.Sheet != Surface.Sheet;

        [Description("Shows the maps the objects came with, where they are these")]
        internal Option<IO<Unit>> Standing => Worn.Held.Bind(held => held.Standing(Worn.Surface, Maps, Stages[^1]).Map(bake => held.Kept(bake)));

        internal IO<MaterialBake> Baked(PixelExtent extent, float gamma) => MaterialBake.Of(Maps, Worn.Finish, extent, gamma);
    }

    [Description("What the wall around an object holds, for the finish it wears. Omit where nothing stands in a wall")]
    public Func<PlacedObject, MaterialFinish, IO<WallSetting>> Settings { get; init; } = static (_, _) => IO.pure(new WallSetting());

    [Description("Width of one texel on the object. Omit for that of the design where it repeats")]
    public Option<UnitsNet.Length> Texel { get; init; }

    [Description("Texels along the longer side of the maps of one object at most. A larger object is formed in wider texels")]
    public int Side { get; init; } = 1 << 12;

    private IO<Seq<Subject>> Measured(RhinoDoc doc, Seq<ReachedSurface> surfaces, Seq<MeasuredObject> earlier = default)
        => from stated in surfaces.MapM(row => from finish in row.Material(doc).Bind(static material => IO.lift(MaterialFinish.Of(material)))
                                               from setting in finish.Traverse(held => Settings(row.Placed, held)).As()
                                               select (Surface: row, Finish: finish, Setting: setting.IfNone(static () => new WallSetting()))).OnMainThread
           from measured in Measuring(stated.Choose(static row => row.Finish)).Measure(doc, stated.Map(static row
               => row.Surface.Faces.IsEmpty ? row.Surface with { Faces = row.Setting.Sides } : row.Surface).Strict(), earlier)
           select stated.Zip(measured, static (row, found) => new Subject(row.Surface, row.Finish, row.Setting, found)).Strict();

    [Description("Objects that share one material: those of one wall with the same number that wear the same design, measured alike. Any other is a set by itself")]
    private static Seq<Seq<Subject>> Together(Seq<Subject> subjects)
        => toSeq(subjects.Map(static (row, index) => (Row: row, Alone: row.Setting.Set.IsSome && row.Measured.Part.IsNone ? -1 : index))
            .GroupBy(static held => (held.Alone, Wall: held.Row.Setting.Wall.Map(static wall => wall.Object.Id), held.Row.Setting.Set, held.Row.Finish, held.Row.Measured.Surface.Texel), static held => held.Row))
            .Map(static alike => toSeq(alike.OrderBy(static row => row.Measured.Owner)).Strict()).Strict();

    [Description("A free object or a local piece that can wear one set of maps over its whole surface")]
    public static bool CanForm(PlacedObject piece)
        => piece.IsLocal && (piece.Within.IsEmpty || (piece.Part.IsSome && !piece.Object.HasSubobjectMaterials));

    [Description("The surfaces to form, including pieces with their own material inside each selected block")]
    public static IO<Seq<ReachedSurface>> Walls(RhinoDoc doc, MaterialTarget target)
        => target is MaterialTarget.Surfaces surfaces
            ? (from blocks in IO.lift(() => surfaces.Rows.Map(static row => row.Object).Distinct().Filter(id => doc.Objects.FindId(id) is InstanceObject).Strict())
               from pieces in new ObjectTarget.Ids(blocks).Placed(doc)
               from reached in (surfaces with { Rows = surfaces.Rows.Filter(row => !blocks.Exists(id => id == row.Object)).Strict() }).Reached(doc)
               select reached + pieces.Filter(static piece => (piece.Object.ObjectType & SurfaceTarget.Shapes) is not ObjectType.None).Map(static piece => new ReachedSurface(piece, [])).Strict()).OnMainThread
            : target.Reached(doc);

    [Description("Formable surfaces and the other members of any set that shares their maps")]
    private static IO<Seq<ReachedSurface>> Whole(RhinoDoc doc, Seq<ReachedSurface> surfaces)
        => from own in IO.lift(() => surfaces.Filter(static row => CanForm(row.Placed)).Strict()).OnMainThread
           from worn in own.ChooseM(row => row.Material(doc).Map(static material => Optional(material as FormedMaterial)))
           let shared = toSeq(worn.DistinctBy(static material => material.Id)).Choose(static held => held.Binding.Read().ToOption()
               .Filter(static surface => surface.Wearers.Count > 1).Map(surface => (held.Id, surface.Wearers))).Strict()
           from reached in shared.IsEmpty ? IO.pure(Seq<ReachedSurface>()) : new MaterialTarget.Uses(shared.Map(static row => row.Id).Strict()).Reached(doc)
           let paths = own.Map(static row => row.Placed.Path).ToFrozenSet()
           let wearers = shared.Bind(static held => held.Wearers).Map(static wearer => wearer.Object).ToFrozenSet()
           select (own + reached.Filter(row => CanForm(row.Placed) && !paths.Contains(row.Placed.Path) && wearers.Contains(row.Placed.Object.Id))).Strict();

    private SurfaceMeasurement Measuring(params Seq<MaterialFinish> finishes)
        => Measurement with { Measures = Measurement.Measures with { Properties = finishes.Bind(static finish => SurfaceMeasures.Reads(finish.Design)).Distinct().Strict() } };

    // --- [ASSIGNMENT]

    [Description("Whether a material holds maps formed for one object, which it shows in place of those of its design")]
    public static bool IsFormed(RenderMaterial material) => material is FormedMaterial;

    [Description("Gives each object a target reaches maps of its own, in one undo step, and answers once the coarse ones show. Follow forms the finer ones behind the caller, or Refine at once. A local block gets a definition of its own. Linked blocks, members with painted faces and objects without designs keep their materials. The stones of one arch answer with one material")]
    public IO<Seq<RenderMaterial>> Assign(RhinoDoc doc, MaterialTarget target) => Walls(doc, target).Bind(reached => Assign(doc, reached));

    [Description("The same for surfaces a caller holds. An edit given with its name is one undo step with the maps it leads to, as a stroke painted on a wall. Where forming fails, neither stays")]
    public IO<Seq<RenderMaterial>> Assign(RhinoDoc doc, Seq<ReachedSurface> surfaces, Option<(string Name, IO<Unit> Change)> edit = default)
        => (from whole in Whole(doc, surfaces)
            from measured in Scopes.Acquired(Measured(doc, whole))
            from gamma in MaterialBake.Decoding(Some(doc))
            let first = Together(measured).ChooseM(set => Readied(doc, set)).Bind(rows => rows.MapM(row => row.Baked(row.Stages[0], gamma).Map(bake => (Row: row, Bake: bake))))
            from placed in edit.Match(
                Some: change => Commits.Commit(doc, change.Name, change.Change >> first.Bind(rows => rows.MapM(row => Placed(doc, row.Row, row.Bake)))),
                None: () => first.Bind(rows => Commits.Commit(doc, "Guide a Material by the Building", rows.MapM(row => Placed(doc, row.Row, row.Bake)))))
            select placed.Map(static material => (RenderMaterial)material).Strict()).Bracket();

    [Description("Forms the finest maps of the objects a target reaches that have maps of their own, for a caller that does not Follow the model or waits for them")]
    public IO<Unit> Refine(RhinoDoc doc, MaterialTarget target)
        => (from reached in Walls(doc, target)
            from formed in Formed(doc, reached).Bind(rows => Whole(doc, rows))
            from measured in Scopes.Acquired(Measured(doc, formed))
            from gamma in MaterialBake.Decoding(Some(doc))
            from settled in Together(measured).IterM(set => Settled(doc, set, gamma, Atom(HashSet<(Guid Owner, UInt128 Sheet)>())))
            select settled).Bracket();

    [Description("Gives objects the shared design back, in one undo step. Answers how many had maps of their own, and how many of those materials stay as another object or a saved snapshot may show them")]
    public static IO<(int Released, int Kept)> Release(RhinoDoc doc, MaterialTarget target) {
        return (from reached in Walls(doc, target)
                from held in toSeq(reached.Filter(static row => CanForm(row.Placed)).DistinctBy(static row => (row.Placed.Path, row.Faces))).Strict().ChooseM(row => row.Material(doc).Map(worn => Optional(worn as FormedMaterial)
                    .Map(material => (row.Placed, row.Faces, Owner: row.Placed.Owner.Id, row.Placed.Part, Material: material))))
                let own = held.Map(static row => row.Material.Id).Distinct().Strict()
                from kept in held.IsEmpty ? IO.pure(0) : Commits.Commit(doc, "Share the Material Again",
                    from pieces in Instances.Separate(doc, held.Map(static row => row.Placed).Strict())
                    from freed in held.IterM(row => Restored(pieces, row.Owner, row.Part, row.Faces, row.Material))
                    from removed in Contents.Purge(doc, RenderContentKind.Material, Some(own))
                    select own.Count - removed.Count)
                select (held.Count, kept)).Bracket().OnMainThread;

        IO<Unit> Restored(Seq<PlacedObject> pieces, Guid owner, Option<ComponentIndex> part, Seq<ComponentIndex> faces, FormedMaterial material)
            => from design in material.Restored(doc)
               from piece in IO.lift(() => Conversions.Required(pieces.Find(piece => piece.Owner.Id == owner && piece.Part == part), subject: owner))
               from assigned in new MaterialTarget.Surfaces(Targets(faces, piece.Object.Id)).Assign(doc, new StoredMaterial(design))
               from cleared in material.MappingChannel.Traverse(channel => Instances.Current(doc, owner, part)
                   .Bind(current => TexturePlacement.Cleared(doc, design.Name, [current.Object], channel, unusedOnly: true))).As()
               select unit;
    }

    private static IO<Seq<ReachedSurface>> Formed(RhinoDoc doc, Seq<ReachedSurface> surfaces)
        => IO.lift(() => surfaces.Filter(static row => CanForm(row.Placed)).Strict()).Bind(rows => rows.FilterM(row => row.Material(doc).Map(static worn => worn is FormedMaterial))).OnMainThread;

    // --- [FORMING]

    [Description("What a set of objects is to have, or none where it wears no design. In a wall they take texels no finer than its own can be")]
    private IO<Option<Ready>> Readied(RhinoDoc doc, Seq<Subject> set)
        => (from rows in set.MapM(subject => from piece in subject.Measured.Current(doc)
                                             from material in new ReachedSurface(piece, subject.Surface.Faces).Material(doc)
                                             select (Owner: piece.Object, Targets: Targets(subject.Surface.Faces, subject.Measured.Identity), Material: material))
            let targets = rows.Bind(static row => row.Targets).Strict()
            let own = rows.Choose(static row => Optional(row.Material as FormedMaterial)).Find(held => held.Binding.Read().ToOption().Exists(surface => surface.Covers(targets)))
            from worn in IO.lift(() => own.Map(held => Kept(held, rows)).IfNone(() => Fresh(rows[0].Owner, rows[0].Material, targets)))
            select worn).Bracket().OnMainThread.Bind(worn => worn.Traverse(row =>
               from unpacked in row.Held.Traverse(static held => held.Prepare()).As()
               from objects in set.MapM(subject => LaidObject.Of(doc, row.Finish, subject.Measured, Measurement.Measures.Reach, Some(subject.Setting), row.Surface.Design))
               from laid in IO.lift(LaidSheet.Of(objects))
               from maps in laid.Source
               let finest = Texel.IfNone(() => row.Finish.Width / row.Finish.Texels)
               let texel = set.Choose(static subject => subject.Setting.Wall).Map(wall => Quantities.From(wall.Object.Geometry.GetBoundingBox(accurate: false).Diagonal.MaximumCoordinate / Side, doc.ModelUnits))
                   .Fold(finest, static (held, width) => width > held ? width : held)
               from stages in IO.lift(Seq(texel * 4, texel).Traverse(width => laid.Extent(Side, Some(width))).As())
               select new Ready(laid, row, row.Surface with {
                   Wearers = set.Bind(static subject => Targets(subject.Surface.Faces, subject.Measured.Identity)).Strict(),
                   Texel = laid.Texel(stages[^1]),
                   Sheet = laid.Number,
               }, maps, stages.Distinct().Strict())).As());

    private static Seq<SurfaceTarget> Targets(Seq<ComponentIndex> faces, Guid id)
        => faces.IsEmpty ? Seq(SurfaceTarget.Whole(id)) : faces.Map(face => new SurfaceTarget(id, face)).Strict();

    private static Fin<Option<Dressing>> Kept(FormedMaterial held, Seq<(RhinoObject Owner, Seq<SurfaceTarget> Targets, RenderMaterial Material)> rows)
        => from surface in held.Binding.Read()
           from finish in held.Finish
           select Some(new Dressing(finish, held.Name, Some(held), rows.Filter(row => row.Material.Id != held.Id).Bind(static row => row.Targets).Strict(), surface));

    private static Fin<Option<Dressing>> Fresh(RhinoObject owner, RenderMaterial material, Seq<SurfaceTarget> targets)
        => material switch {
            FormedMaterial copied => from surface in copied.Binding.Read()
                                     from finish in copied.Finish
                                     select Some(new Dressing(finish, copied.Name, None, [], new FormedSurface(surface.Design, targets))),
            DesignMaterial design => design.Binding.Read().Map(finish => Some(new Dressing(
                finish, Conversions.Present(owner.Attributes.Name).Map(name => $"{design.Name}, {name}").IfNone(design.Name), None, [], new FormedSurface(design.Id, targets)))),
            _ => Option<Dressing>.None,
        };

    private static IO<FormedMaterial> Placed(RhinoDoc doc, Ready row, MaterialBake bake) {
        Sheet sheet = new(row.Laid);
        return row.Worn.Held.Match(Some: held => Renewed(held).Map(_ => held), None: Dressed).Bracket().OnMainThread;

        IO<Unit> Renewed(FormedMaterial held)
            => row.Moved ? from joined in when(!row.Worn.Strays.IsEmpty, new MaterialTarget.Surfaces(row.Worn.Strays).Assign(doc, new StoredMaterial(held)).Map(static _ => unit)).As()
                           from laid in sheet.Laid(doc, None, row.Surface.Channel, [])
                           from placed in row.Laid.Rows.Zip(laid).IterM(pair => pair.First.Object.Measured.Current(doc).Bind(piece => pair.Second.Assign(piece.Object)))
                           from written in held.Write(row.Surface, row.Worn.Finish, bake)
                           select written
                : held.Kept(bake);

        IO<FormedMaterial> Dressed()
            => from found in row.Laid.Rows.MapM(part => part.Object.Measured.Current(doc))
               from pieces in found.Exists(static piece => piece.Part.IsSome) ? Instances.Separate(doc, found) : IO.pure(found)
               let owners = pieces.Map(static piece => piece.Object).Strict()
               let targets = row.Laid.Rows.Zip(owners).Bind(pair => row.Surface.Wearers.Filter(target => target.Object == pair.First.Object.Measured.Identity)
                   .Map(target => target with { Object = pair.Second.Id })).Strict()
               let channel = TexturePlacement.AvailableChannel(owners)
               from made in Contents.Pending(FormedMaterial.Create(doc, row.Surface with { Channel = channel }, row.Worn.Finish, bake, row.Worn.Name))
               from worn in new MaterialTarget.Surfaces(targets).Assign(doc, new StoredMaterial(made))
               from laid in sheet.Laid(doc, None, channel, [])
               from placed in row.Laid.Rows.Zip(laid).IterM(pair => pair.First.Object.Measured.Current(doc).Bind(piece => pair.Second.Assign(piece.Object)))
               select made;
    }

    // --- [CHANGES]

    [Description("""
        Forms again whatever an edit of the model or of a design reaches, for as long as the scope lasts, objects in view first. Only faces whose own surroundings, strokes or units changed are formed.
        A newer edit ends the work of an older one. A copy of an object gets maps of its own once. Where a person takes those back by undo, it keeps the maps it was copied with
        """)]
    public IO<Unit> Follow(RhinoDoc doc) => Follow(doc, IO.pure(this));

    [Description("The same where what counts around a building changes too, as the side the rain comes from. Each change forms again what it reaches")]
    public static IO<Unit> Follow(RhinoDoc doc, IO<ObjectForming> forming, params Seq<HostEvent<Unit>> changed)
        => from measured in Scopes.Acquired(IO.lift(static () => Ref(Seq<MeasuredObject>())), static held => held.Exchange(static _ => []).Bind(static left => SurfaceMeasurement.Dropped(left, [])))
           from offered in IO.lift(static () => Atom(HashSet<(Guid Owner, UInt128 Sheet)>()))
           from followed in (changed.Fold(DocumentEvents.ModelChanged(doc), static (held, next) => held + next)
                   + HostEvent.Of(DesignMaterial.PicturesChanged(doc)).Signal()
                   + Contents.Changes.In(doc).Choose(change => Conversions.Present(change.Kind is RenderContentKind.Material
                       && change.Content.ForAll(id => doc.RenderMaterials.Find(id) is not FormedMaterial), unit))
                   + new HostEvent<Unit>(nameof(Follow), static deliver => IO.lift(() => deliver(unit))))
               .Within(_ => forming.Bind(held => held.Renewed(doc, measured, offered)), Delivery.Latest)
           select unit;

    private IO<Unit> Renewed(RhinoDoc doc, Ref<Seq<MeasuredObject>> held, Atom<HashSet<(Guid Owner, UInt128 Sheet)>> offered)
        => from surfaces in (from materials in Contents.Rows<FormedMaterial>(doc)
                             from reached in new MaterialTarget.Uses(materials.Map(static material => material.Id).Strict()).Reached(doc)
                             from formed in Formed(doc, reached)
                             select toSeq(formed.OrderBy(row => doc.Views.ActiveView?.ActiveViewport.IsVisible(row.Placed.Object.Geometry.GetBoundingBox(accurate: false)) is true ? 0 : 1)).Strict()).Bracket().OnMainThread
           from measured in (from earlier in held.ValueIO
                             from made in Scopes.Acquired(Measured(doc, surfaces, earlier), fresh => SurfaceMeasurement.Dropped(fresh.Map(static row => row.Measured).Strict(), earlier))
                             let next = made.Map(static row => row.Measured).Strict()
                             from prior in held.Exchange(_ => next)
                             from dropped in SurfaceMeasurement.Dropped(prior, next)
                             select made).BracketFail()
           from gamma in MaterialBake.Decoding(Some(doc))
           from formed in Together(measured).IterM(set => Settled(doc, set, gamma, offered)
               | @catch(RhinoResults.NotCancelled, error => IO.lift(() => Session.Failed(error, nameof(ObjectForming)))))
           select formed;

    private IO<Unit> Settled(RhinoDoc doc, Seq<Subject> set, float gamma, Atom<HashSet<(Guid Owner, UInt128 Sheet)>> offered)
        => from ready in Readied(doc, set)
           from formed in ready.Traverse(row => {
               (Guid, UInt128) place = (row.Surface.Wearers[0].Object, row.Surface.Sheet);
               return (row.Standing, row.Moved, Known: offered.Value.Contains(place)) switch {
                   ( { IsSome: true } standing, _, _) => standing.IfNone(unitIO),
                   (_, true, true) => unitIO,
                   (_, true, false) => from first in row.Baked(row.Stages[0], gamma)
                                       from told in offered.SwapIO(places => places.TryAdd(place))
                                       from material in Commits.Commit(doc, "Follow the Building", Placed(doc, row, first)).OnMainThread
                                       from finer in row.Stages.Tail.IterM(extent => row.Baked(extent, gamma).Bind(bake => material.Kept(bake)))
                                       select finer,
                   (_, false, _) => row.Worn.Held.Traverse(material => row.Stages.IterM(extent => row.Baked(extent, gamma).Bind(bake => material.Kept(bake)))).As().Map(static _ => unit),
               };
           }).As()
           select unit;

    [Description("""
        Searches where the controls of a design act on an object formed for itself, as it lies there among what surrounds it, with the mesh whose texture coordinates place each answer.
        What a person painted or drew on the object has no part in it. Both last as long as the scope that asks
        """)]
    public IO<(InfluenceProbe Probe, Mesh Mesh)> Influence(RhinoDoc doc, ReachedSurface surface, MaterialFinish finish, int side)
        => from measured in Scopes.Acquired(Measuring(finish).Measure(doc, [surface]))
           from setting in Settings(surface.Placed, finish)
           from worn in surface.Material(doc)
           from laid in LaidObject.Of(doc, finish, measured[0], Measurement.Measures.Reach, Some(setting), DesignId(worn))
           from raster in laid.Raster(side).OffMainThread
           from probe in use(() => new InfluenceProbe(raster))
           from mesh in Scopes.Acquired(Calls.Copied(measured[0].Mesh, static copy => ignore(SurfaceMeasurement.DropUnplaced(copy))))
           from placed in Calls.Accepted(() => mesh.Transform(measured[0].Placement))
           select (probe, mesh);

    private static Guid DesignId(RenderMaterial material)
        => material is FormedMaterial formed ? formed.Binding.Read().Map(static state => state.Design).IfFail(Guid.Empty) : material.Id;

    // --- [FILES]

    [Description("""
        Properties of one object, all where none is named, in a picture no wider or higher than the side, with the mesh whose texture coordinates place them, for a file that holds both.
        A design is formed on the object with what surrounds it, and a finish given is tried in place of the one it wears. Where this machine cannot form, or the saved maps are asked for, they are those the object shows. Any other material is baked by Rhino
        """)]
    public IO<(MaterialMaps Maps, Option<MaterialShape> Shape)> Maps(
        RhinoDoc doc, SurfaceTarget target, int side, Seq<MaterialProperty> properties = default, BakeSide face = BakeSide.Front, Option<MaterialFinish> finish = default, bool saved = false) {
        return (from found in Calls.Of(() => doc.Objects.FindId(target.Object)).OnMainThread
                from worn in target.Material(doc, face)
                let own = Conversions.Present(face is BakeSide.Front, worn)
                from stated in finish.IsSome || !own.Exists(static held => held is DesignMaterial or FormedMaterial) ? IO.pure(finish) : IO.lift(() => MaterialFinish.Of(worn)).OnMainThread
                from read in stated.Filter(_ => !saved && DesignMaterial.Forming.IsSucc).Match(
                    Some: held => Formed(doc, new ReachedSurface(found, target.Face.IsSet ? [target.Face] : []), held, side, properties, DesignId(worn)),
                    None: () => own.Bind(static held => Optional(held as FormedMaterial)).Filter(static held => held.Shown.IsSome).Match(
                        Some: held => Saved(doc, found, held, properties),
                        None: () => BakedObject(found, worn)))
                select read).Bracket();

        IO<(MaterialMaps Maps, Option<MaterialShape> Shape)> BakedObject(RhinoObject found, RenderMaterial worn)
            => from maps in Pictured(doc, new TextureBake(found, new Size(side, side)) { Material = Some(worn), Side = face, AllowCancel = true }, worn, properties)
               from shape in Shape(doc, found, None)
               select (maps, shape);
    }

    private IO<(MaterialMaps Maps, Option<MaterialShape> Shape)> Formed(RhinoDoc doc, ReachedSurface surface, MaterialFinish finish, int side, Seq<MaterialProperty> properties, Guid design)
        => (from measured in Scopes.Acquired(Measuring(finish).Measure(doc, [surface]))
            from setting in Settings(surface.Placed, finish)
            from laid in LaidObject.Of(doc, finish, measured[0], Measurement.Measures.Reach, Some(setting), design)
            from source in laid.Source
            from extent in IO.lift(laid.Extent(side))
            from maps in source.Read(extent, properties).OffMainThread
            from sized in IO.lift(maps.At(measured[0].Surface.Texel * measured[0].Surface.Coverage.Extent.Width))
            select (sized, Some(MaterialShape.Mesh(Body(measured[0].Mesh, Quantities.From(1d, doc.ModelUnits).Meters.ToDouble()))))).Bracket();

    public static IO<Option<(MaterialMaps Maps, int Channel)>> Saved(RenderMaterial material, Seq<MaterialProperty> properties = default)
        => IO.lift(() => Optional(material as FormedMaterial).Bind(static held => held.Shown.Map(bake => (Material: held, Bake: bake)))).OnMainThread
            .Bind(row => row.Traverse(held =>
                from stated in IO.lift(() => from finish in held.Material.Finish from surface in held.Material.Binding.Read() select (finish.Scale, surface.Texel, surface.Channel)).OnMainThread
                from maps in held.Bake.Maps(properties)
                from laid in IO.lift(() => (maps with { Placement = new MapPlacement.Unwrapped(Pitch: Some(stated.Texel / Quantities.Exact(stated.Scale))) }).At(stated.Texel * maps.Extent.Width))
                select (laid, stated.Channel)).As());

    private static IO<(MaterialMaps Maps, Option<MaterialShape> Shape)> Saved(RhinoDoc doc, RhinoObject found, FormedMaterial material, Seq<MaterialProperty> properties)
        => from held in Saved(material, properties)
           from saved in IO.lift(held.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialBake))))
           from placed in TexturePlacement.Read(found)
           from shape in Shape(doc, found, placed.Find(row => saved.Channel == row.Channel))
           select (saved.Maps, shape);

    private static IO<MaterialMaps> Pictured(RhinoDoc doc, TextureBake bake, RenderMaterial material, Seq<MaterialProperty> properties)
        => from held in Slots(doc, material)
           from maps in MaterialSampling.Restored(held.Slots, slot => slot.Textured ? Baked(bake, slot.Role).Map(static picture => Some(picture)) : IO.pure(Option<PixelFrame>.None), held.Spans, properties)
           select maps with { Placement = new MapPlacement.Unwrapped(Some("1")) };

    [Description("A material that is no design as one even surface: every slot of Rhino at its level, a picture at its mean, and colors in linear light. What only turns the surface is left out")]
    public static IO<MaterialValues> Even(RhinoDoc doc, RenderMaterial material)
        => from held in Slots(doc, material)
           from gamma in MaterialBake.Decoding(Some(doc))
           from maps in MaterialSampling.Restored(held.Slots.Filter(static slot => slot.Role is not (TextureType.Bump or TextureType.PBR_ClearcoatBump)).Strict(),
               slot => slot.Textured ? Mean(material, slot.Role, gamma) : IO.pure(Option<PixelFrame>.None), held.Spans, [])
           select maps.Values;

    private static IO<Option<PixelFrame>> Mean(RenderMaterial material, TextureType role, float gamma) {
        const int SampleSide = 16;
        return (from texture in IO.lift(() => MaterialTexture.Slot(material, role).Bind(slot => Optional(material.FindChild(slot) as RenderTexture)))
                let power = MaterialTexture.Colored(role) && !texture.Exists(static held => held.IsHdrCapable()) ? gamma : 1f
                from evaluator in texture.Traverse(static held => use(Calls.Of(() => held.CreateEvaluator(RenderTexture.TextureEvaluatorFlags.Normal)))).As()
                from mean in IO.lift(() => evaluator.Traverse(read =>
                    PixelFrame.Row([Enumerable.Range(0, SampleSide * SampleSide).Aggregate(Vector4.Zero, (sum, at) => sum + Light(read, at, power)) / (SampleSide * SampleSide)], new PixelContent.Values())).As())
                select mean).Bracket().OnMainThread;

        static Vector4 Light(TextureEvaluator read, int at, float power) {
            Color4f color = read.GetColor(new Point3d((at % SampleSide + 0.5d) / SampleSide, (at / SampleSide + 0.5d) / SampleSide, 0d), new Vector3d(1d / SampleSide, 0d, 0d), new Vector3d(0d, 1d / SampleSide, 0d));
            return new(float.Pow(float.Max(color.R, 0f), power), float.Pow(float.Max(color.G, 0f), power), float.Pow(float.Max(color.B, 0f), power), 1f);
        }
    }

    private static IO<PixelFrame> Baked(TextureBake bake, TextureType role)
        => from file in bake.Run(role)
           from path in IO.lift(file.ToFin(Fault.Of(RhinoReason.Declined, role)))
           from picture in PictureFile.Read(path.To(), values: !MaterialTexture.Colored(role))
               .Bind(static picture => IO.lift(() => picture.Content.Encoding.IsSome ? picture.Converted(ColorEncoding.LinearSrgb) : picture)).OffMainThread
           select picture;

    private static IO<(Seq<MaterialSlot> Slots, (double Emission, double Relief, double Radius) Spans)> Slots(RhinoDoc doc, RenderMaterial material)
        => material switch {
            DesignMaterial design => from finish in IO.lift(design.Binding.Read).OnMainThread
                                     from bake in design.Baked
                                     select (bake.Lit(bake.SlotsFor(finish)), (bake.Emission, bake.Relief * finish.Scale, bake.ScatteringRadius * finish.Scale)),
            _ => (from gamma in MaterialBake.Decoding(doc)
                  from simulation in Scopes.Acquired(Calls.Of(() => material.ToMaterial(RenderTexture.TextureGeneration.Allow)))
                  from textures in Scopes.Acquired(IO.lift(() => Conversions.Rows(simulation.GetTextures())))
                  from surface in material.TypeId == ContentUuids.PhysicallyBasedMaterialType ? PhysicalMaterial.Read(material) : IO.lift(() => {
                      simulation.ToPhysicallyBased();
                      return PhysicalMaterial.Surface(simulation.PhysicallyBased, material.ModelUnits, 1d, []);
                  })
                  let slots = Stated(surface, textures.Filter(static texture => texture.Enabled).Map(static texture => texture.TextureType).ToFrozenSet())
                  select (new MaterialBake([], 0d) { Gamma = gamma }.Lit(slots), (surface.EmissionMultiplier, 0d, surface.SubsurfaceScatteringRadius.Meters.ToDouble()))).Bracket().OnMainThread,
        };

    [Description("Slots of a material that show, as one whose weight is 0 does not. A radius is stated as its span, so its level is 1")]
    private static Seq<MaterialSlot> Stated(PhysicalMaterial surface, FrozenSet<TextureType> pictured) {
        return MaterialTexture.Roles.Filter(role => pictured.Contains(role) || Shows(role)).Map(role => new MaterialSlot(role,
            surface.Level(role).Filter(_ => role is not TextureType.PBR_SubsurfaceScatteringRadius).Map<ImmutableArray<float>>(static level => [level.R, level.G, level.B]).IfNone([1f, 1f, 1f]), pictured.Contains(role))).Strict();

        bool Shows(TextureType role) => role switch {
            TextureType.PBR_BaseColor or TextureType.PBR_Metallic or TextureType.PBR_Roughness => true,
            TextureType.PBR_Alpha => surface.Alpha < 1d,
            TextureType.Opacity => surface.Opacity < 1d,
            TextureType.PBR_Emission => surface.Emission is { R: > 0f } or { G: > 0f } or { B: > 0f },
            TextureType.PBR_Sheen => surface.Sheen > 0d,
            TextureType.PBR_Clearcoat or TextureType.PBR_ClearcoatRoughness => surface.Clearcoat > 0d || pictured.Contains(TextureType.PBR_Clearcoat),
            TextureType.PBR_Subsurface or TextureType.PBR_SubsurfaceScattering or TextureType.PBR_SubsurfaceScatteringRadius => surface.Subsurface > 0d || pictured.Contains(TextureType.PBR_Subsurface),
            _ => false,
        };
    }

    // --- [MESH]

    private static IO<Option<MaterialShape>> Shape(RhinoDoc doc, RhinoObject found, Option<TexturePlacement> placed)
        => (from mapping in placed.Match(Some: static held => IO.pure(held.Mapping), None: static () => use(Calls.Of(TextureMapping.CreateSurfaceParameterMapping)))
            from meshes in Calls.Many(() => found.GetMeshes(MeshType.Render))
            from copies in meshes.MapM(mesh => Scopes.Acquired(Calls.Copied(mesh, copy => copy.SetTextureCoordinates(mapping, placed.Bind(static held => held.Local).IfNone(Transform.Identity), lazy: false, seamCheck: placed.IsSome))))
            from whole in use(static () => new Mesh())
            from joined in IO.lift(() => {
                whole.Append(copies);
                return whole.Normals.Count == whole.Vertices.Count || whole.Normals.ComputeNormals();
            })
            select Conversions.Present(joined && whole.TextureCoordinates.Count == whole.Vertices.Count && whole.Faces.Count > 0, whole)
                .Map(mesh => MaterialShape.Mesh(Body(mesh, Quantities.From(1d, doc.ModelUnits).Meters.ToDouble())))).Bracket().OnMainThread;

    [Description("The mesh as files hold it, in meters with y up, at its place in the model. Faces without a place in the maps go from it")]
    internal static MeshBody Body(Mesh mesh, double meters) {
        _ = SurfaceMeasurement.DropUnplaced(mesh);
        (Point3d middle, float scale) = (mesh.GetBoundingBox(accurate: false).Center, (float)meters);
        return SurfaceMeasurement.Body(mesh, Transform.Identity, meters) with {
            Origin = (middle.X * meters, middle.Z * meters, -middle.Y * meters),
            Frame = new Matrix4x4(scale, 0f, 0f, 0f, 0f, 0f, -scale, 0f, 0f, scale, 0f, 0f, 0f, 0f, 0f, 1f),
        };
    }
}
