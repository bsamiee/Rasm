import type { Next } from 'claude-code';
import { Cause, Effect, type ManagedRuntime } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const runEffect = <A, E, R, B>(runtime: ManagedRuntime.ManagedRuntime<R, B>, { event, signal }: Pick<Next, 'event' | 'signal'>, effect: Effect.Effect<A, E, R>): Promise<A> =>
    runtime
        .runPromise(
            Effect.tapCause(effect, (cause) => (Cause.hasInterruptsOnly(cause) ? Effect.void : Effect.logWarning('hook failed', cause).pipe(Effect.annotateLogs({ event })))),
            { signal },
        )
        .catch((error: unknown) => {
            signal.throwIfAborted();
            throw error;
        });

// --- [EXPORTS] -------------------------------------------------------------------------

export { runEffect };
