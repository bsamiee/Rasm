namespace Rasm.Traversals;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class IOCancellation {
    extension<T>(K<IO, T> body) {
        public IO<T> Uninterrupted => IO.liftVAsync(scope => body.RunAsync(EnvIO.New(scope.Resources, CancellationToken.None, scope.Source, scope.SyncContext)));

        public IO<T> Ensuring<TCleanup>(K<IO, TCleanup> cleanup)
            => IO.env.Bind(scope => (
                from outcome in IO.liftVAsync(() => body.RunAsync(scope)).Try().runFin.As()
                from cleaned in cleanup.As().Try().runFin.As()
                from result in IO.lift((outcome, cleaned).Apply(static (value, _) => value).As())
                select result).Uninterrupted);
    }
}
