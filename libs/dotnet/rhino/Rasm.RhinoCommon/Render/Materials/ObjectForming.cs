using System.ComponentModel;
using System.Runtime.Versioning;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Forms procedural materials on the objects that wear them, from what is measured around each. An object gets a material of its own, and the design stays one for all of them")]
[SupportedOSPlatform("macos")]
public sealed record ObjectForming(SurfaceMeasurement Measurement) {
    private sealed record Sheet(MeasuredObject Measured) : MaterialPlacement(TextureMappingType.MeshMappingPrimitive) {
        public override IO<Seq<TexturePlacement>> Laid(RhinoDoc doc, Option<UnitsNet.Length> repeat, int channel, Seq<(GeometryBase Shape, Transform Motion)> shapes)
            => from faces in IO.lift(() => {
                Point3d[] points = Measured.Mesh.Vertices.ToPoint3dArray();
                return toSeq(Measured.Mesh.Faces.ToIntArray(asTriangles: true).Chunk(3)).Map(face => toSeq(face)
                        .Map(vertex => (points[vertex], new Point2d(Measured.Mesh.TextureCoordinates[vertex]))).Strict())
                    .Filter(static face => face.ForAll(static corner => corner.Item2 is { X: >= 0d, Y: >= 0d })).Strict();
            })
               from mapping in MeshMapping(new Plane(Measured.Mesh.GetBoundingBox(accurate: false).Center, Vector3d.XAxis, Vector3d.YAxis), Transform.Identity, 1d, faces)
               select Seq(new TexturePlacement(channel, mapping));
    }

    private sealed record Worn(MeasuredObject Measured, FormedSurface Surface, MaterialFinish Finish, string Name, Option<FormedMaterial> Held);

    private sealed record Ready(Worn Worn, FinishMaps Maps, Seq<PixelExtent> Stages, FormedSurface Surface) {
        internal bool IsShown => Worn.Held.Exists(held => Worn.Surface.Sheet == Surface.Sheet
            && held.Shown.Exists(bake => bake.IsAvailable && Stages.Last.Exists(finest => bake.Identity == MaterialBake.Key(Maps, finest))));

        internal IO<MaterialBake> Baked(PixelExtent extent, float gamma) => MaterialBake.Of(Maps, Worn.Finish, extent, gamma);
    }

    [Description("Width of one texel on the object. Omit for that of the design where it repeats")]
    public Option<UnitsNet.Length> Texel { get; init; }

    [Description("Texels along the longer side of the maps of one object at most. A larger object is formed in wider texels")]
    public int Side { get; init; } = 1 << 12;

    private SurfaceMeasurement Measuring
        => Measurement with { Measures = Measurement.Measures with { Properties = (Measurement.Measures.Properties + LaidObject.Reads).Distinct().Strict() } };

    // --- [ASSIGNMENT]

    [Description("Gives each object a target reaches maps of its own, in one undo step, and answers once the coarse ones show. Follow forms the finer ones behind the caller, or Refine at once. An object without a procedural material and a piece of a block keep what they have, and are missing from the answer")]
    public IO<Seq<FormedMaterial>> Assign(RhinoDoc doc, MaterialTarget target) => target.Reached(doc).Bind(reached => Assign(doc, reached));

    [Description("The same for surfaces a caller holds. An edit given with its name is one undo step with the maps it leads to, as a stroke painted on a wall. Where forming fails, neither stays")]
    public IO<Seq<FormedMaterial>> Assign(RhinoDoc doc, Seq<ReachedSurface> surfaces, Option<(string Name, IO<Unit> Change)> edit = default)
        => (from measured in Scopes.Acquired(Measuring.Measure(doc, surfaces.Filter(static row => row.Placed.Within.IsEmpty).Strict()))
            from gamma in MaterialBake.Decoding(Some(doc))
            let first = measured.ChooseM(wall => Found(doc, wall)).Bind(worn => worn.MapM(wall =>
                Readied(doc, wall).Bind(row => row.Baked(row.Stages[0], gamma).Map(bake => (Row: row, Bake: bake)))))
            from placed in edit.Match(
                Some: change => Commits.Commit(doc, change.Name, change.Change >> first.Bind(rows => rows.MapM(row => Placed(doc, row.Row, row.Bake)))),
                None: () => first.Bind(rows => Commits.Commit(doc, "Guide a Material by the Building", rows.MapM(row => Placed(doc, row.Row, row.Bake)))))
            select placed).Bracket();

    [Description("Forms the finest maps of the objects a target reaches that have maps of their own, for a caller that does not Follow the model or waits for them")]
    public IO<Unit> Refine(RhinoDoc doc, MaterialTarget target)
        => (from reached in target.Reached(doc)
            from formed in Formed(doc, reached)
            from measured in Scopes.Acquired(Measuring.Measure(doc, formed))
            from gamma in MaterialBake.Decoding(Some(doc))
            from settled in measured.IterM(wall => Settled(doc, wall, gamma, Atom(HashSet<(Guid Owner, UInt128 Sheet)>())))
            select settled).Bracket();

    [Description("Gives objects the shared design back, in one undo step, and answers how many had maps of their own")]
    public static IO<int> Release(RhinoDoc doc, MaterialTarget target)
        => (from reached in target.Reached(doc)
            from held in reached.Filter(static row => row.Placed.Within.IsEmpty).Strict().ChooseM(row => Material(doc, row).Map(worn => Optional(worn as FormedMaterial).Map(material => (Row: row, Material: material))))
            from shared in unless(held.IsEmpty, Commits.Commit(doc, "Share the Material Again",
                from freed in held.IterM(row =>
                    from design in row.Material.Restored(doc)
                    from owner in Calls.Of(() => doc.Objects.FindId(row.Row.Placed.Object.Id))
                    from cleared in row.Material.MappingChannel.Traverse(channel => TexturePlacement.Cleared(doc, design.Name, [owner], channel)).As()
                    from assigned in Target(owner.Id, row.Row.Faces).Assign(doc, new StoredMaterial(design))
                    select unit)
                from standing in ObjectTarget.All.Every(SurfaceTarget.Shapes | ObjectType.InstanceReference).In(doc)
                from worn in standing.MapM(static item => ObjectMaterial.Assignments(item, ComponentIndex.Unset))
                let kept = toHashSet(worn.Bind(static parts => toSeq(parts.Values)))
                from removed in Contents.Remove(doc, toSeq(held.Map(static row => row.Material).DistinctBy(static material => material.Id)).Filter(material => !kept.Contains(material.Id))
                    .Map<RenderContent>(static material => material).Strict())
                select removed)).As()
            select held.Count).Bracket().OnMainThread;

    private static MaterialTarget Target(Guid owner, Seq<ComponentIndex> faces)
        => new MaterialTarget.Surfaces(faces.IsEmpty ? Seq(SurfaceTarget.Whole(owner)) : faces.Map(face => new SurfaceTarget(owner, face)).Strict());

    private static IO<RenderMaterial> Material(RhinoDoc doc, ReachedSurface surface)
        => new SurfaceTarget(surface.Placed.Object.Id, surface.Faces.Head.IfNone(ComponentIndex.Unset)).Material(doc);

    private static IO<Seq<ReachedSurface>> Formed(RhinoDoc doc, Seq<ReachedSurface> surfaces)
        => surfaces.Filter(static row => row.Placed.Within.IsEmpty).Strict().FilterM(row => Material(doc, row).Map(static worn => worn is FormedMaterial));

    // --- [FORMING]

    private static IO<Option<Worn>> Found(RhinoDoc doc, MeasuredObject measured)
        => (from owner in Calls.Of(() => doc.Objects.FindId(measured.Owner))
            from material in Material(doc, new ReachedSurface(owner, measured.Faces))
            let fresh = new FormedSurface(Guid.Empty, measured.Owner, measured.Faces)
            from worn in IO.lift(() => material switch {
                FormedMaterial held => from surface in held.Binding.Read()
                                       from finish in held.Finish
                                       let own = surface.Covers(new ReachedSurface(owner, measured.Faces))
                                       select Some(new Worn(measured, own ? surface : fresh with { Design = surface.Design }, finish, held.Name, Conversions.Present(own, held))),
                DesignMaterial design => design.Binding.Read().Map(finish => Some(new Worn(measured, fresh with { Design = design.Id }, finish,
                    Conversions.Present(owner.Attributes.Name).Map(name => $"{design.Name}, {name}").IfNone(design.Name), None))),
                _ => Option<Worn>.None,
            })
            select worn).Bracket().OnMainThread;

    private IO<Ready> Readied(RhinoDoc doc, Worn worn)
        => from laid in LaidObject.Of(doc, worn.Finish, worn.Measured, Measuring.Measures)
           from maps in worn.Finish.Maps(laid, Some(doc))
           let texel = Texel.IfNone(() => worn.Finish.Width / worn.Finish.Texels)
           from stages in IO.lift(Seq(texel * 4, texel).Traverse(width => laid.Extent(Side, Some(width))).As())
           let finest = stages[^1]
           select new Ready(worn, maps, stages.Distinct().Strict(), worn.Surface with { Texel = laid.Measured.Surface.Texel * laid.Measured.Surface.Coverage.Extent.Width / finest.Width, Sheet = laid.Sheet });

    private static IO<FormedMaterial> Placed(RhinoDoc doc, Ready row, MaterialBake bake) {
        FormedAppearance appearance = new(row.Surface, row.Worn.Finish, bake);
        Sheet sheet = new(row.Worn.Measured);
        return row.Worn.Held.Match(
            Some: held => (row.Worn.Surface.Sheet == row.Surface.Sheet ? held.Kept(bake) : (
                    from owner in Calls.Of(() => doc.Objects.FindId(row.Surface.Owner))
                    from laid in sheet.Laid(doc, None, row.Surface.Channel, [(owner.Geometry, Transform.Identity)])
                    from placed in laid.IterM(placement => placement.Assign(owner))
                    from written in appearance.Write(held)
                    select written).Bracket()).Map(_ => held),
            None: () => Target(row.Surface.Owner, row.Surface.Faces).Assign(doc, appearance, Some<MaterialPlacement>(sheet), Some(row.Worn.Name))
                .Bind(material => IO.lift(() => Conversions.Cast<FormedMaterial>(material, row.Surface.Owner)))).OnMainThread;
    }

    // --- [CHANGES]

    [Description("""
        Forms again whatever an edit of the model or of a design reaches, for as long as the scope lasts, objects in view first. Only faces whose own surroundings, strokes or units changed are formed.
        A newer edit ends the work of an older one. A copy of an object gets maps of its own once. Where a person takes those back by undo, it keeps the maps it was copied with
        """)]
    public IO<Unit> Follow(RhinoDoc doc)
        => from scope in IO.env
           from measured in Scopes.Acquired(IO.lift(static () => Ref(Seq<MeasuredObject>())), static held => held.Exchange(static _ => []).Bind(static left => Dropped(left, [])))
           from working in Scopes.Acquired(IO.lift(static () => Ref(Option<Owned<ForkIO<Unit>>>.None)), static work => Scopes.Clear(work))
           from offered in IO.lift(static () => Atom(HashSet<(Guid Owner, UInt128 Sheet)>()))
           let renewed = (Scopes.Clear(working) >> Scopes.Replace(working, Scopes.Forked(Renewed(doc, measured, offered))).Map(unit)).Scoped(Some(scope))
           from followed in (DocumentEvents.ModelChanged(doc)
                   + Contents.Changes.In(doc).Choose(change => Conversions.Present(change.Kind is RenderContentKind.Material
                       && change.Content.ForAll(id => doc.RenderMaterials.Find(id) is not FormedMaterial), unit)))
               .PerTurn().Within(_ => renewed)
           from first in renewed
           select unit;

    private IO<Unit> Renewed(RhinoDoc doc, Ref<Seq<MeasuredObject>> held, Atom<HashSet<(Guid Owner, UInt128 Sheet)>> offered)
        => from surfaces in Wearers(doc)
           from measured in (from earlier in held.ValueIO
                             from made in Scopes.Acquired(Measuring.Measure(doc, surfaces, earlier), fresh => Dropped(fresh, earlier))
                             from prior in held.Exchange(_ => made)
                             from dropped in Dropped(prior, made)
                             select made).BracketFail()
           from gamma in MaterialBake.Decoding(Some(doc))
           from formed in measured.IterM(wall => +(Settled(doc, wall, gamma, offered)
               | @catch(static error => !error.IsCancellation, error => IO.lift(() => Session.Failed(error, nameof(ObjectForming))))))
           select formed;

    private static IO<Seq<ReachedSurface>> Wearers(RhinoDoc doc)
        => (from materials in Contents.Rows<FormedMaterial>(doc)
            from reached in materials.Choose(static material => material.Binding.Read().Map(static surface => surface.Design).ToOption()).Distinct().Strict()
                .MapM(design => new MaterialTarget.Uses(design).Reached(doc))
            from formed in Formed(doc, reached.Flatten())
            select toSeq(formed.OrderBy(row => doc.Views.ActiveView?.ActiveViewport.IsVisible(row.Placed.Object.Geometry.GetBoundingBox(accurate: false)) is true ? 0 : 1)).Strict()).Bracket().OnMainThread;

    private IO<Unit> Settled(RhinoDoc doc, MeasuredObject wall, float gamma, Atom<HashSet<(Guid Owner, UInt128 Sheet)>> offered)
        => from worn in Found(doc, wall)
           from ready in worn.Traverse(row => Readied(doc, row)).As()
           from formed in ready.Filter(static row => !row.IsShown).Traverse(row => {
               (Guid, UInt128) place = (row.Surface.Owner, row.Surface.Sheet);
               return (Moved: row.Worn.Surface.Sheet != row.Surface.Sheet, Known: offered.Value.Contains(place)) switch {
                   (true, true) => unitIO,
                   (true, false) => from first in row.Baked(row.Stages[0], gamma)
                                    from told in offered.SwapIO(places => places.TryAdd(place))
                                    from material in Commits.Commit(doc, "Follow the Building", Placed(doc, row, first)).OnMainThread
                                    from finer in row.Stages.Tail.IterM(extent => row.Baked(extent, gamma).Bind(material.Kept))
                                    select finer,
                   (false, _) => row.Worn.Held.Traverse(material => row.Stages.IterM(extent => row.Baked(extent, gamma).Bind(material.Kept))).As().Map(static _ => unit),
               };
           }).As()
           select unit;

    private static IO<Unit> Dropped(Seq<MeasuredObject> walls, Seq<MeasuredObject> kept)
        => IO.lift(() => Calls.Disposed(walls.Filter(wall => !kept.Exists(held => ReferenceEquals(held.Mesh, wall.Mesh)))));

    // --- [FILES]

    [Description("Properties of a finish on one object, in the lengths of the object, in a picture no wider or higher than side. The mesh of the answer has their texture coordinates, and is the caller's to dispose. Any property can be asked for, also those Rhino has no slot for")]
    public IO<(MaterialMaps Maps, MeasuredObject Surface)> Maps(RhinoDoc doc, ReachedSurface surface, MaterialFinish finish, int side, Seq<material_property> properties)
        => (from measured in Scopes.Acquired(Measuring.Measure(doc, [surface]))
            from laid in LaidObject.Of(doc, finish, measured[0], Measuring.Measures)
            from source in finish.Maps(laid, Some(doc))
            from extent in IO.lift(laid.Extent(side))
            from maps in MaterialBake.InBackground(source.Read(extent, properties))
            from sized in IO.lift(maps.At(measured[0].Surface.Texel * measured[0].Surface.Coverage.Extent.Width))
            select (sized, measured[0])).BracketFail();
}
