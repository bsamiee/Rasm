using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Lighting;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.ChangeQueue;

namespace Rasm.RhinoCommon.Render.Renderers;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union SceneContentId(uint, Guid);

public sealed record QueuePolicy(bool RespectDisplayAttributes, bool NotifyChanges) {
    public static QueuePolicy Viewport { get; } = new(RespectDisplayAttributes: true, NotifyChanges: true);
    public static QueuePolicy Render { get; } = new(RespectDisplayAttributes: false, NotifyChanges: false);
    public bool OriginalObjects { get; init; }
    public Option<ChangeQueue.BakingFunctions> Bake { get; init; }
    public Option<Func<Option<RhinoObject>, Option<RenderMaterial>, TextureType, IO<int>>> BakingSize { get; init; }
}

public closed record QueueSource {
    public sealed record Document(RhinoDoc Value, ViewInfo View, Option<DisplayPipelineAttributes> Attributes = default) : QueueSource {
        internal Func<ViewInfo, uint> Frame { get; init; } = static _ => 0u;
    }

    public sealed record Preview(CreatePreviewEventArgs Request) : QueueSource;
}

public sealed class SceneQueue : ChangeQueue {
    private sealed record Batches(SceneChanges Collecting, Seq<EnvIO> Held, SceneChanges Pending, Seq<EnvIO> Published,
        HashMap<RenderSettings.EnvironmentUsage, Option<SceneEnvironment>> Environments) {
        internal Batches Publish(Option<HashMap<RenderSettings.EnvironmentUsage, Option<SceneEnvironment>>> snapshot) {
            HashMap<RenderSettings.EnvironmentUsage, Option<SceneEnvironment>> changed = snapshot
                .Map(current => current.Filter((usage, environment) => Environments.Find(usage).Bind(identity) != environment))
                .IfNone(HashMap<RenderSettings.EnvironmentUsage, Option<SceneEnvironment>>());
            return new(SceneChanges.None, [], Pending.Combine(changed.IsEmpty ? Collecting : Collecting with { Environments = changed }), Published + Held, snapshot.IfNone(Environments));
        }
    }

    private readonly QueuePolicy _policy;
    private readonly Option<IO<Unit>> _wake;
    private readonly Option<(RhinoDoc Document, Guid Viewport, Func<ViewInfo, uint> Frame)> _viewed;
    private readonly Ref<Option<Batches>> _batches = Ref(Some(new Batches(SceneChanges.None, [], SceneChanges.None, [], [])));
    private readonly Atom<Option<HashMap<RenderSettings.EnvironmentUsage, Option<SceneEnvironment>>>> _environments =
        Atom(Option<HashMap<RenderSettings.EnvironmentUsage, Option<SceneEnvironment>>>.None);

    private SceneQueue(Guid plugIn, QueueSource.Document source, QueuePolicy policy, Option<IO<Unit>> wake)
        : base(plugIn, source.Value.RuntimeSerialNumber, source.View, source.Attributes.ValueUnsafe(), policy.RespectDisplayAttributes, policy.NotifyChanges)
        => (_policy, _wake, _viewed) = (policy, wake, Some((source.Value, source.View.Viewport.Id, source.Frame)));

    private SceneQueue(Guid plugIn, QueueSource.Preview source, QueuePolicy policy, Option<IO<Unit>> wake) : base(plugIn, source.Request) => (_policy, _wake) = (policy, wake);

    public static IO<SceneQueue> Of(QueueSource source, QueuePolicy policy, Option<IO<Unit>> wake = default)
        => from product in IO.lift(static () => Session.Product)
           from queue in source switch {
               QueueSource.Document document => use(() => new SceneQueue(product, document, policy, wake), static queue => IO.lift(queue.Dispose).OnMainThread),
               QueueSource.Preview preview => use(() => new SceneQueue(product, preview, policy, wake)),
           }
           from changed in source switch {
               QueueSource.Document { Value: var doc } when policy.NotifyChanges =>
                   ContentEvent.Family.Of<ContentEvent.Changed>().In(doc)
                       .Choose(static change => Optional(change.Content as RenderEnvironment ?? change.Content.TopLevelParent as RenderEnvironment))
                       .Within(queue.Rehashed)
                   >> (ContentEvent.Family.Of<ContentEvent.Changed>().In(doc)
                    .Choose(static change => Conversions.Present(change.Content is RenderEnvironment || change.Content.TopLevelParent is RenderEnvironment, unit))
                    + ContentEvent.Family.Of<ContentEvent.EnvironmentChosen>().In(doc).Signal())
                   .PerTurn().Within(_ => queue.Drain(environments: true)),
               QueueSource.Document or QueueSource.Preview => unitIO,
           }
           select queue;

    // --- [BATCHES]

    public IO<Unit> World => IO.lift(() => CreateWorld(bFlushWhenReady: false)) >> Drain(environments: true);

    internal bool HasChanges => _batches.Value.Exists(static current => !current.Pending.IsEmpty);

    public IO<SceneChanges> Take
        => (from prior in _batches.Exchange(static held => held.Map(static current => current with { Pending = SceneChanges.None, Published = [] }))
            from taken in IO.lift(prior.ToFin(Errors.Cancelled))
            from owned in Scopes.Acquired(IO.pure(taken.Published))
            select taken.Pending).Uninterrupted;

    private IO<Unit> Drain(bool environments)
        => from flushed in IO.lift(Flush)
           from snapshot in iff(environments, _environments.ValueIO, IO.pure(Option<HashMap<RenderSettings.EnvironmentUsage, Option<SceneEnvironment>>>.None)).As()
           from published in atomicIO(() => _batches.Swap(held => held.Map(current => current.Publish(snapshot))))
           from woken in Signal
           select unit;

    private IO<Unit> Rehashed(RenderEnvironment changed)
        => _environments.SwapIO(held => held.Map(rows => rows.Map(row => row.Map(environment =>
            environment.Id == changed.Id ? environment with { RenderHash = changed.RenderHash } : environment)))).Map(unit);

    private Option<SceneEnvironment> Environment(Guid id)
        => Conversions.Present(id).Bind(instance => Optional(EnvironmentFromOriginalInstanceId(instance)).Map(content => {
            uint hash = content.RenderHash;
            return new SceneEnvironment(instance, hash) { Instances = toSeq(OriginalInstanceIdsFromEnvironmentId(hash).Order()).Strict() };
        }));

    private IO<Unit> Signal => _wake.IfNone(unitIO);

    // --- [CONTENT]

    public IO<(Option<RenderMaterial> Material, Option<RenderTexture> Texture, Option<RenderEnvironment> Environment)> Content(SceneContentId id)
        => IO.lift(() => id switch {
            uint crc => (Optional(MaterialFromId(crc)), Optional(TextureForId(crc)), Optional(EnvironmentForid(crc))),
            Guid instance => _viewed.Bind(viewed => Optional(RenderContent.FromId(viewed.Document, instance))) switch {
                var original => (
                    Optional(MaterialFromOriginalInstanceId(instance)) | original.Bind(static held => Optional(held as RenderMaterial)),
                    Optional(TextureFromOriginalInstanceId(instance)) | original.Bind(static held => Optional(held as RenderTexture)),
                    Optional(EnvironmentFromOriginalInstanceId(instance)) | original.Bind(static held => Optional(held as RenderEnvironment))),
            },
        });

    public IO<Seq<Guid>> Users(uint content)
        => IO.lift(() => (Conversions.Rows(OriginalInstanceIdsFromMaterialId(content))
                + Conversions.Rows(OriginalInstanceIdsFromTextureId(content))
                + Conversions.Rows(OriginalInstanceIdsFromEnvironmentId(content)))
            .Distinct());

    // --- [CHANGES]

    protected override void ApplyViewChange(ViewInfo viewInfo)
        => Collect(IO.lift(() => _viewed.Traverse(viewed => CameraSource.Viewed(viewInfo, viewed.Document).Map(camera => (Camera: camera, Frame: viewed.Frame(viewInfo)))).As())
            .Map(static shown => new SceneChanges { View = shown.Map(static view => view.Camera), Frame = shown.Map(static view => view.Frame) }));

    protected override void ApplyLinearWorkflowChanges(LinearWorkflow lw) => Collect(use(() => new LinearWorkflow(lw)).Map(static workflow => new SceneChanges { Workflow = Some(workflow) }));

    protected override void ApplyDynamicObjectTransforms(List<DynamicObjectTransform> dynamicObjectTransforms)
        => Collect(IO.lift(() => new SceneChanges { Transforms = new(toSeq(dynamicObjectTransforms).Map(static moved => (moved.MeshInstanceId, moved.Transform)), tryAdd: false) }));

    protected override void ApplyDynamicLightChanges(List<Rhino.Geometry.Light> dynamicLightChanges)
        => Collect(
            from view in Scopes.Acquired(Calls.Maybe(GetQueueView))
            from copies in dynamicLightChanges.MapM(light => Copied(light, view))
            select new SceneChanges { DynamicLights = new(copies.Map(static copy => (copy.Id, copy)), tryAdd: false) });

    protected override void ApplyRenderSettingsChanges(RenderSettings rs)
        => Collect(from resolved in _environments.SwapIO(_ => Some(toHashMap(RenderEnvironments.Assigned(rs).Map(row => (row.Usage, Environment(row.Id))))))
                   from settings in use(() => new RenderSettings(rs))
                   select new SceneChanges { Settings = Some(settings) });

    protected override void ApplySkylightChanges(Rhino.Render.ChangeQueue.Skylight skylight)
        => Collect(IO.lift(() => new SceneChanges { Skylight = Some(new SceneSkylight(skylight.Enabled, skylight.UsesCustomEnvironment, skylight.ShadowIntensity)) }));

    protected override void ApplySunChanges(Rhino.Geometry.Light sun) => Collect(Scopes.Acquired(Calls.Copied(sun)).Map(static copy => new SceneChanges { Sun = Some(copy) }));

    protected override void ApplyLightChanges(List<Rhino.Render.ChangeQueue.Light> lightChanges)
        => Collect(
            from view in Scopes.Acquired(Calls.Maybe(GetQueueView))
            from rows in lightChanges.MapM(light => Copied(light, view))
            select new SceneChanges { Lights = new(rows, tryAdd: false) });

    private static IO<(Guid, Option<SceneLight>)> Copied(Rhino.Render.ChangeQueue.Light light, Option<ViewInfo> view)
        => light.ChangeType is Rhino.Render.ChangeQueue.Light.Event.Deleted
            ? IO.pure((light.Id, Option<SceneLight>.None))
            : from data in Calls.Of(() => light.Data)
              from copy in Copied(data, view)
              select (light.Id, Some(new SceneLight(copy, Conversions.Present(light.MaterialId))));

    private static IO<Rhino.Geometry.Light> Copied(Rhino.Geometry.Light light, Option<ViewInfo> view)
        => from copy in Scopes.Acquired(Calls.Copied(light))
           from converted in view.Filter(_ => copy.CoordinateSystem is CoordinateSystem.Camera).Traverse(held => IO.lift(() => WorldLight(copy, held))).As()
           select copy;

    private static Fin<Unit> WorldLight(Rhino.Geometry.Light light, ViewInfo view)
        => from placed in Fault.Unless(light.Transform(view.Viewport.GetXform(CoordinateSystem.Camera, CoordinateSystem.World)), RhinoReason.Declined, light.Id)
           from styled in Try.lift(() => light.LightStyle = light.LightStyle switch {
               LightStyle.CameraDirectional => LightStyle.WorldDirectional,
               LightStyle.CameraPoint => LightStyle.WorldPoint,
               LightStyle.CameraSpot => LightStyle.WorldSpot,
               var style => style,
           }).Run()
           select unit;

    protected override void ApplyMaterialChanges(List<Rhino.Render.ChangeQueue.Material> mats)
        => Collect(IO.lift(() => new SceneChanges { Materials = new(toSeq(mats).Map(static material => (material.MeshInstanceId, material.Id)), tryAdd: false) }));

    protected override void ApplyMeshChanges(Guid[] deleted, List<Rhino.Render.ChangeQueue.Mesh> added)
        => Collect(added.MapM(Copied).Map(meshes => new SceneChanges { Meshes = Changed(deleted, meshes) }));

    private static IO<(Guid, SceneMesh)> Copied(Rhino.Render.ChangeQueue.Mesh source)
        => from mesh in Scopes.Acquired(Calls.Copied(source.SingleMesh))
           from mappings in source.Mappings.MapM(Copied)
           from attributes in Scopes.Acquired(Calls.Maybe(() => source.Attributes?.Duplicate()))
           from original in Scopes.Acquired(Scopes.Acquired(Calls.Maybe(() => source.Object))
               .Bind(static held => held.Bind(static lent => Optional(lent.Geometry)).TraverseM(static lent => Calls.Of(lent.Duplicate)).As())
               .Bracket())
           select (source.Id(), new SceneMesh(mesh, mappings, source.OcsTransform, attributes, original) { Landmarks = MeshLandmarks.Of(mesh) });

    private static IO<TexturePlacement> Copied(MappingChannel channel)
        => Scopes.Acquired(Calls.Of(() => channel.Mapping)).Map(mapping => new TexturePlacement(channel.Channel, mapping) { Local = Some(channel.Local) });

    protected override void ApplyMeshInstanceChanges(List<uint> deleted, List<MeshInstance> addedOrChanged)
        => Collect(Scopes.Captured(() => toSeq(addedOrChanged).Map(Copied).Strict(),
                static rows => rows.Bind(static row => row.Instance.Attributes.ToSeq() + row.Instance.Ancestry.Choose(static ancestor => ancestor.ReferenceAttributes)))
            .Map(instances => new SceneChanges { Instances = Changed(deleted, instances) }));

    private static (uint Id, SceneInstance Instance) Copied(MeshInstance instance) {
        Option<ObjectAttributes> attributes = Optional(instance.ObjectAttributes);
        Seq<SceneAncestor> ancestry = toSeq(instance.Ancestry).Map(static record => {
            using (record)
                return new SceneAncestor(record.ReferenceId, record.DefinitionId, Optional(record.ReferenceAttributes?.Duplicate()), record.Transform);
        }).Strict();
        Guid owner = Conversions.Present(instance.RootId).IfNone(() => attributes.Map(static held => held.ObjectId).IfNone(instance.MeshId));
        return (instance.InstanceId, new SceneInstance(instance.MeshId, instance.MaterialId, instance.Transform, owner,
            Conversions.Unset((ancestry.Find(ancestor => ancestor.ReferenceId == owner).Bind(static ancestor => ancestor.ReferenceAttributes) | attributes).Map(static held => held.LayerIndex))) {
            ParentId = Conversions.Present(instance.ParentId),
            Attributes = attributes,
            Ancestry = ancestry,
        });
    }

    protected override void ApplyGroundPlaneChanges(Rhino.Render.ChangeQueue.GroundPlane gp)
        => Collect(IO.lift(() => new SceneChanges {
            Ground = Some(new SceneGround(gp.Enabled, gp.Altitude, gp.IsShadowOnly, gp.ShowUnderside, Conversions.Present(gp.MaterialId), gp.TextureScale, gp.TextureOffset, gp.TextureRotation)),
        }));

    protected override void ApplyClippingPlaneChanges(Guid[] deleted, List<ClippingPlane> addedOrModified) => Collect(Clipped(deleted, addedOrModified, Shown));

    protected override void ApplyDynamicClippingPlaneChanges(List<ClippingPlane> changed) => Collect(Clipped([], changed, plane => plane.ViewIds is [] || Shown(plane)));

    protected override void ApplyDisplayPipelineAttributesChanges(DisplayPipelineAttributes displayPipelineAttributes)
        => Collect(use(() => Copied(displayPipelineAttributes)).Map(static copy => new SceneChanges { Display = Some(copy) }));

    // --- [COLLECTION]

    [UnsafeAccessor(UnsafeAccessorKind.Constructor)]
    internal static extern DisplayPipelineAttributes Copied(DisplayPipelineAttributes source);

    private bool Shown(ClippingPlane plane) => _viewed.ForAll(viewed => plane.ViewIds.Contains(viewed.Viewport));

    private IO<SceneChanges> Clipped(Guid[] deleted, List<ClippingPlane> changed, Func<ClippingPlane, bool> clips)
        => changed.MapM(plane => plane.IsEnabled && clips(plane) ? Copied(plane).Map(clip => (plane.Id, Some(clip))) : IO.pure((plane.Id, Option<SceneClip>.None)))
            .Map(rows => new SceneChanges { ClippingPlanes = new(toSeq(deleted).Map(static id => (id, Option<SceneClip>.None)) + rows, tryAdd: false) });

    private IO<SceneClip> Copied(ClippingPlane plane)
        => Scopes.Acquired(Calls.Maybe(() => plane.Attributes?.Duplicate())).Map(attributes => {
            plane.GetClipParticipation(out IEnumerable<Guid> objects, out IEnumerable<int> layers, out bool exclusion);
            HashSet<int> listed = toHashSet(layers.Concat(_viewed.ToSeq().Bind(viewed => toSeq(layers)
                .Bind(index => Conversions.Rows(viewed.Document.Layers.FindIndex(index)?.GetChildren(allChildren: true))).Map(static layer => layer.Index))));
            return new SceneClip(plane.Plane, Conversions.Present(plane.DepthEnabled, plane.Depth), (plane.ParticipationListsEnabled, exclusion) switch {
                (false, _) => new ClipParticipation.Everything(),
                (true, false) => new ClipParticipation.Only(toHashSet(objects), listed),
                (true, true) => new ClipParticipation.Except(toHashSet(objects), listed),
            }) { Attributes = attributes };
        });

    private static HashMap<TKey, Option<T>> Changed<TKey, T>(IEnumerable<TKey> deleted, Seq<(TKey Id, T Row)> changed) where T : notnull
        => new(toSeq(deleted).Map(static id => (id, Option<T>.None)) + changed.Map(static held => (held.Id, Some(held.Row))), tryAdd: false);

    private void Collect(IO<SceneChanges> change, [CallerMemberName] string member = "")
        => ignore(Session.Run(Scopes.Transfer(static () => EnvIO.New(token: CancellationToken.None), scope =>
            from batch in change.Scoped(Some(scope))
            from prior in _batches.Exchange(held => held.Map(state => state with { Collecting = state.Collecting.Combine(batch), Held = state.Held.Add(scope) }))
            from closed in when(prior.IsNone, IO.lift(scope.Dispose)).As()
            select unit).Uninterrupted, member));

    // --- [NOTICES]

    protected override void NotifyBeginUpdates() => ignore(Session.Run(Signal));

    protected override void NotifyEndUpdates() => ignore(Session.Run(Drain(environments: true)));

    protected override void NotifyDynamicUpdatesAreAvailable() => ignore(Session.Run(Drain(environments: false)));

    // --- [POLICIES]

    protected override BakingFunctions BakeFor() => _policy.Bake.IfNone(base.BakeFor);

    protected override int BakingSize(RhinoObject ro, RenderMaterial material, TextureType type)
        => _policy.BakingSize
            .Bind(size => Session.Run(size(Optional(ro), Optional(material), type)).ToOption())
            .IfNone(() => base.BakingSize(ro, material, type));

    protected override bool ProvideOriginalObject() => _policy.OriginalObjects;

    // --- [CLEANUP]

    protected override void Dispose(bool isDisposing)
        => ignore(Session.Run(
            from prior in _batches.Exchange(static _ => None)
            from released in Calls.Each(
                IO.lift(() => base.Dispose(isDisposing)).Cons(prior.ToSeq().Bind(static current => current.Held + current.Published).Map(static scope => IO.lift(scope.Dispose))))
            select unit));
}
