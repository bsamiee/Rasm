using System.Diagnostics;
using System.Runtime.CompilerServices;
using CoreFoundation;
using Foundation;

namespace Rasm.Skia.AppKit;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MainThread {
    private static readonly ActivitySource s_activities = new(typeof(MainThread).Namespace ?? nameof(MainThread), typeof(MainThread).Assembly.GetName().Version?.ToString());

    // --- [DISPATCH]

    internal static T Run<T>(Func<T> action) {
        if (NSThread.IsMain) return action();
        StrongBox<Fin<T>> result = new();
        DispatchQueue.MainQueue.DispatchSync(() => result.Value = Try.lift(action).Run());
        return result.Value!.ThrowIfFail();
    }

    internal static Unit Run(Action action) => Run(fun(action));

    internal static Unit Post(Action action) {
        DispatchQueue.MainQueue.DispatchAsync(action);
        return unit;
    }

    internal static async ValueTask<T> RunAsync<T>(Func<ValueTask<T>> action) {
        if (NSThread.IsMain) return await action().ConfigureAwait(true);
        TaskCompletionSource<Task<T>> started = new(TaskCreationOptions.RunContinuationsAsynchronously);
        DispatchQueue.MainQueue.DispatchAsync(() => started.SetResult(StartedAsync()));
        return await (await started.Task.ConfigureAwait(false)).ConfigureAwait(false);

        async Task<T> StartedAsync() => await action().ConfigureAwait(true);
    }

    // --- [FAILURES]

    internal static Unit Recorded(string operation, Error error, Option<Action<Error>> faulted) {
        if (!error.IsCancellation) {
            using Activity? span = s_activities.StartActivity(operation);
            _ = span.Failed(error);
            faulted.Iter(log => log(error));
        }

        return unit;
    }

    internal static Fin<T> Observed<T>(Fin<T> result, string operation, Option<Action<Error>> faulted)
        => result.MapFail(error => Recorded(operation, error, faulted).Return(error));

    internal static Unit Observed(Fin<Unit> result, string operation, Option<Action<Error>> faulted)
        => result.IfFail(error => Recorded(operation, error, faulted));
}
