namespace Rasm.Traversals;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Effects {

    // --- [SEQUENCING]

    extension<TItem>(Seq<TItem> items) {
        public IO<TState> FoldWhileM<TState>(TState initial, Func<TState, TItem, IO<Next<TState, TState>>> step)
            => IO.lift(() => Monad.recur<IO, (TState State, Seq<TItem> Remaining), TState>(
                (initial, items),
                current => current.Remaining.Match(
                    Empty: () => IO.pure(Next.Done<(TState State, Seq<TItem> Remaining), TState>(current.State)),
                    Tail: (head, tail) => IO.liftVAsync(scope => scope.Token.IsCancellationRequested
                        ? ValueTask.FromCanceled<Next<TState, TState>>(scope.Token)
                        : step(current.State, head).RunAsync(scope)).Map(next => next.Match(
                        state => Next.Loop<(TState State, Seq<TItem> Remaining), TState>((state, tail)),
                        Next.Done<(TState State, Seq<TItem> Remaining), TState>)))).As()).Flatten();

        public IO<TState> FoldM<TState>(TState initial, Func<TState, TItem, IO<TState>> step)
            => items.FoldWhileM(initial, (state, item) => step(state, item).Map(Next.Loop<TState, TState>));

        public IO<Seq<TResult>> MapM<TResult>(Func<TItem, IO<TResult>> step)
            => items.FoldM(Seq<TResult>(), (results, item) => step(item).Map(results.Add));

        public IO<Unit> IterM(Func<TItem, IO<Unit>> step) => items.FoldM(unit, (_, item) => step(item));

        public IO<Seq<TResult>> ChooseM<TResult>(Func<TItem, IO<Option<TResult>>> step)
            => items.FoldM(Seq<TResult>(), (results, item) => step(item).Map(choice => choice.Fold(results, static (acc, value) => acc.Add(value))));

        public IO<Seq<TItem>> FilterM(Func<TItem, IO<bool>> predicate)
            => items.FoldM(Seq<TItem>(), (results, item) => predicate(item).Map(keep => keep ? results.Add(item) : results));

        public IO<Option<TItem>> FindM(Func<TItem, IO<bool>> predicate)
            => items.FoldWhileM(
                Option<TItem>.None,
                (_, item) => predicate(item).Map(matched => matched
                    ? Next.Done<Option<TItem>, Option<TItem>>(Some(item))
                    : Next.Loop<Option<TItem>, Option<TItem>>(None)));

        public IO<bool> ExistsM(Func<TItem, IO<bool>> predicate) => items.FindM(predicate).Map(static found => found.IsSome);

        public IO<bool> ForAllM(Func<TItem, IO<bool>> predicate) => items.FindM(item => predicate(item).Map(static passed => !passed)).Map(static failed => failed.IsNone);
    }

    // --- [CANCELLATION]

    extension<T>(K<IO, T> body) {
        public IO<T> Uninterrupted => IO.liftVAsync(scope => RunUncancelledAsync(body, scope));

        public IO<T> Ensuring<TCleanup>(K<IO, TCleanup> cleanup) => body.Ensuring(_ => cleanup);

        public IO<T> Ensuring<TCleanup>(Func<Fin<T>, K<IO, TCleanup>> cleanup)
            => IO.liftVAsync(scope => RunUncancelledAsync(IO.liftVAsync(() => body.RunAsync(scope)).Finished(cleanup, scope.Token), scope));

        private IO<T> Finished<TCleanup>(Func<Fin<T>, K<IO, TCleanup>> cleanup, CancellationToken cancellationToken)
            => (from outcome in body.As().Try().runFin.As()
                from cleaned in IO.lift(() => cleanup(outcome).As()).Flatten().Try().runFin.As()
                select (outcome, cleaned).Apply(static (value, _) => value).As())
                .Bind(result => result.Match(
                    Succ: IO.pure,
                    Fail: error => cancellationToken.IsCancellationRequested && error == Errors.Cancelled
                        ? IO.liftVAsync(() => ValueTask.FromCanceled<T>(cancellationToken))
                        : IO.fail<T>(error)));
    }

    // --- [RESOURCES]

    extension<T>(K<IO, T> acquire) {
        public IO<TResult> Using<TResult>(Func<T, K<IO, TResult>> body, Func<T, K<IO, Unit>> release) => acquire.Using(body, (held, _) => release(held));

        public IO<TResult> Using<TResult>(Func<T, K<IO, TResult>> body, Func<T, Fin<TResult>, K<IO, Unit>> release)
            => IO.liftVAsync(scope => RunUncancelledAsync(
                IO.liftVAsync(() => acquire.RunAsync(scope))
                    .Bind(held => IO.liftVAsync(() => body(held).As().Bracket().RunAsync(scope)).Finished(outcome => release(held, outcome), scope.Token)),
                scope));

        public IO<TResult> Transferring<TResult>(Func<T, K<IO, TResult>> body, Func<T, K<IO, Unit>> release)
            => acquire.Using(body, (held, outcome) => outcome.Match(Succ: static _ => unitIO, Fail: _ => release(held).As()));
    }

    extension<T>(K<IO, T> acquire) where T : IAsyncDisposable {
        public IO<TResult> Using<TResult>(Func<T, K<IO, TResult>> body) => acquire.Using(body, static held => IO.liftVAsync(() => held.DisposeAsync().ToUnit()));

        public IO<TResult> Transferring<TResult>(Func<T, K<IO, TResult>> body) => acquire.Transferring(body, static held => IO.liftVAsync(() => held.DisposeAsync().ToUnit()));
    }

    private static ValueTask<T> RunUncancelledAsync<T>(K<IO, T> body, EnvIO scope) => body.RunAsync(EnvIO.New(scope.Resources, CancellationToken.None, scope.Source, scope.SyncContext));
}
