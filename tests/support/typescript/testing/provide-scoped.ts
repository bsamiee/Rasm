import { Effect, Exit, Scope } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const provideScoped =
    <Key extends string, A, E>(key: Key, start: Effect.Effect<A, E, Scope.Scope>) =>
    async (project: { readonly provide: (key: Key, value: A) => void }) => {
        const scope = Scope.makeUnsafe();
        await start.pipe(
            Effect.tap((held) => Effect.sync(() => project.provide(key, held))),
            Scope.provide(scope),
            Effect.onError((cause) => Scope.close(scope, Exit.failCause(cause))),
            Effect.runPromise,
        );
        return () => Effect.runPromise(Scope.close(scope, Exit.void));
    };

// --- [EXPORTS] -------------------------------------------------------------------------

export { provideScoped };
