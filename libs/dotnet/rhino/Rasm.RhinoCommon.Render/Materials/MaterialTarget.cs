using System.ComponentModel;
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
        Extrusion extrusion => [
            .. Enumerable.Range(0, extrusion.ProfileCount).Select(static index => new ComponentIndex(ComponentIndexType.ExtrusionWallSurface, index)),
            .. Conversions.Present(extrusion.IsCappedAtBottom, new ComponentIndex(ComponentIndexType.ExtrusionCapSurface, 0)).ToSeq(),
            .. Conversions.Present(extrusion.IsCappedAtTop, new ComponentIndex(ComponentIndexType.ExtrusionCapSurface, 1)).ToSeq(),
        ],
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
        return Calls.Of(() => doc.Objects.FindId(id)).Bind(owner => Calls.Maybe(() => side switch {
            BakeSide.Front => owner.GetRenderMaterial(face),
            BakeSide.Back => owner.GetRenderMaterial(frontMaterial: false),
        }).Bind(found => found.Match(
            Some: IO.pure,
            None: () => Calls.Of(() => side switch {
                BakeSide.Front => owner.GetMaterial(face),
                BakeSide.Back => owner.GetMaterial(frontMaterial: false),
            }).Bind(basic => Scopes.Acquired(Calls.Of(() => RenderMaterial.FromMaterial(basic, doc))))))).OnMainThread;
    }
}

public sealed record ReachedSurface(PlacedObject Placed, Seq<ComponentIndex> Faces) {
    [Description("The object whose material the surface shows: its own, or the instance around it that hands one down")]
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
                return new Change {
                    Owners = owners,
                    Objects = toSeq(open.Filter(item => whole.Contains(item.Id)).Bind(item => surfaces.Blocks is RenderMaterial.AssignToBlockChoices.Always ? Painted(item) : Seq(item))
                        .DistinctBy(static item => item.Id)).Strict(),
                    Faces = toHashMap(open.Filter(static item => !item.IsInstanceDefinitionGeometry).Map(item => (item.Id,
                        rows.Filter(row => row.Object == item.Id && SurfaceTarget.IsFace(row.Face)).Map(static row => row.Face).Distinct().Strict())).Filter(static row => !row.Item2.IsEmpty)),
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

    private IO<Unit> Worn(RhinoDoc doc, Change change, RenderMaterial material) {
        return this switch {
            Surfaces surfaces => Assigned(change, surfaces),
            Pieces => Instances.Edit(doc, change.Placed, _ => [AttributeSteps.Material(doc, material.Id)]),
            ByLayer { Rows: var layers } => layers.IterM(row => Layers.Table.Put(doc, row, [LayerSteps.Material(doc, Some(material.Id))]).Map(unit)),
            Ground => Grounded(),
            Uses => toSeq(change.Materials).IterM(index => Simulated(doc.Materials[index]).Bind(row => Calls.Accepted(() => doc.Materials.Modify(row, index, quiet: true))).Bracket())
                >> when(change.Grounded, Grounded()).As(),
        };

        IO<Unit> Grounded() => RenderSettingsSource.Edit(doc, RenderSettingsSource.Part(static settings => settings.GroundPlane,
            Step.Set(static (GroundPlane ground) => ground.MaterialInstanceId, material.Id)));

        IO<Unit> Assigned(Change taken, Surfaces surfaces) {
            bool asks = surfaces.Faces is RenderMaterial.AssignToSubFaceChoices.Ask || surfaces.Blocks is RenderMaterial.AssignToBlockChoices.Ask;
            (Seq<RhinoObject> parted, Seq<RhinoObject> plain) = taken.Objects.Partition(static item => item.IsInstanceDefinitionGeometry && item.HasSubobjectMaterials);
            return Referred(plain.Map(static item => new ObjRef(item)), surfaces.Faces, surfaces.Blocks is RenderMaterial.AssignToBlockChoices.Ask ? surfaces.Blocks : RenderMaterial.AssignToBlockChoices.Never, asks)
                >> parted.IterM(item => Repainted(item, keeps: !taken.ClearsFaces).Bracket())
                >> Referred(toSeq(taken.Faces.AsIterable()).Bind(row => row.Value.Map(face => new ObjRef(doc, row.Key, face))),
                    RenderMaterial.AssignToSubFaceChoices.Keep, RenderMaterial.AssignToBlockChoices.Never, asks: false);
        }

        IO<Unit> Referred(Seq<ObjRef> references, RenderMaterial.AssignToSubFaceChoices faces, RenderMaterial.AssignToBlockChoices blocks, bool asks)
            => Scopes.Acquired(IO.lift(references.Strict)).Bind(rows => unless(rows.IsEmpty, Calls.Accepted(() => material.AssignTo(rows, faces, blocks, asks))).As()).Bracket();

        IO<Unit> Repainted(RhinoObject piece, bool keeps)
            => from row in Simulated(keeps ? doc.Materials[piece.Attributes.MaterialIndex] : null)
               from index in IO.lift(() => Conversions.Required(Conversions.Present(doc.Materials.Add(row)), subject: piece.Id))
               from held in use(Calls.Of(piece.Attributes.Duplicate))
               from written in Calls.Accepted(() => {
                   (held.MaterialSource, held.MaterialIndex) = (ObjectMaterialSource.MaterialFromObject, index);
                   return doc.Objects.ModifyAttributes(piece, held, quiet: true);
               })
               select written;

        IO<Material> Simulated(Material? row)
            => use(() => row is null ? new Material() : new Material(row)).Bind(held => IO.lift(() => {
                Material simulation = held;
                material.SimulateMaterial(ref simulation, RenderTexture.TextureGeneration.Allow);
                simulation.RenderMaterialInstanceId = material.Id;
                return simulation;
            }));
    }
}
