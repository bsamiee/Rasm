using System.Reflection;
using Grasshopper2.Framework;
using Microsoft.Extensions.Logging.Abstractions;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rhino;

namespace Rasm.Grasshopper.Framework;

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class StandaloneShell {

    // --- [KINDS]

    public static PluginMembers Standalone<TDefinition>(Plugin host, Seq<Hosted> hosted) where TDefinition : IDefined<GrasshopperDefinition> {
        Assembly body = typeof(TDefinition).Assembly;
        Seq<Hosted.Plugin> plugins = Seq(new Hosted.Plugin(typeof(TDefinition), static () => TDefinition.Definition))
            + hosted.Choose(static item => Optional(item as Hosted.Plugin).Filter(static plugin => plugin.Marker != typeof(TDefinition)));
        return PluginShell.Members(host, body, hosted, plugins, () => Session.For(body).Map(static _ => unit).BindFail(_ => Started(host, body)));
    }

    // --- [SESSION]

    private sealed class ShutdownGuard(TaskCompletionSource closing) : IDisposable {
        public void Dispose() => ignore(closing.TrySetResult());
    }

    private static Fin<Unit> Started(Plugin host, Assembly body)
        => Conversions.Identified(body)
            .Bind(static id => Conversions.Present(id).ToFin(Fault.Of(RhinoReason.Invalid, id)))
            .BindFail(error => Conversions.Present(host.Id).ToFin(error))
            .Bind(id => {
                TaskCompletionSource<Fin<Unit>> ready = new(TaskCreationOptions.RunContinuationsAsynchronously);
                ignore(RunSessionAsync(id, body, ready));
                return RhinoApp.IsOnMainThread && !ready.Task.IsCompleted
                    ? Session.For(body).Map(static _ => unit)
                    : IO.liftAsync(environment => ready.Task.WaitAsync(environment.Token)).RunSafe().Flatten().BindFail(error => Session.For(body).Map(static _ => unit).MapFail(_ => error));
            });

    private static async Task RunSessionAsync(Guid id, Assembly body, TaskCompletionSource<Fin<Unit>> ready) {
        TaskCompletionSource closing = new(TaskCreationOptions.RunContinuationsAsynchronously);
        IO<Unit> awaitShutdown = (
            from watched in HostLifecycle.Closing.Subscribe(_ => ignore(closing.TrySetResult()))
            from guarded in HostLifecycle.RegisterShutdownGuard(new ShutdownGuard(closing))
            from signaled in IO.lift(() => ignore(ready.TrySetResult(unit)))
            from closed in IO.liftAsync(environment => closing.Task.WaitAsync(environment.Token).ToUnit())
            select unit).Bracket();
        Fin<Unit> outcome = await Session.Use(id, body, NullLogger.Instance, awaitShutdown).RunSafeAsync().ConfigureAwait(false);
        ignore(ready.TrySetResult(outcome));
    }
}
