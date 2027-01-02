using System.Collections.Generic;

namespace Rasm.Traversals;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Effects {
    extension<TItem>(IEnumerable<TItem> items) {
        public IO<TState> FoldWhileM<TState>(TState initial, Func<TState, TItem, K<IO, Next<TState, TState>>> step)
            => IO.liftVAsync(scope => {
                scope.Token.ThrowIfCancellationRequested();
                IEnumerator<TItem> cursor = items.GetEnumerator();
                return IOResources.FinishAsync(() => Monad.recur(initial, Advance).RunAsync(scope), _ => IO.lift(cursor.Dispose), scope);

                K<IO, Next<TState, TState>> Advance(TState state) {
                    scope.Token.ThrowIfCancellationRequested();
                    bool moved = cursor.MoveNext();
                    scope.Token.ThrowIfCancellationRequested();
                    return moved ? step(state, cursor.Current) : IO.pure(Next.Done<TState, TState>(state));
                }
            });

        public IO<TState> FoldM<TState>(TState initial, Func<TState, TItem, IO<TState>> step)
            => items.FoldWhileM(initial, (state, item) => step(state, item).Map(Next.Loop<TState, TState>));

        public IO<Seq<TResult>> MapM<TResult>(Func<TItem, IO<TResult>> step)
            => items.FoldM(Seq<TResult>(), (results, item) => step(item).Map(results.Add));

        public IO<Seq<TResult>> MapM<TResult>(int workers, Func<TItem, IO<TResult>> step)
            => IO.liftVAsync(async scope => {
                Seq<TItem> rows = toSeq(items).Strict();
                TResult[] results = new TResult[rows.Count];
                await Parallel.ForAsync(0, rows.Count, new ParallelOptions { MaxDegreeOfParallelism = workers, CancellationToken = scope.Token },
                    async (index, token) => {
                        using EnvIO worker = EnvIO.New(scope.Resources, token, scope.Source, scope.SyncContext);
                        results[index] = await step(rows[index]).RunAsync(worker).ConfigureAwait(false);
                    }).ConfigureAwait(false);
                return toSeq(results);
            });

        public IO<Unit> IterM(Func<TItem, IO<Unit>> step) => items.FoldM(unit, (_, item) => step(item));

        public IO<Seq<TResult>> ChooseM<TResult>(Func<TItem, IO<Option<TResult>>> step)
            => items.FoldM(Seq<TResult>(), (results, item) => step(item).Map(choice => choice.Fold(results, static (acc, value) => acc.Add(value))));

        public IO<Seq<TItem>> FilterM(Func<TItem, IO<bool>> predicate)
            => items.ChooseM(item => predicate(item).Map(keep => keep ? Some(item) : None));

        public IO<Option<TResult>> PickM<TResult>(Func<TItem, IO<Option<TResult>>> step)
            => items.FoldWhileM(Option<TResult>.None, (absent, item) => step(item)
                .Map<Next<Option<TResult>, Option<TResult>>>(found => found.IsSome ? Pure(found) : Loop(absent)));

        public IO<Option<TItem>> FindM(Func<TItem, IO<bool>> predicate)
            => items.PickM(item => predicate(item).Map(keep => keep ? Some(item) : None));

        public IO<bool> ExistsM(Func<TItem, IO<bool>> predicate) => items.FindM(predicate).Map(static found => found.IsSome);
        public IO<bool> ForAllM(Func<TItem, IO<bool>> predicate) => items.FindM(item => predicate(item).Map(static passed => !passed)).Map(static failed => failed.IsNone);
    }

    extension(IEnumerable<IO<Unit>> steps) {
        public IO<Unit> RunEvery()
            => steps.FoldM(Option<Error>.None, static (errors, step) => step.Map(_ => errors)
                    .Catch(error => IO.pure(Some(errors.Fold(error, static (latest, prior) => prior + latest)))).As())
                .Bind(static errors => errors.Match(Some: IO.fail<Unit>, None: static () => unitIO));
    }

    extension<TItem>(IAsyncEnumerable<TItem> items) {
        public IO<TResult> FoldWhileM<TState, TResult>(
            TState initial, Func<TState, TItem, K<IO, Next<TState, TResult>>> step, Func<TState, TResult> complete,
            Func<TState, Error, K<IO, Error>>? sourceFailure = null)
            => IO.liftVAsync(async scope => {
                using EnvIO masked = IOResources.Mask(scope);
                TState latest = initial;
                IAsyncEnumerator<TItem> cursor = await Read(() => {
                    scope.Token.ThrowIfCancellationRequested();
                    return ValueTask.FromResult(items.GetAsyncEnumerator(scope.Token));
                }).RunAsync(masked).ConfigureAwait(false);

                return await IOResources.FinishAsync(
                    () => Monad.recur(initial, Advance).RunAsync(masked),
                    _ => Read(() => cursor.DisposeAsync().ToUnit()), scope).ConfigureAwait(false);

                IO<Next<TState, TResult>> Advance(TState state) {
                    latest = state;
                    return Read(PullAsync).Bind(pulled => pulled.Match(
                        Loop: item => IO.liftVAsync(() => step(state, item).RunAsync(scope)),
                        Done: _ => IO.pure(Next.Done<TState, TResult>(complete(state)))));
                }

                async ValueTask<Next<TItem, Unit>> PullAsync() {
                    scope.Token.ThrowIfCancellationRequested();
                    bool moved = await cursor.MoveNextAsync().ConfigureAwait(false);
                    scope.Token.ThrowIfCancellationRequested();
                    return moved ? Next.Loop<TItem, Unit>(cursor.Current) : Next.Done<TItem, Unit>(unit);
                }

                IO<T> Read<T>(Func<ValueTask<T>> operation)
                    => IO.liftVAsync(operation).IfFail(error => (sourceFailure is null ? IO.pure(error)
                        : IO.lift(() => sourceFailure(latest, error).As()).Flatten().Try().runFin.As()
                            .Map(mapped => mapped.IfFail(failure => error + failure)))
                        .Bind(mapped => IOResources.Resume(Fin.Fail<T>(mapped), scope.Token)));
            });
    }
}

public static class IOResources {
    extension<T>(Fin<T> acquired) where T : IDisposable {
        public Fin<TResult> Transferring<TResult>(Func<T, Fin<TResult>> take)
            => acquired.Bind(resource => Try.lift(() => take(resource)).Run()
                .MapFail(error => Try.lift(resource.Dispose).Run().Match(_ => error, cleanup => error + cleanup)));
    }

    extension<T>(K<IO, T> body) {
        public IO<IDisposable> Retained
            => IO.liftVAsync(scope => {
                EnvIO local = scope.LocalResources;
                return FinishAsync(() => body.As().Map<IDisposable>(_ => local).RunAsync(local),
                    outcome => outcome.IsSucc ? unitIO : IO.lift(local.Dispose), scope);
            });

        public IO<T> Uninterrupted => IO.liftVAsync(scope => RunUncancelledAsync(body, scope));

        public IO<T> OffUi
            => IO.liftVAsync(scope => SynchronizationContext.Current is null
                ? body.RunAsync(scope)
                : new ValueTask<T>(Task.Run(() => body.RunAsync(scope).AsTask(), scope.Token)));

        public IO<T> Holding<TValue>(AsyncLocal<TValue?> cell, TValue value)
            => IO.liftVAsync(async scope => {
                TValue? prior = cell.Value;
                cell.Value = value;
                try {
                    return await body.RunAsync(scope).ConfigureAwait(false);
                } finally {
                    cell.Value = prior;
                }
            });

        public IO<T> Ensuring<TCleanup>(K<IO, TCleanup> cleanup) => body.Ensuring(_ => cleanup);

        public IO<T> Ensuring<TCleanup>(Func<Fin<T>, K<IO, TCleanup>> cleanup)
            => IO.liftVAsync(scope => FinishAsync(() => body.RunAsync(scope), cleanup, scope));
    }

    extension<T>(K<IO, T> acquire) {
        public IO<TResult> Using<TResult>(Func<T, K<IO, TResult>> body, Func<T, K<IO, Unit>> release) => acquire.Using(body, (held, _) => release(held));

        public IO<TResult> Using<TResult>(Func<T, K<IO, TResult>> body, Func<T, Fin<TResult>, K<IO, Unit>> release)
            => IO.liftVAsync(async scope => {
                T held = await acquire.RunAsync(scope).ConfigureAwait(false);
                return await FinishAsync(UseAsync, outcome => release(held, outcome), scope).ConfigureAwait(false);

                async ValueTask<TResult> UseAsync() {
                    using EnvIO local = scope.LocalResources;
                    return await FinishAsync(() => IO.liftVAsync(env => body(held).RunAsync(env)).RunAsync(local),
                        _ => IO.lift(local.DisposeResources), local).ConfigureAwait(false);
                }
            });

        public IO<TResult> Transferring<TResult>(Func<T, K<IO, TResult>> body, Func<T, K<IO, Unit>> release)
            => acquire.Using(body, (held, outcome) => outcome.IsSucc ? unitIO : release(held));
    }

    extension<T>(K<IO, T> acquire) where T : IAsyncDisposable {
        public IO<TResult> Using<TResult>(Func<T, K<IO, TResult>> body) => acquire.Using(body, static held => IO.liftVAsync(() => held.DisposeAsync().ToUnit()));
        public IO<TResult> Transferring<TResult>(Func<T, K<IO, TResult>> body) => acquire.Transferring(body, static held => IO.liftVAsync(() => held.DisposeAsync().ToUnit()));
    }

    internal static ValueTask<T> FinishAsync<T, TCleanup>(Func<ValueTask<T>> body, Func<Fin<T>, K<IO, TCleanup>> cleanup, EnvIO scope)
        => RunUncancelledAsync(
            (from outcome in IO.liftVAsync(body).Try().runFin.As()
             from cleaned in IO.lift(() => cleanup(outcome).As()).Flatten().Try().runFin.As()
             select (outcome, cleaned).Apply(static (value, _) => value).As())
            .Bind(settled => Resume(settled, scope.Token)), scope);

    internal static IO<T> Resume<T>(Fin<T> outcome, CancellationToken token)
        => outcome is Fin<T>.Fail(var error) && error == Errors.Cancelled && token.IsCancellationRequested
            ? IO.liftVAsync(() => ValueTask.FromCanceled<T>(token))
            : IO.lift(outcome);

    internal static EnvIO Mask(EnvIO scope) => EnvIO.New(scope.Resources, CancellationToken.None, scope.Source, scope.SyncContext);

    private static async ValueTask<T> RunUncancelledAsync<T>(K<IO, T> body, EnvIO scope) {
        using EnvIO local = Mask(scope);
        return await body.RunAsync(local).ConfigureAwait(false);
    }
}
