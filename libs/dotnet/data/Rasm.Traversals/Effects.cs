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
                TItem[] rows = [.. items];
                TResult[] results = new TResult[rows.Length];
                await Parallel.ForEachAsync(Enumerable.Range(0, rows.Length), new ParallelOptions { MaxDegreeOfParallelism = workers, CancellationToken = scope.Token },
                    async (index, _) => results[index] = await step(rows[index]).RunAsync(scope).ConfigureAwait(false)).ConfigureAwait(true);
                return toSeq(results).Strict();
            });

        public IO<Unit> IterM(Func<TItem, IO<Unit>> step) => items.FoldM(unit, (_, item) => step(item));

        public IO<Seq<TResult>> ChooseM<TResult>(Func<TItem, IO<Option<TResult>>> step)
            => items.FoldM(Seq<TResult>(), (results, item) => step(item).Map(choice => choice.Fold(results, static (acc, value) => acc.Add(value))));

        public IO<Seq<TItem>> FilterM(Func<TItem, IO<bool>> predicate)
            => items.ChooseM(item => predicate(item).Map(keep => keep ? Some(item) : None));

        public IO<Option<TItem>> FindM(Func<TItem, IO<bool>> predicate)
            => items.FoldWhileM(Option<TItem>.None, (absent, item) => predicate(item)
                .Map<Next<Option<TItem>, Option<TItem>>>(matched => matched ? Pure(Some(item)) : Loop(absent)));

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
                }).RunAsync(masked).ConfigureAwait(true);

                return await IOResources.FinishAsync(
                    () => Monad.recur(initial, Advance).RunAsync(masked),
                    _ => Read(() => cursor.DisposeAsync().ToUnit()), scope).ConfigureAwait(true);

                IO<Next<TState, TResult>> Advance(TState state) {
                    latest = state;
                    return Read(PullAsync).Bind(pulled => pulled.Match(
                        Loop: item => IO.liftVAsync(() => step(state, item).RunAsync(scope)),
                        Done: _ => IO.pure(Next.Done<TState, TResult>(complete(state)))));
                }

                async ValueTask<Next<TItem, Unit>> PullAsync() {
                    scope.Token.ThrowIfCancellationRequested();
                    bool moved = await cursor.MoveNextAsync().ConfigureAwait(true);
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
