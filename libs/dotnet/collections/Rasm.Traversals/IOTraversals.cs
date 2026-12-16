namespace Rasm.Traversals;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class IOTraversals {
    extension<T>(IO<T> body) {

        public IO<T> Uninterrupted
            => IO.liftVAsync(environment => body.RunAsync(EnvIO.New(environment.Resources, CancellationToken.None, environment.Source, environment.SyncContext)));

        public IO<T> Ensuring<TCleanup>(K<IO, TCleanup> cleanup)
            => IO.env.Bind(scope => (
                from outcome in IO.liftVAsync(() => body.RunAsync(scope)).Try().Run().As()
                from cleaned in cleanup.As().Try().Run().As()
                from value in IO.lift(outcome.Bind(held => cleaned.Map(_ => held)))
                select value).Uninterrupted);
    }
}
