using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Lighting;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.ChangeQueue;

namespace Rasm.RhinoCommon.Render.Renderers;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union SceneContentId(uint, Guid);

public sealed record FeedPolicy(bool RespectDisplayAttributes, bool NotifyChanges) {
    public static FeedPolicy Viewport { get; } = new(RespectDisplayAttributes: true, NotifyChanges: true);
    public static FeedPolicy Render { get; } = new(RespectDisplayAttributes: false, NotifyChanges: false);
    public bool OriginalObjects { get; init; }
    public Option<ChangeQueue.BakingFunctions> Bake { get; init; }
    public Option<Func<Option<RhinoObject>, Option<RenderMaterial>, TextureType, IO<int>>> BakingSize { get; init; }
}

public closed record FeedSource {
    public sealed record Document(RhinoDoc Value, ViewInfo View, Option<DisplayPipelineAttributes> Attributes = default) : FeedSource;
    public sealed record Preview(CreatePreviewEventArgs Request) : FeedSource;
}

public sealed class SceneFeed : ChangeQueue {
    private sealed record Batches(SceneBatch Collecting, Seq<EnvIO> Held, SceneBatch Pending, Seq<EnvIO> Published,
        HashMap<RenderSettings.EnvironmentUsage, Option<SceneEnvironment>> Environments) {
        internal Batches Publish(Option<HashMap<RenderSettings.EnvironmentUsage, Option<SceneEnvironment>>> snapshot) {
            HashMap<RenderSettings.EnvironmentUsage, Option<SceneEnvironment>> changed = snapshot
                .Map(current => current.Filter((usage, environment) => Environments.Find(usage).Bind(identity) != environment))
                .IfNone(HashMap<RenderSettings.EnvironmentUsage, Option<SceneEnvironment>>());
            return new(SceneBatch.Unchanged, [], Pending.Combine(Collecting with { Environments = changed }), Published + Held, snapshot.IfNone(Environments));
        }
    }

    private readonly FeedPolicy _policy;
    private readonly Option<IO<Unit>> _wake;
    private readonly Func<Guid, Option<RenderContent>> _original;
    private readonly Ref<Option<Batches>> _batches = Ref(Some(new Batches(SceneBatch.Unchanged, [], SceneBatch.Unchanged, [], [])));
    private readonly Atom<Option<HashMap<RenderSettings.EnvironmentUsage, Option<SceneEnvironment>>>> _environments =
        Atom(Option<HashMap<RenderSettings.EnvironmentUsage, Option<SceneEnvironment>>>.None);

    private SceneFeed(Guid plugIn, FeedSource.Document source, FeedPolicy policy, Option<IO<Unit>> wake)
        : base(plugIn, source.Value.RuntimeSerialNumber, source.View, source.Attributes.ValueUnsafe(), policy.RespectDisplayAttributes, policy.NotifyChanges)
        => (_policy, _wake, _original) = (policy, wake, instance => Optional(RenderContent.FromId(source.Value, instance)));

    private SceneFeed(Guid plugIn, FeedSource.Preview source, FeedPolicy policy, Option<IO<Unit>> wake) : base(plugIn, source.Request)
        => (_policy, _wake, _original) = (policy, wake, static _ => None);

    public static IO<SceneFeed> Of(FeedSource source, FeedPolicy policy, Option<IO<Unit>> wake = default)
        => from product in IO.lift(static () => Session.Product)
           from feed in use(() => source switch {
               FeedSource.Document document => new SceneFeed(product, document, policy, wake),
               FeedSource.Preview preview => new SceneFeed(product, preview, policy, wake),
           })
           from changed in source switch {
               FeedSource.Document { Value: var doc } when policy.NotifyChanges =>
                   ContentEvent.Family.Of<ContentEvent.Changed>().In(doc)
                       .Choose(static change => Optional(change.Content as RenderEnvironment ?? change.Content.TopLevelParent as RenderEnvironment))
                       .Within(feed.Rehashed)
                   >> (ContentEvent.Family.Of<ContentEvent.Changed>().In(doc)
                    .Choose(static change => Conversions.Present(change.Content is RenderEnvironment || change.Content.TopLevelParent is RenderEnvironment, unit))
                    + ContentEvent.Family.Of<ContentEvent.EnvironmentChosen>().In(doc).Signal())
                   .PerTurn().Within(_ => feed.Drain(environments: true)),
               FeedSource.Document or FeedSource.Preview => unitIO,
           }
           select feed;

    // --- [BATCHES]

    public IO<Unit> World => IO.lift(() => CreateWorld(bFlushWhenReady: false)) >> Drain(environments: true);

    public IO<SceneBatch> Take
        => (from prior in _batches.Exchange(static held => held.Map(static current => current with { Pending = SceneBatch.Unchanged, Published = [] }))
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
            Guid instance => _original(instance) switch {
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

    protected override void ApplyViewChange(ViewInfo viewInfo) => Collect(use(() => new ViewportInfo(viewInfo.Viewport)).Map(static view => new SceneBatch { View = Some(view) }));

    protected override void ApplyLinearWorkflowChanges(LinearWorkflow lw) => Collect(use(() => new LinearWorkflow(lw)).Map(static workflow => new SceneBatch { Workflow = Some(workflow) }));

    protected override void ApplyDynamicObjectTransforms(List<DynamicObjectTransform> dynamicObjectTransforms)
        => Collect(IO.lift(() => new SceneBatch { Transforms = new(toSeq(dynamicObjectTransforms).Map(static moved => (moved.MeshInstanceId, moved.Transform)), tryAdd: false) }));

    protected override void ApplyDynamicLightChanges(List<Rhino.Geometry.Light> dynamicLightChanges)
        => Collect(
            from view in Scopes.Acquired(Calls.Maybe(GetQueueView))
            from copies in dynamicLightChanges.MapM(light => Copied(light, view))
            select new SceneBatch { DynamicLights = new(copies.Map(static copy => (copy.Id, copy)), tryAdd: false) });

    protected override void ApplyRenderSettingsChanges(RenderSettings rs)
        => Collect(from resolved in _environments.SwapIO(_ => Some(toHashMap(RenderEnvironments.Assigned(rs).Map(row => (row.Usage, Environment(row.Id))))))
                   from settings in use(() => new RenderSettings(rs))
                   select new SceneBatch { Settings = Some(settings) });

    protected override void ApplySkylightChanges(Rhino.Render.ChangeQueue.Skylight skylight)
        => Collect(IO.lift(() => new SceneBatch { Skylight = Some(new SceneSkylight(skylight.Enabled, skylight.UsesCustomEnvironment, skylight.ShadowIntensity)) }));

    protected override void ApplySunChanges(Rhino.Geometry.Light sun) => Collect(Scopes.Acquired(Calls.Copied(sun)).Map(static copy => new SceneBatch { Sun = Some(copy) }));

    protected override void ApplyLightChanges(List<Rhino.Render.ChangeQueue.Light> lightChanges)
        => Collect(
            from view in Scopes.Acquired(Calls.Maybe(GetQueueView))
            from rows in lightChanges.MapM(light => Copied(light, view))
            select new SceneBatch { Lights = new(rows, tryAdd: false) });

    private static IO<(Guid, SceneChange<(Rhino.Geometry.Light Light, Option<uint> MaterialId)>)> Copied(Rhino.Render.ChangeQueue.Light light, Option<ViewInfo> view)
        => light.ChangeType is Rhino.Render.ChangeQueue.Light.Event.Deleted
            ? IO.pure<(Guid, SceneChange<(Rhino.Geometry.Light, Option<uint>)>)>((light.Id, new SceneChange<(Rhino.Geometry.Light, Option<uint>)>.Deleted()))
            : from data in Calls.Of(() => light.Data)
              from copy in Copied(data, view)
              select (light.Id, (SceneChange<(Rhino.Geometry.Light, Option<uint>)>)new SceneChange<(Rhino.Geometry.Light, Option<uint>)>.Written((copy, Conversions.Present(light.MaterialId))));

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
        => Collect(IO.lift(() => new SceneBatch { Materials = new(toSeq(mats).Map(static material => (material.MeshInstanceId, material.Id)), tryAdd: false) }));

    protected override void ApplyMeshChanges(Guid[] deleted, List<Rhino.Render.ChangeQueue.Mesh> added)
        => Collect(added.MapM(Copied).Map(meshes => new SceneBatch { Meshes = Changed(deleted, meshes) }));

    private static IO<(Guid, SceneMesh)> Copied(Rhino.Render.ChangeQueue.Mesh source)
        => from mesh in Scopes.Acquired(Calls.Copied(source.SingleMesh))
           from mappings in source.Mappings.MapM(Copied)
           from attributes in Scopes.Acquired(Calls.Maybe(() => source.Attributes?.Duplicate()))
           from original in Scopes.Acquired(Scopes.Acquired(Calls.Maybe(() => source.Object))
               .Bind(static held => held.Bind(static lent => Optional(lent.Geometry)).TraverseM(static lent => Calls.Of(lent.Duplicate)).As())
               .Bracket())
           select (source.Id(), new SceneMesh(Seq(mesh), mappings, source.OcsTransform, attributes, original));

    private static IO<TexturePlacement> Copied(MappingChannel channel)
        => Scopes.Acquired(Calls.Of(() => channel.Mapping)).Map(mapping => new TexturePlacement(channel.Channel, mapping) { Local = Some(channel.Local) });

    protected override void ApplyMeshInstanceChanges(List<uint> deleted, List<MeshInstance> addedOrChanged)
        => Collect(addedOrChanged.MapM(Copied).Map(instances => new SceneBatch { Instances = Changed(deleted, instances) }));

    private static IO<(uint, SceneInstance)> Copied(MeshInstance instance)
        => from attributes in Scopes.Acquired(Calls.Maybe(() => instance.ObjectAttributes))
           from ancestry in instance.Ancestry.MapM(static record =>
               Scopes.Acquired(Calls.Maybe(() => record.ReferenceAttributes?.Duplicate())).Map(copied => new SceneAncestor(record.ReferenceId, record.DefinitionId, copied, record.Transform))
                   .Ensuring(IO.lift(record.Dispose)))
           select (instance.InstanceId, new SceneInstance(
               instance.MeshId, instance.MaterialId, instance.Transform, Conversions.Present(instance.RootId), Conversions.Present(instance.ParentId)) {
               Attributes = attributes,
               Ancestry = ancestry,
           });

    protected override void ApplyGroundPlaneChanges(Rhino.Render.ChangeQueue.GroundPlane gp)
        => Collect(IO.lift(() => new SceneBatch {
            Ground = Some(new SceneGround(gp.Enabled, gp.Altitude, gp.IsShadowOnly, gp.ShowUnderside, Conversions.Present(gp.MaterialId), gp.TextureScale, gp.TextureOffset, gp.TextureRotation)),
        }));

    protected override void ApplyClippingPlaneChanges(Guid[] deleted, List<ClippingPlane> addedOrModified) => Collect(Clipped(deleted, addedOrModified));

    protected override void ApplyDynamicClippingPlaneChanges(List<ClippingPlane> changed) => Collect(Clipped([], changed));

    protected override void ApplyDisplayPipelineAttributesChanges(DisplayPipelineAttributes displayPipelineAttributes)
        => Collect(use(() => Copied(displayPipelineAttributes)).Map(static copy => new SceneBatch { Display = Some(copy) }));

    // --- [COLLECTION]

    [UnsafeAccessor(UnsafeAccessorKind.Constructor)]
    internal static extern DisplayPipelineAttributes Copied(DisplayPipelineAttributes source);

    private static IO<SceneBatch> Clipped(Guid[] deleted, List<ClippingPlane> changed)
        => changed.MapM(static plane => Scopes.Acquired(Calls.Maybe(() => plane.Attributes?.Duplicate()))
                .Map(attributes => (plane.Id, new SceneClip(plane.IsEnabled, plane.Plane, toSeq(plane.ViewIds), attributes))))
            .Map(clips => new SceneBatch { ClippingPlanes = Changed(deleted, clips) });

    private static HashMap<TKey, SceneChange<T>> Changed<TKey, T>(IEnumerable<TKey> deleted, Seq<(TKey Id, T Row)> changed) where T : notnull
        => new(toSeq(deleted).Map<(TKey, SceneChange<T>)>(static id => (id, new SceneChange<T>.Deleted()))
            .Concat(changed.Map<(TKey, SceneChange<T>)>(static held => (held.Id, new SceneChange<T>.Written(held.Row)))), tryAdd: false);

    private void Collect(IO<SceneBatch> change, [CallerMemberName] string member = "")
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
