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
using Rasm.Materials.Maps;
using Rasm.Materials.Meshes;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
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

[Description("Forms procedural materials on the objects that wear them, from what is measured around each. An object gets a material of its own, and the design stays one for all of them. Whatever the measurement asks for, only what a finish reads is measured")]
public sealed record ObjectForming(SurfaceMeasurement Measurement) {
    private sealed record Sheet(MeasuredObject Measured) : MaterialPlacement(TextureMappingType.MeshMappingPrimitive) {
        public override IO<Seq<TexturePlacement>> Laid(RhinoDoc doc, Option<UnitsNet.Length> repeat, int channel, Seq<(GeometryBase Shape, Transform Motion)> shapes)
            => from faces in IO.lift(() => Textured(Measured.Mesh).Filter(static face => face.ForAll(static corner => corner.Lengths is { X: >= 0d, Y: >= 0d })).Strict())
               from mapping in MeshMapping(new Plane(Measured.Mesh.GetBoundingBox(accurate: false).Center, Vector3d.XAxis, Vector3d.YAxis), Transform.Identity, 1d, faces)
               select Seq(new TexturePlacement(channel, mapping));
    }

    [Description("A wall with the maps it is to have. Its faces lie where Surface says, and lay where Before says")]
    private sealed record Ready(
        MeasuredObject Measured, MaterialFinish Finish, string Name, Option<FormedMaterial> Held, FormedSurface Before, FormedSurface Surface, FinishMaps Maps, Seq<PixelExtent> Stages) {
        internal bool Moved => Before.Sheet != Surface.Sheet;

        [Description("Shows the maps the object came with, where they are these")]
        internal Option<IO<Unit>> Standing => Held.Bind(held => held.Standing(Before, Maps, Stages[^1]).Map(bake => held.Kept(bake)));

        internal IO<MaterialBake> Baked(PixelExtent extent, float gamma) => MaterialBake.Of(Maps, Finish, extent, gamma);
    }

    [Description("Width of one texel on the object. Omit for that of the design where it repeats")]
    public Option<UnitsNet.Length> Texel { get; init; }

    [Description("Texels along the longer side of the maps of one object at most. A larger object is formed in wider texels")]
    public int Side { get; init; } = 1 << 12;

    private IO<Seq<MeasuredObject>> Measured(RhinoDoc doc, Seq<ReachedSurface> surfaces, Seq<MeasuredObject> earlier = default)
        => from finishes in surfaces.MapM(row => row.Material(doc).Bind(static material => IO.lift(MaterialFinish.Of(material)))).OnMainThread
           from measured in Measuring(finishes.Somes()).Measure(doc, surfaces, earlier)
           select measured;

    private SurfaceMeasurement Measuring(params Seq<MaterialFinish> finishes)
        => Measurement with { Measures = Measurement.Measures with { Properties = finishes.Bind(static finish => SurfaceMeasures.Reads(finish.Design)).Distinct().Strict() } };

    // --- [ASSIGNMENT]

    [Description("Whether a material holds maps formed for one object, which it shows in place of those of its design")]
    public static bool IsFormed(RenderMaterial material) => material is FormedMaterial;

    [Description("Gives each object a target reaches maps of its own, in one undo step, and answers once the coarse ones show. Follow forms the finer ones behind the caller, or Refine at once. An object without a procedural material and a piece of a block keep what they have, and are missing from the answer")]
    public IO<Seq<RenderMaterial>> Assign(RhinoDoc doc, MaterialTarget target) => target.Reached(doc).Bind(reached => Assign(doc, reached));

    [Description("The same for surfaces a caller holds. An edit given with its name is one undo step with the maps it leads to, as a stroke painted on a wall. Where forming fails, neither stays")]
    public IO<Seq<RenderMaterial>> Assign(RhinoDoc doc, Seq<ReachedSurface> surfaces, Option<(string Name, IO<Unit> Change)> edit = default)
        => (from measured in Scopes.Acquired(Measured(doc, surfaces.Filter(static row => row.Placed.Within.IsEmpty).Strict()))
            from gamma in MaterialBake.Decoding(Some(doc))
            let first = measured.ChooseM(wall => Readied(doc, wall)).Bind(rows => rows.MapM(row => row.Baked(row.Stages[0], gamma).Map(bake => (Row: row, Bake: bake))))
            from placed in edit.Match(
                Some: change => Commits.Commit(doc, change.Name, change.Change >> first.Bind(rows => rows.MapM(row => Placed(doc, row.Row, row.Bake)))),
                None: () => first.Bind(rows => Commits.Commit(doc, "Guide a Material by the Building", rows.MapM(row => Placed(doc, row.Row, row.Bake)))))
            select placed.Map(static material => (RenderMaterial)material).Strict()).Bracket();

    [Description("Forms the finest maps of the objects a target reaches that have maps of their own, for a caller that does not Follow the model or waits for them")]
    public IO<Unit> Refine(RhinoDoc doc, MaterialTarget target)
        => (from reached in target.Reached(doc)
            from formed in Formed(doc, reached)
            from measured in Scopes.Acquired(Measured(doc, formed))
            from gamma in MaterialBake.Decoding(Some(doc))
            from settled in measured.IterM(wall => Settled(doc, wall, gamma, Atom(HashSet<(Guid Owner, UInt128 Sheet)>())))
            select settled).Bracket();

    [Description("Gives objects the shared design back, in one undo step. Answers how many had maps of their own, and how many of those materials stay as another object or a saved snapshot may show them")]
    public static IO<(int Released, int Kept)> Release(RhinoDoc doc, MaterialTarget target)
        => (from reached in target.Reached(doc)
            from held in reached.Filter(static row => row.Placed.Within.IsEmpty).Strict().ChooseM(row => row.Material(doc).Map(worn => Optional(worn as FormedMaterial).Map(material => (Row: row, Material: material))))
            let own = held.Map(static row => row.Material.Id).Distinct().Strict()
            from kept in held.IsEmpty ? IO.pure(0) : Commits.Commit(doc, "Share the Material Again",
                from freed in held.IterM(row =>
                    from design in row.Material.Restored(doc)
                    from owner in Calls.Of(() => doc.Objects.FindId(row.Row.Placed.Object.Id))
                    from cleared in row.Material.MappingChannel.Traverse(channel => TexturePlacement.Cleared(doc, design.Name, [owner], channel)).As()
                    from assigned in Target(owner.Id, row.Row.Faces).Assign(doc, new StoredMaterial(design))
                    select unit)
                from removed in Contents.Purge(doc, RenderContentKind.Material, Some(own))
                select own.Count - removed.Count)
            select (held.Count, kept)).Bracket().OnMainThread;

    private static MaterialTarget Target(Guid owner, Seq<ComponentIndex> faces)
        => new MaterialTarget.Surfaces(faces.IsEmpty ? Seq(SurfaceTarget.Whole(owner)) : faces.Map(face => new SurfaceTarget(owner, face)).Strict());

    private static IO<Seq<ReachedSurface>> Formed(RhinoDoc doc, Seq<ReachedSurface> surfaces)
        => surfaces.Filter(static row => row.Placed.Within.IsEmpty).Strict().FilterM(row => row.Material(doc).Map(static worn => worn is FormedMaterial));

    // --- [FORMING]

    [Description("What a measured object is to have, or none where it wears no design")]
    private IO<Option<Ready>> Readied(RhinoDoc doc, MeasuredObject measured)
        => from worn in Worn(doc, measured)
           from ready in worn.Traverse(row =>
               from unpacked in row.Held.Traverse(static held => held.Prepare()).As()
               from laid in LaidObject.Of(doc, row.Finish, measured, Measurement.Measures.Reach)
               from maps in laid.Source
               let texel = Texel.IfNone(() => row.Finish.Width / row.Finish.Texels)
               from stages in IO.lift(Seq(texel * 4, texel).Traverse(width => laid.Extent(Side, Some(width))).As())
               select new Ready(measured, row.Finish, row.Name, row.Held, row.Surface, row.Surface with {
                   Texel = measured.Surface.Texel * measured.Surface.Coverage.Extent.Width / stages[^1].Width,
                   Sheet = laid.Sheet,
               }, maps, stages.Distinct().Strict())).As()
           select ready;

    private static IO<Option<(MaterialFinish Finish, string Name, Option<FormedMaterial> Held, FormedSurface Surface)>> Worn(RhinoDoc doc, MeasuredObject measured)
        => (from owner in Calls.Of(() => doc.Objects.FindId(measured.Owner))
            let wall = new ReachedSurface(owner, measured.Faces)
            from material in wall.Material(doc)
            let fresh = new FormedSurface(Guid.Empty, measured.Owner, measured.Faces)
            from worn in IO.lift(Fin<Option<(MaterialFinish, string, Option<FormedMaterial>, FormedSurface)>> () => material switch {
                FormedMaterial held => from surface in held.Binding.Read()
                                       from finish in held.Finish
                                       let own = surface.Covers(wall)
                                       select Some((finish, held.Name, Conversions.Present(own, held), own ? surface : fresh with { Design = surface.Design })),
                DesignMaterial design => design.Binding.Read().Map(finish => Some((finish, Conversions.Present(owner.Attributes.Name).Map(name => $"{design.Name}, {name}").IfNone(design.Name),
                    Option<FormedMaterial>.None, fresh with { Design = design.Id }))),
                _ => Option<(MaterialFinish, string, Option<FormedMaterial>, FormedSurface)>.None,
            })
            select worn).Bracket().OnMainThread;

    private static IO<FormedMaterial> Placed(RhinoDoc doc, Ready row, MaterialBake bake) {
        Sheet sheet = new(row.Measured);
        return (from owner in Calls.Of(() => doc.Objects.FindId(row.Surface.Owner))
                from material in row.Held.Match(Some: held => Renewed(owner, held).Map(_ => held), None: () => Dressed(owner, TexturePlacement.AvailableChannel(owner)))
                select material).Bracket().OnMainThread;

        IO<Unit> Renewed(RhinoObject owner, FormedMaterial held)
            => row.Moved ? from laid in sheet.Laid(doc, None, row.Surface.Channel, [(owner.Geometry, Transform.Identity)])
                           from placed in laid.IterM(placement => placement.Assign(owner))
                           from written in held.Write(row.Surface, row.Finish, bake)
                           select written
                : held.Kept(bake);

        IO<FormedMaterial> Dressed(RhinoObject owner, int channel)
            => from made in Contents.Pending(FormedMaterial.Create(doc, row.Surface with { Channel = channel }, row.Finish, bake, row.Name))
               from worn in Target(owner.Id, row.Surface.Faces).Assign(doc, new StoredMaterial(made), Some<MaterialPlacement>(sheet with { Channel = Some(channel) }))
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
                   + Contents.Changes.In(doc).Choose(change => Conversions.Present(change.Kind is RenderContentKind.Material
                       && change.Content.ForAll(id => doc.RenderMaterials.Find(id) is not FormedMaterial), unit))
                   + new HostEvent<Unit>(nameof(Follow), static deliver => IO.lift(() => deliver(unit))))
               .Within(_ => forming.Bind(held => held.Renewed(doc, measured, offered)), Delivery.Latest)
           select unit;

    private IO<Unit> Renewed(RhinoDoc doc, Ref<Seq<MeasuredObject>> held, Atom<HashSet<(Guid Owner, UInt128 Sheet)>> offered)
        => from surfaces in Wearers(doc)
           from measured in (from earlier in held.ValueIO
                             from made in Scopes.Acquired(Measured(doc, surfaces, earlier), fresh => SurfaceMeasurement.Dropped(fresh, earlier))
                             from prior in held.Exchange(_ => made)
                             from dropped in SurfaceMeasurement.Dropped(prior, made)
                             select made).BracketFail()
           from gamma in MaterialBake.Decoding(Some(doc))
           from formed in measured.IterM(wall => Settled(doc, wall, gamma, offered)
               | @catch(static error => !error.IsCancellation, error => IO.lift(() => Session.Failed(error, nameof(ObjectForming)))))
           select formed;

    private static IO<Seq<ReachedSurface>> Wearers(RhinoDoc doc)
        => (from materials in Contents.Rows<FormedMaterial>(doc)
            from reached in new MaterialTarget.Uses(materials.Map(static material => material.Id).Strict()).Reached(doc)
            from formed in Formed(doc, reached)
            select toSeq(formed.OrderBy(row => doc.Views.ActiveView?.ActiveViewport.IsVisible(row.Placed.Object.Geometry.GetBoundingBox(accurate: false)) is true ? 0 : 1)).Strict()).Bracket().OnMainThread;

    private IO<Unit> Settled(RhinoDoc doc, MeasuredObject wall, float gamma, Atom<HashSet<(Guid Owner, UInt128 Sheet)>> offered)
        => from ready in Readied(doc, wall)
           from formed in ready.Traverse(row => {
               (Guid, UInt128) place = (row.Surface.Owner, row.Surface.Sheet);
               return (row.Standing, row.Moved, Known: offered.Value.Contains(place)) switch {
                   ( { IsSome: true } standing, _, _) => standing.IfNone(unitIO),
                   (_, true, true) => unitIO,
                   (_, true, false) => from first in row.Baked(row.Stages[0], gamma)
                                       from told in offered.SwapIO(places => places.TryAdd(place))
                                       from material in Commits.Commit(doc, "Follow the Building", Placed(doc, row, first)).OnMainThread
                                       from finer in row.Stages.Tail.IterM(extent => row.Baked(extent, gamma).Bind(bake => material.Kept(bake)))
                                       select finer,
                   (_, false, _) => row.Held.Traverse(material => row.Stages.IterM(extent => row.Baked(extent, gamma).Bind(bake => material.Kept(bake)))).As().Map(static _ => unit),
               };
           }).As()
           select unit;

    [Description("""
        Searches where the controls of a design act on an object formed for itself, as it lies there among what surrounds it, with the mesh whose texture coordinates place each answer.
        What a person painted or drew on the object has no part in it. Both last as long as the scope that asks
        """)]
    public IO<(InfluenceProbe Probe, Mesh Mesh)> Influence(RhinoDoc doc, ReachedSurface surface, MaterialFinish finish, int side)
        => from measured in Scopes.Acquired(Measuring(finish).Measure(doc, [surface]))
           from laid in LaidObject.Of(doc, finish, measured[0], Measurement.Measures.Reach)
           from raster in laid.Raster(side).OffMainThread
           from probe in use(() => new InfluenceProbe(raster))
           from mesh in Scopes.Acquired(Calls.Copied(measured[0].Mesh, static copy => ignore(SurfaceMeasurement.DropUnplaced(copy))))
           from placed in Calls.Accepted(() => mesh.Transform(measured[0].Placement))
           select (probe, mesh);

    // --- [FILES]

    [Description("""
        Properties of one object, all where none is named, in a picture no wider or higher than the side, with the mesh whose texture coordinates place them, for a file that holds both.
        A design is formed on the object with what surrounds it, and a finish given is tried in place of the one it wears. Where this machine cannot form, or the saved maps are asked for, they are those the object shows. Any other material is baked by Rhino
        """)]
    public IO<(MaterialMaps Maps, Option<MaterialShape> Shape)> Maps(
        RhinoDoc doc, SurfaceTarget target, int side, Seq<MaterialProperty> properties = default, BakeSide face = BakeSide.Front, Option<MaterialFinish> finish = default, bool saved = false)
        => (from found in Calls.Of(() => doc.Objects.FindId(target.Object)).OnMainThread
            from worn in target.Material(doc, face)
            let own = Conversions.Present(face is BakeSide.Front, worn)
            from stated in finish.IsSome || !own.Exists(static held => held is DesignMaterial or FormedMaterial) ? IO.pure(finish) : IO.lift(() => MaterialFinish.Of(worn)).OnMainThread
            from read in stated.Filter(_ => !saved && DesignMaterial.Forming.IsSucc).Match(
                Some: held => Formed(doc, new ReachedSurface(found, target.Face.IsSet ? [target.Face] : []), held, side, properties),
                None: () => own.Bind(static held => Optional(held as FormedMaterial)).Filter(static held => held.Shown.IsSome).Match(
                    Some: held => Saved(doc, found, held, properties),
                    None: () => from maps in Pictured(doc, new TextureBake(found, new Size(side, side)) { Material = Some(worn), Side = face, AllowCancel = true }, worn, properties)
                                from shape in Shape(doc, found, None)
                                select (maps, shape)))
            select read).Bracket();

    private IO<(MaterialMaps Maps, Option<MaterialShape> Shape)> Formed(RhinoDoc doc, ReachedSurface surface, MaterialFinish finish, int side, Seq<MaterialProperty> properties)
        => (from measured in Scopes.Acquired(Measuring(finish).Measure(doc, [surface]))
            from laid in LaidObject.Of(doc, finish, measured[0], Measurement.Measures.Reach)
            from source in laid.Source
            from extent in IO.lift(laid.Extent(side))
            from maps in source.Read(extent, properties).OffMainThread
            from sized in IO.lift(maps.At(measured[0].Surface.Texel * measured[0].Surface.Coverage.Extent.Width))
            select (sized, Some(MaterialShape.Mesh(Body(measured[0].Mesh, Quantities.From(1d, doc.ModelUnits).Meters.ToDouble()))))).Bracket();

    private static IO<(MaterialMaps Maps, Option<MaterialShape> Shape)> Saved(RhinoDoc doc, RhinoObject found, FormedMaterial material, Seq<MaterialProperty> properties)
        => from bake in IO.lift(() => material.Shown.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialBake)))).OnMainThread
           from stated in IO.lift(() => from finish in material.Finish from surface in material.Binding.Read() select (finish.Scale, surface.Texel)).OnMainThread
           from maps in bake.Maps(properties)
           from laid in IO.lift(() => (maps with { Placement = new MapPlacement.Unwrapped(Pitch: Some(stated.Texel / Quantities.Exact(stated.Scale))) }).At(stated.Texel * maps.Extent.Width))
           from placed in TexturePlacement.Read(found)
           from shape in Shape(doc, found, placed.Find(row => material.MappingChannel == Some(row.Channel)))
           select (laid, shape);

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
        const int Side = 16;
        return (from texture in IO.lift(() => MaterialTexture.Slot(material, role).Bind(slot => Optional(material.FindChild(slot) as RenderTexture)))
                let power = MaterialTexture.Colored(role) && !texture.Exists(static held => held.IsHdrCapable()) ? gamma : 1f
                from evaluator in texture.Traverse(static held => use(Calls.Of(() => held.CreateEvaluator(RenderTexture.TextureEvaluatorFlags.Normal)))).As()
                from mean in IO.lift(() => evaluator.Traverse(read =>
                    PixelFrame.Row([Enumerable.Range(0, Side * Side).Aggregate(Vector4.Zero, (sum, at) => sum + Light(read, at, power)) / (Side * Side)], new PixelContent.Values())).As())
                select mean).Bracket().OnMainThread;

        static Vector4 Light(TextureEvaluator read, int at, float power) {
            Color4f color = read.GetColor(new Point3d((at % Side + 0.5d) / Side, (at / Side + 0.5d) / Side, 0d), new Vector3d(1d / Side, 0d, 0d), new Vector3d(0d, 1d / Side, 0d));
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
