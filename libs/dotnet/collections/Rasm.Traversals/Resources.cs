namespace Rasm.Traversals;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static partial class Effects {
    extension<T>(K<IO, T> body) {
        public IO<T> Uninterrupted => IO.liftVAsync(scope => RunUncancelledAsync(body, scope));

        public IO<T> Ensuring<TCleanup>(K<IO, TCleanup> cleanup) => body.Ensuring(_ => cleanup);

        public IO<T> Ensuring<TCleanup>(Func<Fin<T>, K<IO, TCleanup>> cleanup)
            => IO.liftVAsync(scope => FinishAsync(() => body.RunAsync(scope), cleanup, scope));
    }

    extension<T>(K<IO, T> acquire) {
        public IO<TResult> Using<TResult>(Func<T, K<IO, TResult>> body, Func<T, K<IO, Unit>> release) => acquire.Using(body, (held, _) => release(held));

        public IO<TResult> Using<TResult>(Func<T, K<IO, TResult>> body, Func<T, Fin<TResult>, K<IO, Unit>> release)
            => IO.liftVAsync(async scope => {
                T held = await acquire.RunAsync(scope).ConfigureAwait(true);
                return await FinishAsync(UseAsync, outcome => release(held, outcome), scope).ConfigureAwait(true);

                async ValueTask<TResult> UseAsync() {
                    using EnvIO local = scope.LocalResources;
                    return await FinishAsync(() => IO.liftVAsync(env => body(held).RunAsync(env)).RunAsync(local),
                        _ => IO.lift(local.DisposeResources), local).ConfigureAwait(true);
                }
            });

        public IO<TResult> Transferring<TResult>(Func<T, K<IO, TResult>> body, Func<T, K<IO, Unit>> release)
            => acquire.Using(body, (held, outcome) => outcome.IsSucc ? unitIO : release(held));
    }

    extension<T>(K<IO, T> acquire) where T : IAsyncDisposable {
        public IO<TResult> Using<TResult>(Func<T, K<IO, TResult>> body) => acquire.Using(body, static held => IO.liftVAsync(() => held.DisposeAsync().ToUnit()));

        public IO<TResult> Transferring<TResult>(Func<T, K<IO, TResult>> body) => acquire.Transferring(body, static held => IO.liftVAsync(() => held.DisposeAsync().ToUnit()));
    }

    private static ValueTask<T> FinishAsync<T, TCleanup>(Func<ValueTask<T>> body, Func<Fin<T>, K<IO, TCleanup>> cleanup, EnvIO scope)
        => RunUncancelledAsync(
            (from outcome in IO.liftVAsync(body).Try().runFin.As()
             from cleaned in IO.lift(() => cleanup(outcome).As()).Flatten().Try().runFin.As()
             select (outcome, cleaned).Apply(static (value, _) => value).As())
            .Bind(settled => Resume(settled, scope.Token)), scope);

    private static IO<T> Resume<T>(Fin<T> outcome, CancellationToken token)
        => outcome is Fin<T>.Fail(var error) && error == Errors.Cancelled && token.IsCancellationRequested
            ? IO.liftVAsync(() => ValueTask.FromCanceled<T>(token))
            : IO.lift(outcome);

    private static EnvIO Mask(EnvIO scope) => EnvIO.New(scope.Resources, CancellationToken.None, scope.Source, scope.SyncContext);

    private static async ValueTask<T> RunUncancelledAsync<T>(K<IO, T> body, EnvIO scope) {
        using EnvIO local = Mask(scope);
        return await body.RunAsync(local).ConfigureAwait(false);
    }
}
