using System.Collections.Generic;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.UI;
using Rasm.Storage.Digests;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.PlugIns;
using Rhino.Render.CustomRenderMeshes;

namespace Rasm.RhinoCommon.Render.Renderers;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MeshProvider(
    string Name,
    Guid Id,
    Func<MeshRequest, RhinoDoc, Guid, IO<Option<UInt128>>> Key,
    Func<MeshRequest, RhinoDoc, Guid, Seq<InstanceObject>, Seq<Instance>, IO<IO<Seq<Instance>>>> Build) {
    public int Capacity { get; init; } = 1_024;
    public IO<Seq<Guid>> Ids { get; init; } = IO.pure(Seq<Guid>());
    public Option<Func<RhinoDoc, Seq<Guid>, IO<Option<RenderMeshProviderProgress>>>> Progress { get; init; }
    public Option<Func<RhinoDoc, Guid, string, IO<Option<object>>>> Parameter { get; init; }
    public Option<Func<RhinoDoc, Guid, string, object, IO<Unit>>> Parametrized { get; init; }

    public IO<Unit> Register
        => from plugIn in IO.lift(Session.PlugIn)
           from host in use(() => new ProviderHost(this))
           from registered in Calls.Accepted(() => RenderMeshProvider.RegisterProvider(host, plugIn))
           select unit;
}

file sealed class ProviderHost(MeshProvider provider) : RenderMeshProvider {
    public override string Name => LocalText.Of(provider.Name).Local;

    public override Guid ProviderId => provider.Id;

    public override List<Guid> NonObjectIds => [.. Session.Run(provider.Ids).IfFail(Seq<Guid>())];

    // --- [MESHES]

    private readonly ICache<UInt128, Task<Fin<Seq<Instance>>>> _builds = new ConcurrentLruBuilder<UInt128, Task<Fin<Seq<Instance>>>>().WithCapacity(provider.Capacity).Build();
    private readonly ICache<(uint Document, Guid Object), Seq<Instance>> _finished = new ConcurrentLruBuilder<(uint, Guid), Seq<Instance>>().WithCapacity(provider.Capacity).Build();

    public override bool HasCustomRenderMeshes(MeshType mt, ViewportInfo vp, RhinoDoc doc, Guid objectId, ref Flags flags, PlugIn plugin, DisplayPipelineAttributes attrs)
        => Session.Run(provider.Key(new(mt, vp) { Flags = flags, Requester = Optional(plugin), Display = Optional(attrs) }, doc, objectId)).Map(static key => key.IsSome).IfFail(alternative: true);

    public override RenderMeshes? RenderMeshes(
        MeshType mt, ViewportInfo vp, RhinoDoc doc, Guid objectId, List<InstanceObject> ancestry, ref Flags flags, RenderMeshes previousPrimitives, PlugIn plugin, DisplayPipelineAttributes attrs) {
        MeshRequest request = new(mt, vp) { Flags = flags, Requester = Optional(plugin), Display = Optional(attrs) };
        (Option<RenderMeshes> Meshes, Flags Flags) answer = Session.Run(
            from key in provider.Key(request, doc, objectId)
            from built in key.Traverse(held => Built(request, doc, objectId, Conversions.Rows(ancestry), previousPrimitives, held)).As()
            select built.IfNone((None, request.Flags))).IfFail((None, request.Flags | Flags.Canceled));
        flags = answer.Flags;
        return answer.Meshes.ValueUnsafe();
    }

    private IO<(Option<RenderMeshes> Meshes, Flags Flags)> Built(MeshRequest request, RhinoDoc doc, Guid id, Seq<InstanceObject> ancestry, RenderMeshes previous, UInt128 key) {
        (uint Document, Guid Object) place = (doc.RuntimeSerialNumber, id);
        Seq<Instance> given = toSeq(previous).Strict();
        UInt128 hash = ContentKeys.Of("defined-mesh", stream => stream.Integer(place.Document).Id(id).Id(ProviderId).Integer(previous.Hash).Integer(key));
        IO<Seq<Instance>> Kept(IO<Seq<Instance>> make) => make.Map(static made => made.Strict()).Bind(made => IO.lift(() => { _finished.AddOrUpdate(place, made); return made; }));
        IO<Task<Fin<Seq<Instance>>>> building = _builds.TryGet(hash, out Task<Fin<Seq<Instance>>>? found) ? IO.pure(found) :
            from make in provider.Build(request, doc, id, ancestry, given)
            from started in request.Display.IsNone
                ? Kept(make).Map(static made => Task.FromResult(Fin.Succ(made)))
                : IO.lift(() => Session.StartAsync(Kept(make).Ensuring(MainLoop.Post(IO.lift(() => RhinoDoc.FromRuntimeSerialNumber(place.Document)?.Views.Redraw())))))
            from stored in IO.lift(() => _builds.AddOrUpdate(hash, started))
            select started;
        return building.Bind(held => held switch {
            { IsCompletedSuccessfully: false } => Answered(_finished.TryGet(place, out Seq<Instance> earlier) ? earlier : given, previous.Hash, Flags.Incomplete),
            { Result: var result } => result.Match(
                Succ: made => Answered(made, uint.CreateTruncating(hash), Flags.None),
                Fail: _ => IO.pure((Option<RenderMeshes>.None, request.Flags | Flags.Canceled))),
        });

        IO<(Option<RenderMeshes>, Flags)> Answered(Seq<Instance> instances, uint stated, Flags added)
            => Scopes.Transfer(() => new RenderMeshes(doc, id, ProviderId, stated, (uint)(request.Flags | added)), made => IO.lift(() => instances.Iter(made.AddInstance)).Map(_ => made))
                .Map(made => (Some(made), request.Flags | added));
    }

    // --- [PARAMETERS]

    public override RenderMeshProviderProgress? Progress(RhinoDoc doc, Guid[] optional_objectIds)
        => Session.Run(
            from found in provider.Progress.Map(progress => progress(doc, Conversions.Rows(optional_objectIds))).IfNone(IO.pure(Option<RenderMeshProviderProgress>.None))
            from stamped in IO.lift(() => found.Iter(progress => (progress.Text, progress.ProviderId) = (LocalText.Of(progress.Text).Local, ProviderId)))
            select found).IfFail(Option<RenderMeshProviderProgress>.None).ValueUnsafe();

    public override object? GetParameter(RhinoDoc doc, Guid objectId, string parameterName)
        => Session.Run(provider.Parameter.Map(parameter => parameter(doc, objectId, parameterName)).IfNone(IO.pure(Option<object>.None))).IfFail(Option<object>.None).ValueUnsafe();

    public override void SetParameter(RhinoDoc doc, Guid objectId, string parameterName, object value)
        => ignore(Session.Run(provider.Parametrized
            .Map(parametrized => parametrized(doc, objectId, parameterName, value))
            .IfNone(() => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (provider.Id, objectId, parameterName))))));
}
