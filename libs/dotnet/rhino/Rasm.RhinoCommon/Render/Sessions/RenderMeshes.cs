using System.Collections.Generic;
using Microsoft.VisualStudio.Threading;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.PlugIns;
using Rhino.Render.CustomRenderMeshes;

namespace Rasm.RhinoCommon.Render.Sessions;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MeshRequest(MeshType Type, ViewportInfo Viewport) {
    public RenderMeshProvider.Flags Flags { get; init; }
    public Option<PlugIn> Requester { get; init; }
    public Option<DisplayPipelineAttributes> Display { get; init; }

    public IO<RenderMeshes> Meshes(RhinoObject rhinoObject, Seq<InstanceObject> ancestry = default)
        => (from turns in IO.lift(static () => new AsyncAutoResetEvent())
            from idling in Subscriptions.On<EventHandler, EventArgs>(static h => RhinoApp.Idle += h, static h => RhinoApp.Idle -= h, static handler => handler.Invoke).Observe(_ => turns.Set())
            from found in Finished(rhinoObject, ancestry)
                .Bind(mesh => mesh.IsSome ? IO.pure(mesh) : Session.Waited(turns).Map(_ => mesh))
                .RepeatUntil(static mesh => mesh.IsSome)
            from meshes in IO.lift(() => Conversions.Required(found, subject: rhinoObject.Id))
            select meshes).Bracket();

    private IO<Option<RenderMeshes>> Finished(RhinoObject rhinoObject, Seq<InstanceObject> ancestry)
        => IO.lift(() => Read(rhinoObject, ancestry)).Bind(read => read.Out switch {
            var flags when flags.HasFlag(RenderMeshProvider.Flags.Canceled) =>
                IO.lift(() => read.Value?.Dispose()) >> IO.fail<Option<RenderMeshes>>(Errors.Cancelled),
            var flags when flags.HasFlag(RenderMeshProvider.Flags.Incomplete) =>
                IO.lift(() => read.Value?.Dispose()).Map(static _ => Option<RenderMeshes>.None),
            _ => IO.lift(() => Conversions.Required(read.Value, subject: rhinoObject.Id).Map(Some)),
        }).Uninterruptible().OnUiThread();

    private (RenderMeshes? Value, RenderMeshProvider.Flags Out) Read(RhinoObject rhinoObject, Seq<InstanceObject> ancestry) {
        RenderMeshProvider.Flags flags = Flags;
        return (rhinoObject.RenderMeshes(Type, Viewport, [.. ancestry], ref flags, Requester.ValueUnsafe(), Display.ValueUnsafe()), flags);
    }
}

public sealed record MeshBuild(Seq<Instance> Instances, UInt128 Inputs, RenderMeshProvider.Flags Flags);

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class DefinedMeshProvider(string name) : RenderMeshProvider {

    // --- [IDENTITY]

    public sealed override string Name => LocalText.Of(name).Local;

    // --- [CALLBACKS]

    public sealed override List<Guid> NonObjectIds => [.. Session.Run(ProvidedIds, failed: Seq<Guid>())];

    public sealed override bool HasCustomRenderMeshes(MeshType mt, ViewportInfo vp, RhinoDoc doc, Guid objectId, ref Flags flags, PlugIn plugin, DisplayPipelineAttributes attrs) {
        MeshRequest request = new(mt, vp) { Flags = flags, Requester = Optional(plugin), Display = Optional(attrs) };
        (bool Provides, Flags Flags) answer = Session.Run(() => Provides(request, doc, objectId).RunSafe(), failed: (Provides: false, request.Flags));
        flags = answer.Flags;
        return answer.Provides;
    }

    public sealed override RenderMeshes? RenderMeshes(
        MeshType mt, ViewportInfo vp, RhinoDoc doc, Guid objectId, List<InstanceObject> ancestry, ref Flags flags, RenderMeshes previousPrimitives, PlugIn plugin, DisplayPipelineAttributes attrs) {
        MeshRequest request = new(mt, vp) { Flags = flags, Requester = Optional(plugin), Display = Optional(attrs) };
        (Option<RenderMeshes> Meshes, Flags Flags) answer = Session.Run(
            from previous in IO.lift(() => toSeq(previousPrimitives).Strict())
            from built in Build(request, doc, objectId, Conversions.Rows(ancestry), previous)
            let hash = uint.CreateTruncating(ContentKeys.Of("defined-mesh", stream => stream.Integer(previousPrimitives.Hash).Id(ProviderId).Integer(built.Inputs)))
            from meshes in Products.Transfer(() => new RenderMeshes(doc, objectId, ProviderId, hash, (uint)built.Flags), held => IO.lift(() => built.Instances.Iter(held.AddInstance)).Map(_ => held))
            select (Some(meshes), built.Flags),
            failed: (None, request.Flags));
        flags = answer.Flags;
        return answer.Meshes.ValueUnsafe();
    }

    public sealed override RenderMeshProviderProgress? Progress(RhinoDoc doc, Guid[] optional_objectIds)
        => Session.Run(
            from found in Progressing(doc, Conversions.Rows(optional_objectIds))
            from stamped in IO.lift(() => found.Iter(progress => (progress.Text, progress.ProviderId) = (LocalText.Of(progress.Text).Local, ProviderId)))
            select found,
            failed: Option<RenderMeshProviderProgress>.None).ValueUnsafe();

    public sealed override object? GetParameter(RhinoDoc doc, Guid objectId, string parameterName)
        => Session.Run(Parameter(doc, objectId, parameterName), failed: Option<object>.None).ValueUnsafe();

    public sealed override void SetParameter(RhinoDoc doc, Guid objectId, string parameterName, object value)
        => Session.Run(Parametrized(doc, objectId, parameterName, value));

    // --- [HOOKS]

    protected virtual IO<Seq<Guid>> ProvidedIds => IO.pure(Seq<Guid>());

    protected abstract IO<(bool Provides, Flags Flags)> Provides(MeshRequest request, RhinoDoc document, Guid objectId);

    protected abstract IO<MeshBuild> Build(MeshRequest request, RhinoDoc document, Guid objectId, Seq<InstanceObject> ancestry, Seq<Instance> previous);

    protected virtual IO<Option<RenderMeshProviderProgress>> Progressing(RhinoDoc document, Seq<Guid> objectIds) => IO.pure(Option<RenderMeshProviderProgress>.None);

    protected virtual IO<Option<object>> Parameter(RhinoDoc document, Guid objectId, string name) => IO.pure(Option<object>.None);

    protected virtual IO<Unit> Parametrized(RhinoDoc document, Guid objectId, string name, object value) => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (GetType(), objectId, name)));

    // --- [REGISTRATION]

    public static IO<Unit> Register(Func<DefinedMeshProvider> create)
        => use(create).Bind(static provider => Products.Accepted(() => RegisterProvider(provider, Session.PlugIn)));
}
