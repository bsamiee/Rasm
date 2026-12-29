using Rasm.Editing;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Render.Content;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct SurfaceTarget(Guid Object, ComponentIndex Face) {
    public const ObjectType Shapes = ObjectType.Surface | ObjectType.Brep | ObjectType.Mesh | ObjectType.Extrusion | ObjectType.SubD;

    public static SurfaceTarget Whole(Guid owner) => new(owner, ComponentIndex.Unset);

    public static bool IsFace(ComponentIndex component)
        => component.ComponentIndexType is ComponentIndexType.BrepFace or ComponentIndexType.SubdFace
            or ComponentIndexType.ExtrusionWallSurface or ComponentIndexType.ExtrusionCapSurface;

    internal static Seq<ComponentIndex> FacesOf(GeometryBase shape) => shape switch {
        Brep brep => toSeq(brep.Faces).Map(static face => face.ComponentIndex()),
        SubD subd => toSeq(subd.Faces).Map(static face => face.ComponentIndex()),
        Extrusion extrusion => extrusion.Sides,
        _ => [],
    };

    public static bool Accepts(RhinoObject found)
        => !found.IsLocked && !found.IsReference && !found.IsInstanceDefinitionGeometry
            && (found.ObjectType & (Shapes | ObjectType.InstanceReference)) is not ObjectType.None;

    // --- [SELECTION]

    public static IO<Seq<SurfaceTarget>> Selected(RhinoDoc doc)
        => new ObjectTarget.Selected(IncludeSubObjects: true, UseFastSelection: true).In(doc)
            .Map(static owners => owners.Filter(Accepts).Bind(static owner => Conversions.Rows(owner.GetSelectedSubObjects()) switch {
                [] when ObjectSelection.Of(owner).On => Seq(Whole(owner.Id)),
                var parts => parts.Filter(static part => IsFace(part) || part.ComponentIndexType is ComponentIndexType.MeshFace)
                    .Map(part => IsFace(part) ? new SurfaceTarget(owner.Id, part) : Whole(owner.Id)),
            }).Distinct().Strict()).OnMainThread;

    // --- [READS]

    internal ObjRef Reference(RhinoDoc doc) => Face.IsSet switch {
        true => new ObjRef(doc, Object, Face),
        false => new ObjRef(doc, Object),
    };

    public Option<Plane> Frame(RhinoDoc doc) {
        using ObjRef reference = Reference(doc);
        return Conversions.Present(reference.Object() switch {
            { Geometry: SubD subd } when Face.IsSet && subd.Faces.Find(Face.Index) is { } face => face.SurfaceCenterFrame,
            { Geometry: Mesh mesh } when Face.IsSet && mesh.Faces.GetFaceVertices(Face.Index, out Point3f a, out Point3f b, out Point3f c, out Point3f d)
                => new Plane(mesh.Faces.GetFaceCenter(Face.Index), Vector3d.CrossProduct(c - a, d - b)),
            { } when Face.IsSet && (reference.Face() ?? reference.Surface()) is { } surface
                && surface.ClosestPoint(surface.GetBoundingBox(accurate: false).Center, out double u, out double v)
                && surface.FrameAt(u, v, out Plane frame) => frame,
            { } owner when owner.Geometry.GetBoundingBox(accurate: false) is { IsValid: true } bounds => owner.ObjectFrame() with { Origin = bounds.Center },
            _ => Plane.Unset,
        });
    }

    public IO<HashMap<ComponentIndex, Guid>> Materials(RhinoDoc doc) {
        (Guid id, ComponentIndex face) = this;
        return Calls.Of(() => doc.Objects.FindId(id)).Bind(owner => ObjectMaterial.Assignments(owner, face)).OnMainThread;
    }

    public IO<RenderMaterial> Material(RhinoDoc doc, BakeSide side = BakeSide.Front) {
        (Guid id, ComponentIndex face) = this;
        return (from owner in Calls.Of(() => doc.Objects.FindId(id))
                from found in Calls.Maybe(() => side switch {
                    BakeSide.Front => owner.GetRenderMaterial(face),
                    BakeSide.Back => owner.GetRenderMaterial(frontMaterial: false),
                })
                from material in found.Match(Some: IO.pure, None: () => Simulated(owner))
                select material).OnMainThread;

        IO<RenderMaterial> Simulated(RhinoObject owner)
            => Calls.Of(() => side switch {
                BakeSide.Front => owner.GetMaterial(face),
                BakeSide.Back => owner.GetMaterial(frontMaterial: false),
            }).Bind(basic => Scopes.Acquired(Calls.Of(() => RenderMaterial.FromMaterial(basic, doc))));
    }
}

public sealed record ReachedSurface(PlacedObject Placed, Seq<ComponentIndex> Faces) {
    public RhinoObject Wearer
        => Placed.Within.Rev().Fold(Placed.Object, static (held, outer) => held.Attributes.MaterialSource is ObjectMaterialSource.MaterialFromParent ? outer : held);

    public IO<RenderMaterial> Material(RhinoDoc doc)
        => IO.lift(() => Faces.Head.Filter(face => Conversions.Rows(Placed.Object.SubobjectMaterialComponents).Exists(part => part == face)).Match(
            Some: face => new SurfaceTarget(Placed.Object.Id, face), None: () => SurfaceTarget.Whole(Wearer.Id))).Bind(shown => shown.Material(doc)).OnMainThread;

    public IO<GeometryBase> Shape
        => Calls.Of(() => Placed.Object.Geometry).Bind(geometry => geometry.DuplicateFaces(Faces))
            .Bind(part => Scopes.Transfer(() => part.Duplicate(), copy =>
                (Placed.Placement.IsIdentity ? IO.pure(copy) : Step.Transformed<GeometryBase>(Placed.Placement).Run(copy))
                    .Map(moved => Calls.Disposed(Seq(copy).Filter(held => !ReferenceEquals(held, moved))).Return(moved))))
            .Bracket().OnMainThread;
}

public closed record MaterialTarget {
    public sealed record Surfaces(params Seq<SurfaceTarget> Rows) : MaterialTarget {
        public RenderMaterial.AssignToSubFaceChoices Faces { get; init; } = RenderMaterial.AssignToSubFaceChoices.Keep;
        public RenderMaterial.AssignToBlockChoices Blocks { get; init; } = RenderMaterial.AssignToBlockChoices.Never;
    }

    public sealed record Pieces(params Seq<Seq<Guid>> Paths) : MaterialTarget;

    public sealed record ByLayer(params Seq<ComponentRef<Layer>> Rows) : MaterialTarget;

    public sealed record Ground : MaterialTarget;

    public sealed record Uses(params Seq<Guid> Materials) : MaterialTarget;

    private static readonly ObjectTarget s_placeable = ObjectTarget.All.InSpace(ActiveSpace.None, SurfaceTarget.Shapes | ObjectType.InstanceReference);

    public static IO<MaterialTarget> Named(RhinoDoc doc, string name)
        => new ObjectTarget.Where(s_placeable, item => string.Equals(item.Attributes.Name, name, StringComparison.OrdinalIgnoreCase)).In(doc)
            .Bind(found => IO.lift(Fault.Unless(!found.IsEmpty, RhinoReason.Missing, name)
                .Map<MaterialTarget>(_ => new Surfaces(found.Map(static item => SurfaceTarget.Whole(item.Id)).Strict()))));

    // --- [CHANGE]

    private sealed record Change {
        public Seq<RhinoObject> Owners { get; init; }
        public Seq<RhinoObject> Objects { get; init; }
        public HashMap<Guid, Seq<ComponentIndex>> Faces { get; init; }
        public bool ClearsFaces { get; init; }
        public Seq<PlacedObject> Placed { get; init; }
        public FrozenSet<int> Layers { get; init; } = [];
        public FrozenSet<int> Materials { get; init; } = [];
        public bool Grounded { get; init; }

        internal bool IsEmpty => Objects.IsEmpty && Faces.IsEmpty && Placed.IsEmpty && Layers.Count is 0 && Materials.Count is 0 && !Grounded;

        internal bool Stands => Layers.Count is 0 && Materials.Count is 0 && Objects.ForAll(static item => !item.IsInstanceDefinitionGeometry);

        internal Func<PlacedObject, Option<ReachedSurface>> Reader() {
            FrozenSet<Guid> owners = Objects.Map(static item => item.Id).ToFrozenSet();
            Func<RhinoObject, (bool Named, ObjectMaterialSource Source, int Layer, int Row)> read = memoUnsafe((RhinoObject item) =>
                (owners.Contains(item.Id), item.Attributes.MaterialSource, item.Attributes.LayerIndex, item.Attributes.MaterialIndex));
            Func<RhinoObject, (Seq<ComponentIndex> Chosen, Seq<ComponentIndex> Kept)> faces = memoUnsafe((RhinoObject item) => {
                Seq<ComponentIndex> own = Conversions.Rows(item.SubobjectMaterialComponents).Filter(SurfaceTarget.IsFace).Strict();
                Seq<ComponentIndex> chosen = Faces.Find(item.Id).IfNone(() => Materials.Count is 0 ? [] : own.Filter(part => Materials.Contains(item.GetMaterial(part).Index)).Strict());
                return (chosen, ClearsFaces && owners.Contains(item.Id) ? [] : own.Filter(part => !chosen.Exists(taken => taken == part)).Strict());
            });
            return placed => {
                (bool named, ObjectMaterialSource source, int layer, int row) = placed.Object.Cons(placed.Within.Map<RhinoObject>(static outer => outer).Rev()).Map(read)
                    .Find(static held => held.Named || held.Source is not ObjectMaterialSource.MaterialFromParent).IfNone(() => read(placed.Owner));
                bool worn = named || (source is ObjectMaterialSource.MaterialFromObject ? Materials.Contains(row) : Layers.Contains(layer));
                return (worn, faces(placed.Object)) switch {
                    (true, (_, [])) => Some(new ReachedSurface(placed, [])),
                    (true, (_, var kept)) => Parted(placed, SurfaceTarget.FacesOf(placed.Object.Geometry).Filter(part => !kept.Exists(held => held == part)).Strict()),
                    (false, (var chosen, _)) => Parted(placed, chosen),
                };
            };

            static Option<ReachedSurface> Parted(PlacedObject placed, Seq<ComponentIndex> parts) => Conversions.Present(!parts.IsEmpty, new ReachedSurface(placed, parts));
        }
    }

    private IO<Change> Changed(RhinoDoc doc)
        => this switch {
            Surfaces { Rows: var rows } surfaces => rows.Map(static row => row.Object).Distinct().Strict().MapM(id => Calls.Of(() => doc.Objects.FindId(id))).Map(owners => {
                Seq<RhinoObject> open = owners.Filter(Takes).Strict();
                FrozenSet<Guid> whole = rows.Filter(static row => !SurfaceTarget.IsFace(row.Face)).Map(static row => row.Object).ToFrozenSet();
                ILookup<Guid, ComponentIndex> faces = rows.Filter(static row => SurfaceTarget.IsFace(row.Face)).ToLookup(static row => row.Object, static row => row.Face);
                return new Change {
                    Owners = owners,
                    Objects = toSeq(open.Filter(item => whole.Contains(item.Id)).Bind(item => surfaces.Blocks is RenderMaterial.AssignToBlockChoices.Always ? Painted(item) : Seq(item))
                        .DistinctBy(static item => item.Id)).Strict(),
                    Faces = toHashMap(open.Filter(item => !item.IsInstanceDefinitionGeometry && faces.Contains(item.Id))
                        .Map(item => (item.Id, toSeq(faces[item.Id]).Distinct().Strict()))),
                    ClearsFaces = surfaces.Faces is RenderMaterial.AssignToSubFaceChoices.Remove,
                };
            }),
            Pieces { Paths: var paths } => new ObjectTarget.At(paths).Placed(doc).Map(static found => new Change {
                Placed = found.Filter(static piece => (piece.Object.ObjectType & SurfaceTarget.Shapes) is not ObjectType.None && !piece.Owner.IsReference).Strict(),
            }),
            ByLayer { Rows: var rows } => rows.MapM(row => Layers.Table.Find(doc, row)).Map(static layers => new Change { Layers = layers.Map(static layer => layer.Index).ToFrozenSet() }),
            Ground => IO.pure(new Change { Grounded = true }),
            Uses { Materials: var materials } => from rows in IO.lift(() => Contents.Assigned(doc, materials).Map(static row => row.Index).ToFrozenSet())
                                                 from grounded in RenderSettingsSource.Read(doc, static settings => settings.GroundPlane, ground => Fin.Succ(materials.Exists(id => id == ground.MaterialInstanceId)))
                                                 select new Change {
                                                     Materials = rows, Grounded = grounded,
                                                     Layers = Conversions.Rows(doc.Layers).Filter(layer => !layer.IsDeleted && rows.Contains(layer.RenderMaterialIndex)).Map(static layer => layer.Index).ToFrozenSet(),
                                                 },
        };

    private static bool Takes(RhinoObject item) => !item.IsReference && item.GetMaterial(frontMaterial: true) is not { IsReference: true };

    private static Seq<RhinoObject> Painted(RhinoObject item) => item switch {
        InstanceObject { InstanceDefinition: { ObjectCount: > 0, UpdateType: not InstanceDefinitionUpdateType.Linked } definition } => Conversions.Rows(definition.GetObjects()).Filter(Takes).Bind(Painted),
        InstanceObject { InstanceDefinition: null or { ObjectCount: 0 } } => [],
        _ => Seq(item),
    };

    // --- [REACH]

    public IO<Seq<ReachedSurface>> Reached(RhinoDoc doc)
        => Reached(doc, None, None).Map(static held => held.Surfaces);

    internal IO<(Seq<ReachedSurface> Surfaces, HashMap<Guid, TexturePlacement> Mappings)> Reached(RhinoDoc doc, Option<MaterialPlacement> placement, Option<UnitsNet.Length> repeat)
        => (from change in Changed(doc)
            from standing in change.Stands ? IO.pure(change.Owners) : s_placeable.In(doc)
            from pieces in Instances.Placed(standing)
            let surfaces = change.Placed.Map(static piece => new ReachedSurface(piece, []))
                + pieces.Filter(static piece => (piece.Object.ObjectType & SurfaceTarget.Shapes) is not ObjectType.None).Choose(change.Reader()).Strict()
            from mappings in Laid(doc, change.Owners, placement, repeat, channel: 1)
            select (surfaces, mappings)).OnMainThread;

    public IO<int> Select(RhinoDoc doc)
        => (from reached in Reached(doc)
            let open = reached.Filter(static row => row.Placed.Owner.IsSelectable(
                ignoreSelectionState: true, ignoreGripsState: false, ignoreLayerLocking: false, ignoreLayerVisibility: false)).Strict()
            let whole = open.Filter(static row => row.Faces.IsEmpty || !row.Placed.Within.IsEmpty).Map(static row => row.Placed.Owner.Id).Distinct().Strict()
            let faces = open.Filter(static row => row.Placed.Within.IsEmpty).Bind(static row => row.Faces
                .Filter(face => row.Placed.Object.IsSubObjectSelectable(face, ignoreSelectionState: true)).Map(face => (row.Placed.Object.Id, face, ObjectSelection.Selected))).Strict()
            from selected in unless(whole.IsEmpty && faces.IsEmpty, Commits.Drawn(doc, new Redraw.AllViews(),
                new SelectionSet(whole.Map(static id => (id, ObjectSelection.Persistent)).Strict(), faces, []).Select(doc, SelectionChange.Replace))).As()
            select whole.Count + faces.Count).OnMainThread;

    // --- [PLACEMENT]

    private IO<HashMap<Guid, TexturePlacement>> Laid(RhinoDoc doc, Seq<RhinoObject> owners, Option<MaterialPlacement> placement, Option<UnitsNet.Length> repeat, int channel)
        => placement.Filter(static place => place.Shape is not TextureMappingType.None).Match(
            Some: place => from stands in IO.lift(Fault.Unless(!owners.IsEmpty && owners.ForAll(static item => item is not InstanceObject && !item.IsInstanceDefinitionGeometry),
                               RhinoReason.Unsupported, (GetType(), place.Shape)))
                           from laid in place.Laid(doc, repeat, channel, owners.Map(static item => (item.Geometry, Transform.Identity)).Strict())
                           select toHashMap(owners.Map(static item => item.Id).Zip(laid)),
            None: static () => IO.pure(HashMap<Guid, TexturePlacement>()));

    // --- [ASSIGNMENT]

    public IO<RenderMaterial> Assign(RhinoDoc doc, MaterialAppearance appearance, Option<MaterialPlacement> placement = default, Option<string> name = default)
        => (from change in Changed(doc)
            from takes in IO.lift(Fault.Unless(!change.IsEmpty, RhinoReason.Missing, this))
            let channel = placement.Map(place => place.ChannelOn(change.Owners)).IfNone(0)
            from laid in Laid(doc, change.Owners, placement, appearance.Repeat, channel)
            from material in Contents.Pending(placement.Map(place => place.Applied(appearance, channel)).IfNone(appearance).Create(doc, name))
            from assigned in Commits.Commit(doc, material.Name, Contents.Attach(doc, material) >> Worn(doc, change, material)
                >> toSeq(laid.AsIterable()).IterM(row => Calls.Of(() => doc.Objects.FindId(row.Key)).Bind(row.Value.Assign)))
            select material).Bracket().OnMainThread;

    public IO<int> Clear(RhinoDoc doc)
        => (from change in Changed(doc)
            from found in change.Materials.Count is 0 ? IO.pure(change.Objects + change.Owners) : ObjectTarget.All.Every(ObjectType.AnyObject).In(doc)
            let named = change.Objects.Map(static item => item.Id).ToFrozenSet()
            let rows = toSeq(found.DistinctBy(static item => item.Id)).Filter(Takes).Bind(item => {
                bool whole = named.Contains(item.Id) || (item.Attributes.MaterialSource is ObjectMaterialSource.MaterialFromObject && change.Materials.Contains(item.Attributes.MaterialIndex));
                Seq<ComponentIndex> chosen = change.Faces.Find(item.Id).IfNone([]);
                Seq<ComponentIndex> faces = Conversions.Rows(item.SubobjectMaterialComponents).Filter(face => (whole && change.ClearsFaces)
                    || chosen.Exists(part => part == face) || (change.Materials.Count > 0 && change.Materials.Contains(item.GetMaterial(face).Index))).Strict();
                return faces.Map(face => new SurfaceTarget(item.Id, face))
                    + Conversions.Present(whole && item.Attributes.MaterialSource is not ObjectMaterialSource.MaterialFromLayer, SurfaceTarget.Whole(item.Id)).ToSeq();
            }).Strict()
            let pieces = toSeq(change.Placed.DistinctBy(static piece => piece.Path)).Filter(static piece => piece.Object.Attributes.MaterialSource is not ObjectMaterialSource.MaterialFromLayer).Strict()
            let layers = toSeq(change.Layers).Filter(index => doc.Layers[index] is { IsReference: false, RenderMaterialIndex: >= 0 }).Strict()
            from ground in change.Grounded ? RenderSettingsSource.Read(doc, static settings => settings.GroundPlane, static plane => Fin.Succ(plane.MaterialInstanceId != Guid.Empty)) : IO.pure(value: false)
            let count = rows.Count + pieces.Count + layers.Count + (ground ? 1 : 0)
            from cleared in unless(count is 0, Commits.Commit(doc, "Clear Material", Cleared(doc, rows, pieces, layers, ground))).As()
            select count).Bracket().OnMainThread;

    private static IO<Unit> Cleared(RhinoDoc doc, Seq<SurfaceTarget> rows, Seq<PlacedObject> pieces, Seq<int> layers, bool ground) {
        Step<ObjectAttributes> inherit = AttributeSteps.Material(doc, ObjectMaterialSource.MaterialFromLayer);
        ILookup<Guid, ComponentIndex> targets = rows.ToLookup(static row => row.Object, static row => row.Face);
        return from before in IO.lift(() => (rows.Choose(row => Followed(row.Object, None, doc.Objects.FindId(row.Object)?.GetRenderMaterial(row.Face)))
                    + pieces.Choose(static piece => Followed(piece.Owner.Id, piece.Part, piece.Object.GetRenderMaterial(frontMaterial: true)))).Distinct().Strict())
               let own = before.Map(static row => row.Id).Distinct().Strict()
               from changed in unless(pieces.IsEmpty, Instances.Edit(doc, pieces, _ => [inherit])).As()
               from owners in toSeq(targets).MapM(target => Calls.Of(() => doc.Objects.FindId(target.Key)))
               let definitions = owners.Exists(static owner => owner.IsInstanceDefinitionGeometry)
               from objects in owners.Filter(static owner => !owner.IsInstanceDefinitionGeometry).Strict().IterM(owner => ClearObject(owner, owner.Id))
               from blocks in definitions ? Definitions.Live(doc) : IO.pure(Seq<InstanceDefinition>())
               let members = blocks.Bind(static block => Conversions.Rows(block.GetObjectIds()).Map((id, index) => (id, block, index))).ToFrozenDictionary(static row => row.id)
               from varied in blocks.Filter(block => !block.IsLinkedType && !block.IsReference && Conversions.Rows(block.GetObjectIds()).Exists(targets.Contains)).Strict()
                   .IterM(block => Members(block).Bracket())
               from bared in layers.IterM(index => Layers.Table.Put(doc, index, [LayerSteps.Material(doc, None)]).Map(unit))
               from reset in when(ground, Grounded(doc, Guid.Empty)).As()
               from freed in before.IterM(row => (members.TryGetValue(row.Owner, out (Guid id, InstanceDefinition block, int index) member)
                   ? Calls.Of(() => member.block.Object(member.index))
                   : Instances.Current(doc, row.Owner, row.Part).Map(static piece => piece.Object)).Bind(item => row.MappingChannel
                   .Traverse(channel => TexturePlacement.Cleared(doc, "Clear Material", [item], channel, unusedOnly: true)).As().Map(unit)))
               from purged in unless(own.IsEmpty, Contents.Purge(doc, RenderContentKind.Material, Some(own)).Map(unit)).As()
               select unit;

        static Option<(Guid Owner, Option<ComponentIndex> Part, Guid Id, Option<int> MappingChannel)> Followed(Guid owner, Option<ComponentIndex> part, RenderMaterial? material)
            => material is IAppearanceContent { Follows.IsSome: true } held ? Some((owner, part, material.Id, held.MappingChannel)) : None;

        IO<Unit> ClearObject(RhinoObject owner, Guid source) {
            Guid id = owner.Id;
            bool whole = targets[source].Any(static face => !face.IsSet);
            Seq<ComponentIndex> faces = toSeq(targets[source]).Filter(static face => face.IsSet).Strict();
            Seq<ComponentIndex> kept = Conversions.Rows(owner.SubobjectMaterialComponents).Filter(face => !faces.Exists(part => part == face)).Strict();
            ObjectTarget.Ids target = new([id]);
            IO<Unit> layer = ObjectEdits.Attributes(doc, target, _ => [inherit], Some(ObjectModes.Ignored)).Map(unit);
            return (whole, faces.IsEmpty, owner.Geometry) switch {
                (false, _, Brep) => ObjectEdits.Edit<Brep>(doc, target, item => [Step.Write<Brep>(copy => IO.lift(() => {
                    _ = faces.Iter(face => copy.Faces[face.Index].ClearMaterialChannelIndex());
                }))], Some(ObjectModes.Ignored)).Map(unit),
                (true, true, _) when kept.IsEmpty => layer,
                _ => from saved in kept.MapM(face => new SurfaceTarget(id, face).Material(doc).Map(material => (Face: face, Material: material)))
                     from baseMaterial in SurfaceTarget.Whole(id).Material(doc)
                     from bare in new Surfaces(SurfaceTarget.Whole(id)) { Faces = RenderMaterial.AssignToSubFaceChoices.Remove }.Assign(doc, baseMaterial)
                     from returned in when(whole, layer).As()
                     from painted in saved.IterM(row => new Surfaces(new SurfaceTarget(id, row.Face)).Assign(doc, row.Material).Map(unit))
                     select painted,
            };
        }

        IO<Unit> Members(InstanceDefinition block)
            => from members in IO.lift(() => Conversions.Rows(block.GetObjects()).Strict())
               from copies in members.Filter(item => targets[item.Id].Any(static face => face.IsSet)).Strict().MapM(item =>
                   from attributes in use(Calls.Of(item.Attributes.Duplicate))
                   from fresh in IO.lift(() => { attributes.ObjectId = Guid.Empty; attributes.Mode = ObjectMode.Normal; })
                   from added in ObjectEdits.Add(doc, [new GeometryPair(item.Geometry, Some(attributes))])
                   from copy in Calls.Of(() => doc.Objects.FindId(added[0]))
                   from cleared in ClearObject(copy, item.Id)
                   from current in Calls.Of(() => doc.Objects.FindId(added[0]))
                   select (item.Id, Copy: current))
               let made = copies.ToFrozenDictionary(static row => row.Id, static row => row.Copy)
               from written in Definitions.EditMembers(doc, block.Id, item => made.TryGetValue(item.Id, out RhinoObject? copy)
                       ? [Step.Set(static (ObjectAttributes staged) => staged.MaterialIndex, copy.Attributes.MaterialIndex), Step.Set(static (ObjectAttributes staged) => staged.MaterialSource, copy.Attributes.MaterialSource)]
                       : targets.Contains(item.Id) ? [inherit] : [],
                   Some<Func<RhinoObject, Seq<Step<GeometryBase>>>>(item => made.TryGetValue(item.Id, out RhinoObject? copy) ? [Step.Then<GeometryBase>(_ => Calls.Copied(copy.Geometry))] : []))
               from removed in unless(copies.IsEmpty, ObjectEdits.Remove(doc, new ObjectTarget.Ids(copies.Map(static row => row.Copy.Id).Strict()), Prune.Delete, Some(ObjectModes.Ignored)).Map(unit)).As()
               select unit;
    }

    private static IO<Unit> Grounded(RhinoDoc doc, Guid material)
        => RenderSettingsSource.Edit(doc, RenderSettingsSource.Part(static settings => settings.GroundPlane, Step.Set(static (GroundPlane ground) => ground.MaterialInstanceId, material)));

    private IO<Unit> Worn(RhinoDoc doc, Change change, RenderMaterial material) {
        return this switch {
            Surfaces surfaces => Assigned(change, surfaces),
            Pieces => Instances.Edit(doc, change.Placed, _ => [AttributeSteps.Material(doc, material.Id)]),
            ByLayer { Rows: var layers } => layers.IterM(row => Layers.Table.Put(doc, row, [LayerSteps.Material(doc, Some(material.Id))]).Map(unit)),
            Ground => Grounded(doc, material.Id),
            Uses => toSeq(change.Materials).IterM(index => Simulated(doc.Materials[index]).Bind(row => Calls.Accepted(() => doc.Materials.Modify(row, index, quiet: true))).Bracket())
                >> when(change.Grounded, Grounded(doc, material.Id)).As(),
        };

        IO<Unit> Assigned(Change taken, Surfaces surfaces) {
            bool asks = surfaces.Faces is RenderMaterial.AssignToSubFaceChoices.Ask || surfaces.Blocks is RenderMaterial.AssignToBlockChoices.Ask;
            (Seq<RhinoObject> parted, Seq<RhinoObject> plain) = taken.Objects.Partition(item => item.HasSubobjectMaterials
                && (item.IsInstanceDefinitionGeometry || (taken.ClearsFaces && item.Geometry is Brep)));
            return Referred(plain.Map(static item => new ObjRef(item)), surfaces.Faces, surfaces.Blocks is RenderMaterial.AssignToBlockChoices.Ask ? surfaces.Blocks : RenderMaterial.AssignToBlockChoices.Never, asks)
                >> parted.IterM(item => Repainted(item, keeps: !taken.ClearsFaces).Bracket())
                >> toSeq(taken.Faces.AsIterable()).IterM(row => Calls.Of(() => doc.Objects.FindId(row.Key)).Bind(item =>
                    item.HasSubobjectMaterials && item.Geometry is Brep brep
                        ? PaintedFaces(item, brep, row.Value).Bracket()
                        : Referred(row.Value.Map(face => new ObjRef(doc, row.Key, face)), RenderMaterial.AssignToSubFaceChoices.Keep, RenderMaterial.AssignToBlockChoices.Never, asks: false)));
        }

        IO<Unit> Referred(Seq<ObjRef> references, RenderMaterial.AssignToSubFaceChoices faces, RenderMaterial.AssignToBlockChoices blocks, bool asks)
            => Scopes.Acquired(IO.lift(references.Strict)).Bind(rows => unless(rows.IsEmpty, Calls.Accepted(() => material.AssignTo(rows, faces, blocks, asks))).As()).Bracket();

        IO<Unit> Repainted(RhinoObject piece, bool keeps)
            => from row in Simulated(keeps ? doc.Materials[piece.Attributes.MaterialIndex] : null)
               let id = piece.Id
               from cleared in !keeps && !piece.IsInstanceDefinitionGeometry && piece.Geometry is Brep brep
                   ? ChangedFaces(id, brep, Conversions.Rows(piece.SubobjectMaterialComponents), 0)
                   : unitIO
               from written in Applied(id, row)
               select written;

        IO<Unit> PaintedFaces(RhinoObject item, Brep brep, Seq<ComponentIndex> faces)
            => from original in Calls.Of(() => item.GetMaterial(frontMaterial: true))
               let id = item.Id
               from row in use(() => new Material(original))
               from paint in toSeq(doc.Materials).Find(held => !held.IsDeleted && held.RenderMaterialInstanceId == material.Id).Match(
                   Some: static held => IO.pure(held.Id),
                   None: () => Simulated().Bind(Added).Map(index => doc.Materials[index].Id))
               let channel = row.MaterialChannelIndexFromId(paint, bAddIdIfNotPresent: true)
               from added in IO.lift(Fault.Unless(channel > 0, RhinoReason.Declined, paint))
               from edited in ChangedFaces(id, brep, faces, channel)
               from written in Applied(id, row)
               select written;

        IO<Unit> ChangedFaces(Guid id, Brep brep, Seq<ComponentIndex> faces, int channel)
            => use(Calls.Copied(brep, copy => faces.Iter(face => copy.Faces[face.Index].MaterialChannelIndex = channel)))
                .Bind(copy => ObjectEdits.Replace(doc, id, copy, ObjectModes.Ignored)).Map(unit);

        IO<int> Added(Material row) => IO.lift(() => Conversions.Present(doc.Materials.Add(row)).ToFin(Fault.Of(RhinoReason.Declined, material.Id)));

        IO<Unit> Applied(Guid id, Material row)
            => from index in Added(row)
               from item in Calls.Of(() => doc.Objects.FindId(id))
               from held in use(Calls.Of(item.Attributes.Duplicate))
               from written in Calls.Accepted(() => {
                   (held.MaterialSource, held.MaterialIndex) = (ObjectMaterialSource.MaterialFromObject, index);
                   return doc.Objects.ModifyAttributes(item, held, quiet: true);
               })
               select written;

        IO<Material> Simulated(Material? row = null)
            => use(() => row is null ? new Material() : new Material(row)).Bind(held => IO.lift(() => {
                Material simulation = held;
                material.SimulateMaterial(ref simulation, RenderTexture.TextureGeneration.Allow);
                simulation.RenderMaterialInstanceId = material.Id;
                return simulation;
            }));
    }
}
