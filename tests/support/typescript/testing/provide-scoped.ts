import { Effect, Exit, Scope } from 'effect';
import type { ProvidedContext } from 'vitest';
import type { TestProject } from 'vitest/node';

// --- [OPERATIONS] ----------------------------------------------------------------------

const provideScoped =
    <Key extends keyof ProvidedContext, E>(key: Key, start: Effect.Effect<ProvidedContext[Key], E, Scope.Scope>) =>
    async (project: TestProject) => {
        const scope = await Effect.runPromise(Scope.make());
        const held = await start.pipe(
            Scope.provide(scope),
            Effect.onError((cause) => Scope.close(scope, Exit.failCause(cause))),
            Effect.runPromise,
        );
        project.provide(key, held);
        return () => Effect.runPromise(Scope.close(scope, Exit.void));
    };

// --- [EXPORTS] -------------------------------------------------------------------------

export { provideScoped };
