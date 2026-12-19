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
        Fin<GrasshopperDefinition> declared = hosted.Choose(static row => row switch {
            Hosted.Plugin plugin => Some(plugin),
            Hosted.Data or Hosted.Object => Option<Hosted.Plugin>.None,
        }).Filter(static plugin => plugin.Marker != typeof(TDefinition)).Strict() switch {
            [] => ExtensionShell.Declared(typeof(TDefinition), static () => TDefinition.Definition),
            var extras => Fault.Of(RhinoReason.Taken, Seq(typeof(TDefinition)) + extras.Map(static plugin => plugin.Marker)),
        };
        return ExtensionShell.Build(host, body, declared, () => ExtensionShell.Collect(
            EnsureSession(host, body).Bind(_ => Session.Run(IO.lift(() => PluginShell.Registered(hosted))))));
    }

    // --- [SESSION]

    private sealed class ShutdownGuard(TaskCompletionSource closing) : IDisposable {
        public void Dispose() => ignore(closing.TrySetResult());
    }

    private static Fin<Unit> EnsureSession(Plugin host, Assembly body) {
        if (Session.Product.IsSucc)
            return unit;

        Fin<Guid> identity = Conversions.Identified(body)
            .Bind(static id => Fault.Unless(id != Guid.Empty, RhinoReason.Invalid, id).Map(_ => id))
            .Match<Fin<Guid>>(
                Succ: static id => id,
                Fail: error => Conversions.Present(host.Id).ToFin(error));
        return identity.Bind(id => {
            Atom<Option<Fin<Unit>>> settled = Atom(Option<Fin<Unit>>.None);
            TaskCompletionSource<Fin<Unit>> ready = new(TaskCreationOptions.RunContinuationsAsynchronously);
            TaskCompletionSource closing = new(TaskCreationOptions.RunContinuationsAsynchronously);
            ignore(RunSessionAsync(id, body, settled, ready, closing));
            Fin<Unit> bound = settled.Value.IfNone(() => RhinoApp.IsOnMainThread
                ? Session.Product.Map(unit)
                : Session.Run(IO.liftAsync(_ => ready.Task)).Flatten());
            return bound.IsSucc || Session.Product.IsSucc ? unit : bound;
        });
    }

    private static async Task RunSessionAsync(
        Guid id,
        Assembly body,
        Atom<Option<Fin<Unit>>> settled,
        TaskCompletionSource<Fin<Unit>> ready,
        TaskCompletionSource closing) {
        IO<Unit> awaitShutdown = (
            from watched in HostLifecycle.Closing.Subscribe(_ => ignore(closing.TrySetResult()))
            from guarded in HostLifecycle.RegisterShutdownGuard(new ShutdownGuard(closing))
            from signaled in IO.lift(() => {
                ignore(settled.Swap(static held => held.IsSome ? held : Some<Fin<Unit>>(unit)));
                ignore(ready.TrySetResult(unit));
            })
            from closed in IO.liftAsync(environment => closing.Task.WaitAsync(environment.Token).ToUnit())
            select unit).Bracket();
        Fin<Unit> outcome = await Session.Use(id, body, NullLogger.Instance, awaitShutdown).RunSafeAsync().ConfigureAwait(false);
        ignore(settled.Swap(held => held.IsSome ? held : Some(outcome)));
        ignore(ready.TrySetResult(outcome));
    }
}
