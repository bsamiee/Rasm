namespace Rasm.Traversals;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Effects {

    // --- [SEQUENCING]

    extension<TItem>(Seq<TItem> items) {
        public IO<Seq<TResult>> MapM<TResult>(Func<TItem, IO<TResult>> step) => items.FoldM(Seq<TResult>(), (results, item) => step(item).Map(results.Add));

        public IO<Unit> IterM(Func<TItem, IO<Unit>> step) => items.FoldM(unit, (_, item) => step(item));

        public IO<TState> FoldM<TState>(TState initial, Func<TState, TItem, IO<TState>> step) => IO.lift(() => Foldable.foldM(step, initial, items).As()).Flatten();
    }

    // --- [CANCELLATION]

    extension<T>(K<IO, T> body) {
        public IO<T> Uninterrupted => IO.liftVAsync(scope => body.RunAsync(EnvIO.New(scope.Resources, CancellationToken.None, scope.Source, scope.SyncContext)));

        public IO<T> Ensuring<TCleanup>(K<IO, TCleanup> cleanup) => IO.env.Bind(scope => IO.liftVAsync(() => body.RunAsync(scope)).Finished(_ => cleanup).Uninterrupted);

        private IO<T> Finished<TCleanup>(Func<Fin<T>, K<IO, TCleanup>> cleanup)
            => from outcome in body.As().Try().runFin.As()
               from cleaned in IO.lift(() => cleanup(outcome).As()).Flatten().Try().runFin.As()
               from result in IO.lift((outcome, cleaned).Apply(static (value, _) => value).As())
               select result;
    }

    // --- [RESOURCES]

    extension<T>(K<IO, T> acquire) {
        public IO<TResult> Using<TResult>(Func<T, K<IO, TResult>> body, Func<T, K<IO, Unit>> release) => acquire.Using(body, (held, _) => release(held));

        public IO<TResult> Using<TResult>(Func<T, K<IO, TResult>> body, Func<T, Fin<TResult>, K<IO, Unit>> release)
            => IO.env.Bind(scope => IO.liftVAsync(() => acquire.RunAsync(scope))
                .Bind(held => IO.liftVAsync(() => body(held).As().Bracket().RunAsync(scope)).Finished(outcome => release(held, outcome)))
                .Uninterrupted);
    }

    extension<T>(K<IO, T> acquire) where T : IAsyncDisposable {
        public IO<TResult> Using<TResult>(Func<T, K<IO, TResult>> body) => acquire.Using(body, static held => IO.liftVAsync(() => held.DisposeAsync().ToUnit()));

        public IO<TResult> Transferring<TResult>(Func<T, K<IO, TResult>> body) => acquire.Using(body, static (held, result) => when(result.IsFail, IO.liftVAsync(() => held.DisposeAsync().ToUnit())));
    }
}
