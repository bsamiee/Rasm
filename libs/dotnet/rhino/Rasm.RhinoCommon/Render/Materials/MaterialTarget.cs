using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Render.Content;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using SuperLinq;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct SurfaceTarget(Guid Object, ComponentIndex Face) {
    public const ObjectType Shapes = ObjectType.Surface | ObjectType.Brep | ObjectType.Mesh | ObjectType.Extrusion | ObjectType.SubD;

    public static SurfaceTarget Whole(Guid owner) => new(owner, ComponentIndex.Unset);

    public static bool IsFace(ComponentIndex component)
        => component.ComponentIndexType is ComponentIndexType.BrepFace or ComponentIndexType.MeshFace or ComponentIndexType.SubdFace
            or ComponentIndexType.ExtrusionWallSurface or ComponentIndexType.ExtrusionCapSurface;

    public static bool Accepts(RhinoObject found)
        => !found.IsLocked && !found.IsReference && !found.IsInstanceDefinitionGeometry
            && (found.ObjectType & (Shapes | ObjectType.InstanceReference)) is not ObjectType.None;

    // --- [SELECTION]

    public static IO<Seq<SurfaceTarget>> Selected(RhinoDoc doc)
        => new ObjectTarget.Selected(IncludeSubObjects: true, UseFastSelection: true).In(doc)
            .Map(static owners => owners.Filter(Accepts).Bind(static owner => Conversions.Rows(owner.GetSelectedSubObjects()) switch {
                [] when ObjectSelection.Of(owner).On => Seq(Whole(owner.Id)),
                var parts => parts.Filter(IsFace).Map(part => new SurfaceTarget(owner.Id, part)),
            }).Distinct().Strict()).OnMainThread;

    internal static Seq<ComponentIndex> Overriding(RhinoObject owner, Guid material)
        => Conversions.Rows(owner.SubobjectMaterialComponents).Filter(part => IsFace(part) && owner.GetRenderMaterial(part)?.Id == material).Strict();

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

public sealed record ReachedSurface(RhinoObject Object, Seq<ComponentIndex> Faces) {
    public Option<(InstanceObject Instance, Transform Motion)> Within { get; init; }
}

public closed record MaterialTarget {
    public sealed record Surfaces(params Seq<SurfaceTarget> Rows) : MaterialTarget {
        public RenderMaterial.AssignToSubFaceChoices Faces { get; init; } = RenderMaterial.AssignToSubFaceChoices.Keep;
        public RenderMaterial.AssignToBlockChoices Blocks { get; init; } = RenderMaterial.AssignToBlockChoices.Never;

        internal IO<Seq<RhinoObject>> Owners(RhinoDoc doc)
            => Rows.Map(static row => row.Object).Distinct().Strict().MapM(id => Calls.Of(() => doc.Objects.FindId(id)));

        internal IO<Unit> Applied(Seq<ObjRef> references, RenderMaterial material) {
            bool asks = Faces is RenderMaterial.AssignToSubFaceChoices.Ask || Blocks is RenderMaterial.AssignToBlockChoices.Ask;
            (Seq<ObjRef> whole, Seq<ObjRef> parts) = references.Partition(row => Faces is RenderMaterial.AssignToSubFaceChoices.Keep || !row.GeometryComponentIndex.IsSet);
            return when(!whole.IsEmpty, Calls.Accepted(() => material.AssignTo(whole, Faces, Blocks, asks))).As()
                >> when(!parts.IsEmpty, Calls.Accepted(() => material.AssignTo(parts, RenderMaterial.AssignToSubFaceChoices.Keep, Blocks, asks))).As();
        }

        internal Seq<ReachedSurface> Worn(RhinoObject owner) {
            Seq<ComponentIndex> faces = Rows.Filter(row => row.Object == owner.Id).Map(static row => row.Face).Distinct().Strict();
            return (owner, faces.ForAll(static face => face.IsSet), Blocks) switch {
                (_, true, _) => [new ReachedSurface(owner, faces)],
                (InstanceObject instance, _, RenderMaterial.AssignToBlockChoices.Never) => Following(instance),
                (InstanceObject instance, _, _) => toSeq(SuperEnumerable.TraverseDepthFirst<RhinoObject>(instance, static row => row switch {
                    InstanceObject nested => Conversions.Rows(nested.InstanceDefinition.GetObjects()),
                    _ => Seq<RhinoObject>(),
                }).DistinctBy(static row => row.Id)).Filter(static row => row is not InstanceObject).Map(static row => new ReachedSurface(row, [])).Strict(),
                _ => [new ReachedSurface(owner, [])],
            };
        }
    }

    public sealed record ByLayer(params Seq<ComponentRef<Layer>> Rows) : MaterialTarget;

    public sealed record Ground : MaterialTarget;

    public sealed record Uses(Guid Material) : MaterialTarget {
        internal IO<Seq<MaterialTarget>> Assigned(RhinoDoc doc)
            => from owners in ObjectTarget.All.Every(SurfaceTarget.Shapes | ObjectType.InstanceReference).In(doc)
               from grounded in RenderSettingsSource.Read(doc, settings => use(() => settings.GroundPlane).Map(ground => ground.MaterialInstanceId == Material).Bracket())
               let surfaces = owners.Bind(owner => Conversions.Present(
                       owner.Attributes.MaterialSource is ObjectMaterialSource.MaterialFromObject && owner.GetRenderMaterial(ComponentIndex.Unset)?.Id == Material,
                       SurfaceTarget.Whole(owner.Id)).ToSeq() + SurfaceTarget.Overriding(owner, Material).Map(part => new SurfaceTarget(owner.Id, part))).Strict()
               let layers = Conversions.Rows(doc.Layers).Filter(layer => !layer.IsDeleted && layer.RenderMaterial?.Id == Material)
                   .Map<ComponentRef<Layer>>(static layer => new ComponentRef<Layer>.ById(layer.Id)).Strict()
               select Conversions.Present<MaterialTarget>(!surfaces.IsEmpty, new Surfaces(surfaces)).ToSeq()
                   + Conversions.Present<MaterialTarget>(!layers.IsEmpty, new ByLayer(layers)).ToSeq()
                   + Conversions.Present<MaterialTarget>(grounded, new Ground()).ToSeq();
    }

    private static Seq<ReachedSurface> Following(InstanceObject instance) {
        instance.Explode(explodeNestedInstances: true, out RhinoObject[] pieces, out ObjectAttributes[] attributes, out Transform[] motions);
        return toSeq(Enumerable.Range(0, pieces.Length)).Filter(index => attributes[index].MaterialSource is ObjectMaterialSource.MaterialFromParent)
            .Map(index => new ReachedSurface(pieces[index], []) { Within = Some((instance, motions[index])) }).Strict();
    }

    // --- [REACH]

    public IO<Seq<ReachedSurface>> Reached(RhinoDoc doc)
        => (this switch {
            Surfaces surfaces => surfaces.Owners(doc).Map(owners => owners.Bind(surfaces.Worn).Strict()),
            ByLayer { Rows: var layers } => new ObjectTarget.On(layers).In(doc).Map(static owners => owners
                .Filter(static owner => owner.Attributes.MaterialSource is ObjectMaterialSource.MaterialFromLayer && (owner.ObjectType & SurfaceTarget.Shapes) is not ObjectType.None)
                .Map(static owner => new ReachedSurface(owner, [])).Strict()),
            Ground => IO.pure(Seq<ReachedSurface>()),
            Uses { Material: var material } => ObjectTarget.All.Every(SurfaceTarget.Shapes | ObjectType.InstanceReference).In(doc).Map(owners => owners
                .Bind(owner => (owner.GetRenderMaterial(ComponentIndex.Unset)?.Id == material, owner, SurfaceTarget.Overriding(owner, material)) switch {
                    (true, InstanceObject instance, _) => Following(instance),
                    (true, _, _) => [new ReachedSurface(owner, [])],
                    (false, _, []) => Seq<ReachedSurface>(),
                    (false, _, var faces) => [new ReachedSurface(owner, faces)],
                }).Strict()),
        }).OnMainThread;

    public IO<int> Select(RhinoDoc doc)
        => (from reached in Reached(doc)
            let whole = toHashSet(reached.Filter(static row => row.Faces.IsEmpty).Map(static row => row.Within.Map<RhinoObject>(static held => held.Instance).IfNone(row.Object))
                .Filter(static owner => !owner.IsInstanceDefinitionGeometry && Selectable(owner)).Map(static owner => owner.Id))
            let faces = reached.Filter(static row => !row.Object.IsInstanceDefinitionGeometry && Selectable(row.Object)).Bind(static row => row.Faces
                .Filter(face => row.Object.IsSubObjectSelectable(face, ignoreSelectionState: true)).Map(face => (row.Object.Id, face, ObjectSelection.Selected))).Strict()
            from selected in unless(whole.IsEmpty && faces.IsEmpty, Commits.Drawn(doc, new Redraw.AllViews(),
                Selection.Of(toSeq(whole).Map(static id => (id, ObjectSelection.Persistent)).Strict(), faces, []).Select(doc, SelectionChange.Replaced))).As()
            select whole.Count + faces.Count).OnMainThread;

    private static bool Selectable(RhinoObject owner)
        => owner.IsSelectable(ignoreSelectionState: true, ignoreGripsState: false, ignoreLayerLocking: false, ignoreLayerVisibility: false);

    // --- [ASSIGNMENT]

    public IO<RenderMaterial> Assign(RhinoDoc doc, MaterialAppearance appearance, Option<MaterialPlacement> placement = default, Option<string> name = default)
        => (from placed in placement.Match(
                Some: place => Placed(doc, appearance, place),
                None: () => IO.pure((Appearance: appearance, Mapped: unitIO)))
            from material in Contents.Pending(placed.Appearance.Create(doc, name))
            from assigned in Commits.Commit(doc, material.Name, Contents.Attach(doc, material) >> Wear(doc, material) >> placed.Mapped)
            select material).Bracket().OnMainThread;

    private IO<Unit> Wear(RhinoDoc doc, RenderMaterial material)
        => this switch {
            Surfaces { Rows.IsEmpty: true } or ByLayer { Rows.IsEmpty: true } => IO.fail<Unit>(Fault.Of(RhinoReason.Missing, nameof(SurfaceTarget))),
            Surfaces surfaces => surfaces.Rows.Distinct().Strict().MapM(row => use(() => row.Reference(doc))).Bind(rows => surfaces.Applied(rows, material)).Bracket(),
            ByLayer { Rows: var layers } => layers.IterM(row => Layers.Table.Put(doc, Some(row), [
                Step.Set<Layer, RenderMaterial>(static layer => layer.RenderMaterial, static (layer, value) => layer.RenderMaterial = value, material)]).Map(unit)),
            Ground => RenderSettingsSource.Edit(doc, RenderSettingsSource.Part(static settings => settings.GroundPlane,
                Step.Set<GroundPlane, Guid>(static ground => ground.MaterialInstanceId, static (ground, id) => ground.MaterialInstanceId = id, material.Id))),
            Uses uses => uses.Assigned(doc).Bind(targets => targets.IsEmpty
                ? IO.fail<Unit>(Fault.Of(RhinoReason.Missing, uses.Material))
                : targets.IterM(target => target.Wear(doc, material))),
        };

    private IO<(MaterialAppearance Appearance, IO<Unit> Mapped)> Placed(RhinoDoc doc, MaterialAppearance appearance, MaterialPlacement placement)
        => this switch {
            Surfaces surfaces =>
                from owners in surfaces.Owners(doc)
                let channel = placement.ChannelOn(owners)
                from mapping in placement.Mapping(appearance.Repeat, doc.ModelUnits, channel)
                select (Appearance: placement.Applied(appearance, channel), Mapped: mapping.Traverse(held => owners.Map(static owner => owner.Id).Strict()
                    .IterM(id => Calls.Of(() => doc.Objects.FindId(id)).Bind(held.Assign))).As().Map(unit)),
            ByLayer or Ground or Uses => IO.fail<(MaterialAppearance Appearance, IO<Unit> Mapped)>(Fault.Of(RhinoReason.Unsupported, (GetType(), placement.Shape))),
        };
}
