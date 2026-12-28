using System.ComponentModel;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("The thread that owns the windows of a system, and how work gets there")]
public sealed record HostThread(Func<bool> IsCurrent, Action<Action> Post) {
    [Description("Runs work there at once, or waits until it has run")]
    public T Run<T>(Func<T> work) => IsCurrent() ? work() : IO.liftVAsync(() => RunAsync(() => ValueTask.FromResult(work()))).Run();

    public Unit Run(Action work) => Run(fun(work));

    public async ValueTask<T> RunAsync<T>(Func<ValueTask<T>> work) {
        if (IsCurrent()) return await work().ConfigureAwait(true);
        TaskCompletionSource<Task<T>> started = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Post(() => started.SetResult(StartedAsync()));
        return await (await started.Task.ConfigureAwait(false)).ConfigureAwait(false);

        async Task<T> StartedAsync() => await work().ConfigureAwait(true);
    }
}
