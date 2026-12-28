using System.Runtime.CompilerServices;
using CoreFoundation;
using Foundation;

namespace Rasm.Skia.AppKit;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MainThread {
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
}
