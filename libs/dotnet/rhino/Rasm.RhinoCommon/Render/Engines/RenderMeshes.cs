using System.Collections.Generic;
using Microsoft.VisualStudio.Threading;
using Rasm.Data;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.PlugIns;
using Rhino.Render.CustomRenderMeshes;

namespace Rasm.RhinoCommon.Render.Engines;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MeshRequest(MeshType Type, ViewportInfo Viewport) {
    public RenderMeshProvider.Flags Flags { get; init; }
    public Option<PlugIn> Requester { get; init; }
    public Option<DisplayPipelineAttributes> Display { get; init; }

    // --- [READS]

    public IO<RenderMeshes> Meshes(RhinoObject rhinoObject, Seq<InstanceObject> ancestry = default)
        => Awaited(rhinoObject.Document, Finished(rhinoObject, ancestry));

    public static IO<Unit> Ready(RhinoDoc doc, Seq<Guid> objects, Option<IProgress<double>> progress = default)
        => Awaited(doc,
            from rows in IO.lift(() => toSeq(RenderMeshProvider.ProgressForAll(doc, objects.IsEmpty ? null : [.. objects])))
            let target = rows.Sum(static row => row.Target)
            from reported in IO.lift(() => progress.Iter(report => report.Report(target switch {
                > 0d => rows.Sum(static row => row.Amount) / target,
                _ => 1d,
            })))
            select Conversions.Present(rows.ForAll(static row => row.IsComplete), unit));

    private static IO<T> Awaited<T>(RhinoDoc doc, IO<Option<T>> read)
        => (from turns in IO.lift(static () => new AsyncAutoResetEvent())
            from woken in (Native.Available ? DocumentEvents.RenderMeshesChanged.In(doc).Signal : MainLoop.Idle).Within(_ => IO.lift(turns.Set))
            from found in read.OnMainThread
                .Bind(found => found.IsSome ? IO.pure(found) : Session.Waited(token => turns.WaitAsync(token).ToUnit()).Map(_ => found))
                .RepeatUntil(static found => found.IsSome)
            from value in IO.lift(Conversions.Required(found))
            select value).Bracket();

    private IO<Option<RenderMeshes>> Finished(RhinoObject rhinoObject, Seq<InstanceObject> ancestry)
        => IO.lift(() => Read(rhinoObject, ancestry)).Bind(read => (read.Out.HasFlag(RenderMeshProvider.Flags.Canceled), read.Out.HasFlag(RenderMeshProvider.Flags.Incomplete)) switch {
            (true, _) => IO.lift(() => read.Value?.Dispose()).Bind(static _ => IO.fail<Option<RenderMeshes>>(Errors.Cancelled)),
            (false, true) => IO.lift(() => read.Value?.Dispose()).Map(static _ => Option<RenderMeshes>.None),
            (false, false) => IO.lift(() => Conversions.Required(read.Value, subject: rhinoObject.Id).Map(Some)),
        }).Uninterruptible();

    private (RenderMeshes? Value, RenderMeshProvider.Flags Out) Read(RhinoObject rhinoObject, Seq<InstanceObject> ancestry) {
        RenderMeshProvider.Flags flags = Flags;
        return (rhinoObject.RenderMeshes(Type, Viewport, [.. ancestry], ref flags, Requester.ValueUnsafe(), Display.ValueUnsafe()), flags);
    }
}

public sealed record MeshBuild(Seq<RenderMeshes.Instance> Instances, UInt128 Inputs, RenderMeshProvider.Flags Flags);

public sealed record MeshProvider(
    string Name,
    Guid Id,
    Func<MeshRequest, RhinoDoc, Guid, IO<(bool Provides, RenderMeshProvider.Flags Flags)>> Provides,
    Func<MeshRequest, RhinoDoc, Guid, Seq<InstanceObject>, Seq<RenderMeshes.Instance>, IO<MeshBuild>> Build) {

    // --- [ROWS]

    public IO<Seq<Guid>> Ids { get; init; } = IO.pure(Seq<Guid>());
    public Option<Func<RhinoDoc, Seq<Guid>, IO<Option<RenderMeshProviderProgress>>>> Progress { get; init; }
    public Option<Func<RhinoDoc, Guid, string, IO<Option<object>>>> Parameter { get; init; }
    public Option<Func<RhinoDoc, Guid, string, object, IO<Unit>>> Parametrized { get; init; }

    // --- [REGISTRATION]

    public IO<Unit> Register
        => from plugIn in IO.lift(Session.PlugIn)
           from host in use(() => new ProviderHost(this))
           from registered in Products.Accepted(() => RenderMeshProvider.RegisterProvider(host, plugIn))
           select unit;
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class ProviderHost(MeshProvider provider) : RenderMeshProvider {

    // --- [IDENTITY]

    public override string Name => LocalText.Of(provider.Name).Local;

    public override Guid ProviderId => provider.Id;

    // --- [CALLBACKS]

    public override List<Guid> NonObjectIds => [.. Session.Run(provider.Ids).IfFail(Seq<Guid>())];

    public override bool HasCustomRenderMeshes(MeshType mt, ViewportInfo vp, RhinoDoc doc, Guid objectId, ref Flags flags, PlugIn plugin, DisplayPipelineAttributes attrs) {
        MeshRequest request = new(mt, vp) { Flags = flags, Requester = Optional(plugin), Display = Optional(attrs) };
        (bool Provides, Flags Flags) answer = Session.Run(provider.Provides(request, doc, objectId)).IfFail((Provides: false, request.Flags));
        flags = answer.Flags;
        return answer.Provides;
    }

    public override RenderMeshes? RenderMeshes(
        MeshType mt, ViewportInfo vp, RhinoDoc doc, Guid objectId, List<InstanceObject> ancestry, ref Flags flags, RenderMeshes previousPrimitives, PlugIn plugin, DisplayPipelineAttributes attrs) {
        MeshRequest request = new(mt, vp) { Flags = flags, Requester = Optional(plugin), Display = Optional(attrs) };
        (Option<RenderMeshes> Meshes, Flags Flags) answer = Session.Run(
            from previous in IO.lift(() => toSeq(previousPrimitives).Strict())
            from built in provider.Build(request, doc, objectId, Conversions.Rows(ancestry), previous)
            let hash = uint.CreateTruncating(ContentKeys.Of("defined-mesh", stream => stream.Integer(previousPrimitives.Hash).Id(ProviderId).Integer(built.Inputs)))
            from meshes in IO.lift(() => new RenderMeshes(doc, objectId, ProviderId, hash, (uint)built.Flags)).Bind(made => IO.lift(() => built.Instances.Iter(made.AddInstance)).Map(_ => made)
                .Catch(error => IO.lift(made.Dispose) >> IO.fail<RenderMeshes>(error)).As())
            select (Some(meshes), built.Flags)).IfFail((None, request.Flags));
        flags = answer.Flags;
        return answer.Meshes.ValueUnsafe();
    }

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
