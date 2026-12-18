namespace Rasm.Traversals;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Effects {

    // --- [SEQUENCING]

    extension<TItem>(Seq<TItem> items) {
        public IO<Seq<TResult>> MapM<TResult>(Func<TItem, IO<TResult>> step) => items.FoldM(Seq<TResult>(), (results, item) => step(item).Map(results.Add));

        public IO<TState> FoldM<TState>(TState initial, Func<TState, TItem, IO<TState>> step) => IO.lift(() => Foldable.foldM(step, initial, items).As()).Flatten();
    }

    // --- [CANCELLATION]

    extension<T>(K<IO, T> body) {
        public IO<T> Uninterrupted => IO.liftVAsync(scope => body.RunAsync(EnvIO.New(scope.Resources, CancellationToken.None, scope.Source, scope.SyncContext)));

        public IO<T> Ensuring<TCleanup>(K<IO, TCleanup> cleanup)
            => IO.env.Bind(scope => (
                from outcome in IO.liftVAsync(() => body.RunAsync(scope)).Try().runFin.As()
                from cleaned in cleanup.As().Try().runFin.As()
                from result in IO.lift((outcome, cleaned).Apply(static (value, _) => value).As())
                select result).Uninterrupted);
    }

    // --- [RESOURCES]

    extension<T>(K<IO, T> acquire) {
        public IO<TResult> Using<TResult>(Func<T, K<IO, TResult>> body, Func<T, K<IO, Unit>> release)
            => IO.env.Bind(scope => IO.liftVAsync(() => acquire.RunAsync(scope))
                .Bind(held => IO.liftVAsync(() => body(held).As().Bracket().RunAsync(scope)).Ensuring(release(held)))
                .Uninterrupted);
    }

    extension<T>(K<IO, T> acquire) where T : IAsyncDisposable {
        public IO<TResult> Using<TResult>(Func<T, K<IO, TResult>> body) => acquire.Using(body, static held => IO.liftVAsync(() => held.DisposeAsync().ToUnit()));
    }
}
