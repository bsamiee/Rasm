namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record HostThread(Func<bool> IsCurrent, Action<Action> Post) {
    internal CancellationToken Stopping { get; init; }

    public T Run<T>(Func<T> work) => IsCurrent() ? work() : IO.liftVAsync(() => RunAsync(() => ValueTask.FromResult(work()))).Run();
    public Unit Run(Action work) => Run(fun(work));

    public async ValueTask<T> RunAsync<T>(Func<ValueTask<T>> work) {
        if (IsCurrent()) return await work().ConfigureAwait(true);
        TaskCompletionSource<Task<T>> started = new(TaskCreationOptions.RunContinuationsAsynchronously);
        CancellationTokenRegistration pending = Stopping.Register(() => started.TrySetCanceled(Stopping));
        await using (pending.ConfigureAwait(false)) {
            Post(() => {
                if (!Stopping.CanBeCanceled || pending.Unregister()) started.SetResult(StartedAsync());
            });
            return await started.Task.Unwrap().ConfigureAwait(false);
        }

        async Task<T> StartedAsync() => await work().ConfigureAwait(true);
    }
}
