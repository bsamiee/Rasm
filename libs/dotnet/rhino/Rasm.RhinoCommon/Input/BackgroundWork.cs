using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;

namespace Rasm.RhinoCommon.Input;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class BackgroundWork {
    public static IO<T> Run<T>(RhinoDoc document, string prompt, int concurrency, TimeProvider clock, IO<T> work)
        => IO.env.Bind(environment => IO.lift(() => Queued(document, prompt, concurrency, clock, work, environment.Token))).OnMainThread;

    private static unsafe Fin<T> Queued<T>(RhinoDoc document, string prompt, int concurrency, TimeProvider clock, IO<T> work, CancellationToken cancellation) {
        if (!Native.Available) return Native.Unavailable;
        Atom<Option<Fin<T>>> answer = Atom(Option<Fin<T>>.None);
        using GCHandle<object> held = new((Action<rhino_cancellation>)(stop => {
            Fin<T> result = IO.liftVAsync(() => PerformedAsync(work, clock, stop, cancellation)).RunSafe();
            answer.Swap(_ => Some(result));
        }));
        rhino_status status = Native.Sent(prompt, text => {
            rhino_work task = new() { context = (void*)GCHandle<object>.ToIntPtr(held), run = &Invoked };
            return HostNative.rhino_work_run(document.RuntimeSerialNumber, text, concurrency, &task, count: 1);
        });
        return status is rhino_status.declined
            ? Errors.Cancelled
            : status.ToFin(prompt, unit).Bind(_ => answer.Value.IfNone(() => Fault.Of(RhinoReason.Failed, prompt)));
    }

    private static async ValueTask<T> PerformedAsync<T>(IO<T> work, TimeProvider clock, rhino_cancellation stop, CancellationToken cancellation) {
        using CancellationTokenSource finishing = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        using EnvIO scope = EnvIO.New(token: finishing.Token);
        ITimer observed = clock.CreateTimer(_ => Cancelled(stop, finishing), state: null, TimeSpan.Zero, TimeSpan.FromMilliseconds(100));
        await using (observed.ConfigureAwait(false))
            return await work.RunAsync(scope).ConfigureAwait(false);
    }

    private static unsafe void Cancelled(rhino_cancellation stop, CancellationTokenSource finishing)
        => when(!finishing.IsCancellationRequested && stop.requested(stop.context), IO.lift(finishing.Cancel))
            .As().RunSafe().IfFail(static error => { Session.Failed(error); });

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe rhino_status Invoked(void* context, rhino_cancellation stop)
        => Native.Dispatch<Action<rhino_cancellation>>(context, perform => {
            perform(stop);
            return rhino_status.done;
        });
}
