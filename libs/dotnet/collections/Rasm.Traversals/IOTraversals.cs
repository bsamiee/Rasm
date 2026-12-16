namespace Rasm.Traversals;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class IOTraversals {
    extension<T>(IO<T> body) {

        public IO<T> Ensuring<TCleanup>(K<IO, TCleanup> cleanup)
            => IO.env.Bind(scope => IO.liftVAsync(() => (
                        from outcome in IO.liftVAsync(() => body.RunAsync(scope)).Try().Run().As()
                        from cleaned in cleanup.As().Try().Run().As()
                        select outcome.Bind(value => cleaned.Map(_ => value)))
                    .RunAsync(EnvIO.New(scope.Resources, CancellationToken.None, scope.Source, scope.SyncContext)))
                .Bind(static settled => IO.lift(settled)));
    }
}
