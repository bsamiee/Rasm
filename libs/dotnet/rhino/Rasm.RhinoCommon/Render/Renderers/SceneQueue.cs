using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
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

public sealed record QueuePolicy(bool RespectDisplayAttributes, bool NotifyChanges) {
    public bool OriginalObjects { get; init; }
    public Option<ChangeQueue.BakingFunctions> Bake { get; init; }

    [Description("Pixels a texture is baked at, told the object and the material that wear it")]
    public Option<Func<Option<RhinoObject>, Option<RenderMaterial>, TextureType, IO<int>>> BakingSize { get; init; }

    internal Func<ViewInfo, uint> Frame { get; init; } = static _ => 0u;

    [Description("A viewport follows its display mode, and the model while it is live. A window renders the model as it is")]
    public static QueuePolicy Of(RenderTarget target)
        => new(RespectDisplayAttributes: target is RenderTarget.Viewport, NotifyChanges: target is RenderTarget.Viewport { ForCapture: false });
}

public sealed class SceneQueue : ChangeQueue {
    private sealed record Batches(SceneChanges Collecting, Seq<EnvIO> Held, SceneChanges Pending, Seq<EnvIO> Published, Seq<IO<Unit>> Handed,
        HashMap<RenderSettings.EnvironmentUsage, Option<SceneEnvironment>> Environments, HashSet<Guid> Clipping) {
        internal static Batches Empty { get; } = new(SceneChanges.None, [], SceneChanges.None, [], [], [], []);

        internal Batches Publish(Option<IO<Unit>> handed) {
            SceneChanges stated = Collecting with {
                Environments = Collecting.Environments.Filter((usage, environment) => Environments.Find(usage).Bind(identity) != environment),
                ClippingPlanes = Collecting.ClippingPlanes.Filter((plane, clip) => clip.IsSome || Clipping.Contains(plane)),
            };
            return new(SceneChanges.None, [], Pending.Combine(stated), Published + Held, Handed + handed.ToSeq(), Environments.AddOrUpdateRange(stated.Environments.AsIterable()),
                stated.ClippingPlanes.AsIterable().Fold(Clipping, static (held, row) => row.Value.IsSome ? held.TryAdd(row.Key) : held.Remove(row.Key)));
        }
    }

    private readonly QueuePolicy _policy;
    private readonly Option<IO<Unit>> _wake;
    private readonly Option<(RhinoDoc Document, Guid Viewport)> _viewed;
    private readonly Ref<Option<Batches>> _batches = Ref(Some(Batches.Empty));
    private readonly Atom<Option<Func<SceneChanges, IO<IO<Unit>>>>> _reading = Atom(Option<Func<SceneChanges, IO<IO<Unit>>>>.None);

    private SceneQueue(Guid plugIn, RhinoDoc doc, ViewInfo view, QueuePolicy policy, Option<DisplayPipelineAttributes> attributes, Option<IO<Unit>> wake)
        : base(plugIn, doc.RuntimeSerialNumber, view, attributes.ValueUnsafe(), policy.RespectDisplayAttributes, policy.NotifyChanges)
        => (_policy, _wake, _viewed) = (policy, wake, Some((doc, view.Viewport.Id)));

    private SceneQueue(Guid plugIn, CreatePreviewEventArgs request, QueuePolicy policy, Option<IO<Unit>> wake) : base(plugIn, request) => (_policy, _wake) = (policy, wake);

    [Description("Reads a document as a view shows it, until the scope ends. `wake` runs whenever changes can be taken")]
    public static IO<SceneQueue> Of(RhinoDoc doc, ViewInfo view, QueuePolicy policy, Option<DisplayPipelineAttributes> attributes = default, Option<IO<Unit>> wake = default)
        => from product in IO.lift(static () => Session.Product)
           from queue in use(() => new SceneQueue(product, doc, view, policy, attributes, wake), static held => IO.lift(held.Dispose).OnMainThread)
           from changed in when(policy.NotifyChanges,
               (Contents.Changes.In(doc).Choose(static change => Conversions.Present(change.Kind is RenderContentKind.Environment, unit))
                   + RenderEvents.EnvironmentChosen.In(doc).Signal())
               .PerTurn().Within(_ => queue.Rehashed(doc) >> queue.Drain)).As()
           select queue;

    [Description("Reads the scene of a preview Rhino asks a renderer for")]
    public static IO<SceneQueue> Of(CreatePreviewEventArgs request, QueuePolicy policy, Option<IO<Unit>> wake = default)
        => IO.lift(static () => Session.Product).Bind(product => use(() => new SceneQueue(product, request, policy, wake)));

    // --- [BATCHES]

    public IO<Unit> World => IO.lift(() => CreateWorld(bFlushWhenReady: false)) >> Drain;

    internal bool HasChanges => _batches.Value.Exists(static current => !current.Pending.IsEmpty);

    public IO<SceneChanges> Take
        => (from prior in _batches.Exchange(static held => held.Map(static current => current with { Pending = SceneChanges.None, Published = [], Handed = [] }))
            from taken in IO.lift(prior.ToFin(Errors.Cancelled))
            from owned in Scopes.Acquired(IO.pure(taken.Published))
            from handed in taken.Handed.IterM(static hand => hand)
            select taken.Pending).Uninterrupted;

    [Description("""
        Reads what changes name, as the content behind a hash, on Rhino's thread: at once for those that wait, and from then on before any other can be taken.
        It answers what hands the reading over, which runs as its changes are taken. A pass takes no turn on that thread, as Rhino holds it until a capture has its picture
        """)]
    public IO<Unit> Reads(Func<SceneChanges, IO<IO<Unit>>> read)
        => (from kept in _reading.SwapIO(_ => Some(read))
            from waiting in IO.lift(() => _batches.Value.ToFin(Errors.Cancelled))
            from handed in read(waiting.Pending)
            from stored in _batches.Exchange(held => held.Map(current => current with { Handed = current.Handed.Add(handed) }))
            select unit).OnMainThread;

    private IO<Unit> Drain
        => from flushed in IO.lift(Flush)
           from handed in IO.lift(() => from read in _reading.Value from current in _batches.Value select read(current.Collecting)).Bind(static reading => reading.Traverse(static held => held).As())
           from published in _batches.Exchange(held => held.Map(current => current.Publish(handed)))
           from woken in Signal
           select unit;

    private IO<Unit> Rehashed(RhinoDoc doc)
        => from live in IO.lift(() => _batches.Value.Map(static current => current.Environments).IfNone([]).Map(row => row.Map(environment =>
               Optional(doc.RenderEnvironments.Find(environment.Id)).Map(content => environment with { RenderHash = content.RenderHash }).IfNone(environment))))
           from stated in _batches.Exchange(held => held.Map(current => current with { Collecting = new SceneChanges { Environments = live }.Combine(current.Collecting) }))
           select unit;

    private Option<SceneEnvironment> Environment(Guid id)
        => Conversions.Present(id).Bind(instance => Optional(EnvironmentFromOriginalInstanceId(instance)).Map(content => new SceneEnvironment(instance, content.RenderHash)));

    private IO<Unit> Signal => _wake.IfNone(unitIO);

    // --- [CONTENT]

    [Description("Content by the hash a material, a light, the ground or an environment names")]
    public IO<(Option<RenderMaterial> Material, Option<RenderTexture> Texture, Option<RenderEnvironment> Environment)> Content(uint hash)
        => IO.lift(() => (Optional(MaterialFromId(hash)), Optional(TextureForId(hash)), Optional(EnvironmentForid(hash))));

    [Description("Content by its id in the document")]
    public IO<(Option<RenderMaterial> Material, Option<RenderTexture> Texture, Option<RenderEnvironment> Environment)> Content(Guid id)
        => from original in IO.lift(() => _viewed.Bind(viewed => Optional(RenderContent.FromId(viewed.Document, id))))
           from found in IO.lift(() => (
               Optional(MaterialFromOriginalInstanceId(id)) | original.Bind(static held => Optional(held as RenderMaterial)),
               Optional(TextureFromOriginalInstanceId(id)) | original.Bind(static held => Optional(held as RenderTexture)),
               Optional(EnvironmentFromOriginalInstanceId(id)) | original.Bind(static held => Optional(held as RenderEnvironment))))
           select found;

    [Description("Contents of the document behind a hash")]
    public IO<Seq<Guid>> Users(uint hash)
        => IO.lift(() => (Conversions.Rows(OriginalInstanceIdsFromMaterialId(hash))
                + Conversions.Rows(OriginalInstanceIdsFromTextureId(hash))
                + Conversions.Rows(OriginalInstanceIdsFromEnvironmentId(hash)))
            .Distinct());

    // --- [CHANGES]

    protected override void ApplyViewChange(ViewInfo viewInfo)
        => Collect(IO.lift(() => _viewed.Traverse(viewed => CameraView.Of(viewInfo, viewed.Document).Map(camera => (Camera: camera, Frame: _policy.Frame(viewInfo)))).As())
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
        => Collect(from settings in use(() => new RenderSettings(rs))
                   from assigned in IO.lift(() => toHashMap(RenderEnvironments.Assigned(rs).Map(row => (row.Usage, Environment(row.Id)))))
                   select new SceneChanges { Settings = Some(settings), Environments = assigned });

    protected override void ApplySkylightChanges(Rhino.Render.ChangeQueue.Skylight skylight)
        => Collect(IO.lift(() => new SceneChanges { Skylight = Some(new SceneSkylight(skylight.Enabled, skylight.UsesCustomEnvironment, skylight.ShadowIntensity)) }));

    protected override void ApplySunChanges(Rhino.Geometry.Light sun) => Collect(Scopes.Acquired(Calls.Copied(sun)).Map(static copy => new SceneChanges { Sun = Some(copy) }));

    protected override void ApplyLightChanges(List<Rhino.Render.ChangeQueue.Light> lightChanges)
        => Collect(
            from view in Scopes.Acquired(Calls.Maybe(GetQueueView))
            from rows in lightChanges.MapM(light => Copied(light, view))
            select new SceneChanges { Lights = new(rows, tryAdd: false) });

    private static IO<(Guid, Option<(Rhino.Geometry.Light Light, Option<uint> MaterialId)>)> Copied(Rhino.Render.ChangeQueue.Light light, Option<ViewInfo> view)
        => light.ChangeType is Rhino.Render.ChangeQueue.Light.Event.Deleted
            ? IO.pure((light.Id, Option<(Rhino.Geometry.Light, Option<uint>)>.None))
            : from data in Calls.Of(() => light.Data)
              from copy in Copied(data, view)
              select (light.Id, Some((copy, Conversions.Present(light.MaterialId))));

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
                static rows => rows.Bind(static Seq<IDisposable> (row) => [.. row.Instance.Attributes.ToSeq(), .. row.Instance.Ancestry]))
            .Map(instances => new SceneChanges { Instances = Changed(deleted, instances) }));

    private static (uint Id, SceneInstance Instance) Copied(MeshInstance instance) {
        Option<ObjectAttributes> attributes = Optional(instance.ObjectAttributes);
        Seq<MeshInstance.AncestryRecord> ancestry = toSeq(instance.Ancestry);
        Guid owner = Conversions.Present(instance.RootId).IfNone(() => attributes.Map(static held => held.ObjectId).IfNone(instance.MeshId));
        return (instance.InstanceId, new SceneInstance(instance.MeshId, instance.MaterialId, instance.Transform, owner,
            Conversions.Unset(ancestry.Find(ancestor => ancestor.ReferenceId == owner).Map(static ancestor => ancestor.ReferenceAttributes.LayerIndex)
                || attributes.Map(static held => held.LayerIndex))) {
            ParentId = Conversions.Present(instance.ParentId),
            Whole = (ancestry.Map(static outer => outer.ReferenceId).Strict(), attributes.Map(static held => held.ObjectId).IfNone(instance.MeshId)),
            Attributes = attributes,
            Ancestry = ancestry,
        });
    }

    protected override void ApplyGroundPlaneChanges(Rhino.Render.ChangeQueue.GroundPlane gp)
        => Collect(IO.lift(() => new SceneChanges {
            Ground = Some(new SceneGround(gp.Enabled, gp.Altitude, gp.IsShadowOnly, gp.ShowUnderside, Conversions.Present(gp.MaterialId), gp.TextureScale, gp.TextureOffset, gp.TextureRotation)),
        }));

    protected override void ApplyClippingPlaneChanges(Guid[] deleted, List<ClippingPlane> addedOrModified) => Collect(Clipped(deleted, addedOrModified, Shown));

    protected override void ApplyDynamicClippingPlaneChanges(List<ClippingPlane> changed) => Collect(Clipped([], changed, plane => plane.ViewIds is []
        ? _batches.Value.Exists(current => current.Clipping.Contains(plane.Id))
        : Shown(plane)));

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

    protected override void NotifyEndUpdates() => ignore(Session.Run(Drain));

    protected override void NotifyDynamicUpdatesAreAvailable() => ignore(Session.Run(Drain));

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
