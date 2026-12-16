using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.ChangeQueue;

namespace Rasm.RhinoCommon.Render.Engines;

// --- [MODELS] --------------------------------------------------------------------------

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

public sealed record SceneContent(Option<RenderMaterial> Material, Option<RenderTexture> Texture, Option<RenderEnvironment> Environment);

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class SceneFeed : ChangeQueue {

    // --- [STATE]

    private readonly FeedPolicy _policy;
    private readonly Option<IO<Unit>> _wake;
    private readonly Ref<Option<Batches>> _batches = Ref(Some(new Batches(SceneBatch.Unchanged, [], SceneBatch.Unchanged, [])));
    private readonly Ref<HashMap<RenderSettings.EnvironmentUsage, Option<(Guid Id, uint Hash)>>> _surroundings = Ref(HashMap<RenderSettings.EnvironmentUsage, Option<(Guid Id, uint Hash)>>());

    private SceneFeed(Guid plugIn, FeedSource.Document source, FeedPolicy policy, Option<IO<Unit>> wake)
        : base(plugIn, source.Value.RuntimeSerialNumber, source.View, source.Attributes.ValueUnsafe(), policy.RespectDisplayAttributes, policy.NotifyChanges)
        => (_policy, _wake) = (policy, wake);

    private SceneFeed(Guid plugIn, FeedSource.Preview source, FeedPolicy policy, Option<IO<Unit>> wake) : base(plugIn, source.Request) => (_policy, _wake) = (policy, wake);

    public static IO<SceneFeed> Of(FeedSource source, FeedPolicy policy, Option<IO<Unit>> wake = default)
        => IO.lift(Session.PlugIn).Bind(plugIn => use(() => source switch {
            FeedSource.Document document => new SceneFeed(plugIn.Id, document, policy, wake),
            FeedSource.Preview preview => new SceneFeed(plugIn.Id, preview, policy, wake),
        }));

    private sealed record Batches(SceneBatch Collecting, Seq<EnvIO> Held, SceneBatch Pending, Seq<EnvIO> Published);

    // --- [FEED]

    public IO<Unit> World => IO.lift(() => CreateWorld(bFlushWhenReady: false)) >> Drain;

    public IO<SceneBatch> Take
        => from prior in _batches.Exchange(static held => held.Map(static current => current with { Pending = SceneBatch.Unchanged, Published = [] }))
           from taken in IO.lift(prior.ToFin(Errors.Cancelled))
           from owned in Products.Acquired(IO.pure(taken.Published))
           select taken.Pending;

    private IO<Unit> Drain
        => from flushed in IO.lift(Flush)
           from surrounded in Surrounded
           from published in atomicIO(() => _batches.Swap(held => held.Map(current =>
               new Batches(SceneBatch.Unchanged, [], current.Pending.Combine(current.Collecting.Combine(surrounded)), current.Published + current.Held))))
           from woken in Signal
           select unit;

    private IO<Unit> Signal => _wake.Traverse(static signal => signal).As().Map(static _ => unit);

    protected override void Dispose(bool isDisposing)
        => ignore(Session.Run(
            from prior in _batches.Exchange(static _ => None)
            from released in Products.Each(
                IO.lift(() => base.Dispose(isDisposing)).Cons(prior.ToSeq().Bind(static current => current.Held + current.Published).Map(static scope => IO.lift(scope.Dispose))))
            select unit));

    // --- [CONTENT]

    public IO<SceneContent> Content(SceneContentId id)
        => IO.lift(() => id switch {
            uint crc => new SceneContent(Optional(MaterialFromId(crc)), Optional(TextureForId(crc)), Optional(EnvironmentForid(crc))),
            Guid instance => new SceneContent(
                Optional(MaterialFromOriginalInstanceId(instance)), Optional(TextureFromOriginalInstanceId(instance)), Optional(EnvironmentFromOriginalInstanceId(instance))),
        });

    public IO<Seq<Guid>> Users(uint content)
        => IO.lift(() => (Conversions.Rows(OriginalInstanceIdsFromMaterialId(content))
                + Conversions.Rows(OriginalInstanceIdsFromTextureId(content))
                + Conversions.Rows(OriginalInstanceIdsFromEnvironmentId(content)))
            .Distinct());

    // --- [CHANGES]

    private static readonly Seq<RenderSettings.EnvironmentUsage> s_usages = toSeq(Enum.GetValues<RenderSettings.EnvironmentUsage>());

    private IO<SceneBatch> Surrounded
        => from settings in IO.lift(() => Optional(GetQueueRenderSettings()))
           let seen = toHashMap(settings.ToSeq().Bind(held => s_usages.Map(usage => (usage, Conversions.Present(held.RenderEnvironmentId(usage, RenderSettings.EnvironmentPurpose.ForRendering))
               .Map(id => (Id: id, Hash: Optional(EnvironmentFromOriginalInstanceId(id)).Map(static environment => environment.RenderHash).IfNone(0u)))))))
           from prior in _surroundings.Exchange(_ => seen)
           select new SceneBatch { Environments = seen.Filter((usage, now) => prior.Find(usage) != Some(now)).Map(static now => now.Map(static held => held.Id)) };

    protected override void ApplyViewChange(ViewInfo viewInfo) => Collect(use(() => new ViewportInfo(viewInfo.Viewport)).Map(static view => new SceneBatch { View = Some(view) }));

    protected override void ApplyLinearWorkflowChanges(LinearWorkflow lw)
        => Collect(use(() => new LinearWorkflow(lw)).Map(static workflow => new SceneBatch { Workflow = Some(workflow) }));

    protected override void ApplyDynamicObjectTransforms(List<DynamicObjectTransform> dynamicObjectTransforms)
        => Collect(IO.lift(() => new SceneBatch { Transforms = new(toSeq(dynamicObjectTransforms).Map(static moved => (moved.MeshInstanceId, moved.Transform)), tryAdd: false) }));

    protected override void ApplyDynamicLightChanges(List<Rhino.Geometry.Light> dynamicLightChanges)
        => Collect(toSeq(dynamicLightChanges).MapM(static lent => Products.Copied(lent))
            .Map(static copies => new SceneBatch { DynamicLights = new(copies.Map(static copy => (copy.Id, copy)), tryAdd: false) }));

    protected override void ApplyRenderSettingsChanges(RenderSettings rs)
        => Collect(use(() => new RenderSettings(rs)).Map(static settings => new SceneBatch { Settings = Some(settings) }));

    protected override void ApplySkylightChanges(Rhino.Render.ChangeQueue.Skylight skylight)
        => Collect(IO.lift(() => new SceneBatch { Skylight = Some(new SceneSkylight(skylight.Enabled, skylight.UsesCustomEnvironment, skylight.ShadowIntensity)) }));

    protected override void ApplySunChanges(Rhino.Geometry.Light sun) => Collect(Products.Copied(sun).Map(static copy => new SceneBatch { Sun = Some(copy) }));

    protected override void ApplyLightChanges(List<Rhino.Render.ChangeQueue.Light> lightChanges)
        => Collect(
            from view in Products.Acquired(Products.Maybe(GetQueueView))
            from rows in toSeq(lightChanges).MapM(light => light.ChangeType is Rhino.Render.ChangeQueue.Light.Event.Deleted
                ? IO.pure<(Guid, SceneChange<SceneLight>)>((light.Id, new SceneChange<SceneLight>.Deleted()))
                : from data in Products.Of(() => light.Data)
                  from converted in IO.lift(() => view.Filter(_ => data.CoordinateSystem is CoordinateSystem.Camera).Iter(held => ConvertCameraBasedLightToWorld(this, light, held)))
                  from copy in Products.Copied(data)
                  select (light.Id, (SceneChange<SceneLight>)new SceneChange<SceneLight>.Written(new SceneLight(copy, Conversions.Present(light.MaterialId)))))
            select new SceneBatch { Lights = new(rows, tryAdd: false) });

    protected override void ApplyMaterialChanges(List<Rhino.Render.ChangeQueue.Material> mats)
        => Collect(IO.lift(() => new SceneBatch { Materials = new(toSeq(mats).Map(static material => (material.MeshInstanceId, material.Id)), tryAdd: false) }));

    protected override void ApplyMeshChanges(Guid[] deleted, List<Rhino.Render.ChangeQueue.Mesh> added)
        => Collect(toSeq(added).MapM(static source =>
                from meshes in toSeq(source.GetMeshes()).MapM(static lent => Products.Copied(lent))
                from mappings in toSeq(source.Mappings).MapM(static channel =>
                    from mapping in Products.Acquired(Products.Of(() => channel.Mapping))
                    from shape in TextureShape.Of(mapping)
                    select new TexturePlacement(channel.Channel, shape) { Local = Some(channel.Local) })
                from attributes in Products.Acquired(Products.Maybe(() => source.Attributes?.Duplicate()))
                from original in Products.Acquired(Products.Acquired(Products.Maybe(() => source.Object))
                    .Bind(static held => held.Bind(static lent => Optional(lent.Geometry)).TraverseM(static lent => Products.Of(lent.Duplicate)).As())
                    .Bracket())
                select (source.Id(), new SceneMesh(meshes, mappings, source.OcsTransform, attributes, original)))
            .Map(meshes => new SceneBatch { Meshes = Changed(deleted, meshes) }));

    protected override void ApplyMeshInstanceChanges(List<uint> deleted, List<MeshInstance> addedOrChanged)
        => Collect(toSeq(addedOrChanged).MapM(static instance =>
                from attributes in Products.Acquired(Products.Maybe(() => instance.ObjectAttributes))
                from ancestry in toSeq(instance.Ancestry).MapM(static record =>
                    Products.Acquired(Products.Maybe(() => record.ReferenceAttributes?.Duplicate())).Map(copied => new SceneAncestor(record.ReferenceId, record.DefinitionId, copied, record.Transform))
                        .Ensuring(IO.lift(record.Dispose)))
                select (instance.InstanceId, new SceneInstance(
                    instance.MeshId, instance.MaterialId, instance.Transform, Conversions.Present(instance.RootId), Conversions.Present(instance.ParentId)) {
                    Attributes = attributes,
                    Ancestry = ancestry,
                }))
            .Map(instances => new SceneBatch { Instances = Changed(deleted, instances) }));

    protected override void ApplyGroundPlaneChanges(Rhino.Render.ChangeQueue.GroundPlane gp)
        => Collect(IO.lift(() => new SceneBatch {
            Ground = Some(new SceneGround(gp.Enabled, gp.Altitude, gp.IsShadowOnly, gp.ShowUnderside, Conversions.Present(gp.MaterialId), gp.TextureScale, gp.TextureOffset, gp.TextureRotation)),
        }));

    protected override void ApplyClippingPlaneChanges(Guid[] deleted, List<ClippingPlane> addedOrModified) => Collect(Clipped(deleted, addedOrModified));

    protected override void ApplyDynamicClippingPlaneChanges(List<ClippingPlane> changed) => Collect(Clipped([], changed));

    protected override void ApplyDisplayPipelineAttributesChanges(DisplayPipelineAttributes displayPipelineAttributes)
        => Collect(IO.lift(() => Conversions.Required(DisplayPipelineAttributes, subject: ViewId)).Map(static held => new SceneBatch { Display = Some(held) }));

    // --- [COPIES]

    private static IO<SceneBatch> Clipped(Guid[] deleted, List<ClippingPlane> changed)
        => toSeq(changed).MapM(static plane => Products.Acquired(Products.Maybe(() => plane.Attributes?.Duplicate()))
                .Map(attributes => (plane.Id, new SceneClip(plane.IsEnabled, plane.Plane, toSeq(plane.ViewIds), attributes))))
            .Map(clips => new SceneBatch { ClippingPlanes = Changed(deleted, clips) });

    private static HashMap<TKey, SceneChange<T>> Changed<TKey, T>(IEnumerable<TKey> deleted, Seq<(TKey Id, T Row)> changed) where T : notnull
        => new(toSeq(deleted).Map<(TKey, SceneChange<T>)>(static id => (id, new SceneChange<T>.Deleted()))
            .Concat(changed.Map<(TKey, SceneChange<T>)>(static held => (held.Id, new SceneChange<T>.Written(held.Row)))), tryAdd: false);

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

    // --- [COLLECTION]

    private void Collect(IO<SceneBatch> change, [CallerMemberName] string member = "")
        => ignore(Session.Run(
            from scope in IO.lift(static () => EnvIO.New(token: CancellationToken.None))
            from collected in change.Scoped(Some(scope))
                .Bind(batch => atomicIO(() => _batches.Swap(held => from state in held select state with { Collecting = state.Collecting.Combine(batch), Held = state.Held.Add(scope) })))
                .Catch(error => IO.lift(scope.Dispose) >> IO.fail<Option<Batches>>(error)).As()
            from closed in when(collected.IsNone, IO.lift(scope.Dispose)).As()
            select unit,
            member));
}
