
namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record HostThread(Func<bool> IsCurrent, Action<Action> Post) {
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
