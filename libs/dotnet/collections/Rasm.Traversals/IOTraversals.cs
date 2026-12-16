namespace Rasm.Traversals;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class IOTraversals {
    extension<T>(IO<T> body) {

        public IO<T> Ensuring<TCleanup>(K<IO, TCleanup> cleanup)
            => IO.env.Bind(scope => use(IO.pure(cleanup), static held => held.As().Map(unit))
                .Bind(_ => IO.liftVAsync(() => body.RunAsync(scope)))
                .Bracket());
    }
}
