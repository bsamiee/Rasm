import { Cause, type Duration, Effect, Latch, Option, Predicate } from 'effect';
import type { PersistedQueue } from 'effect/persistence';
import { HostingError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const drainQueue = <A, R, E, S>(queue: PersistedQueue.PersistedQueue<A, R>, work: (value: A, delivery: { readonly id: string; readonly attempts: number }) => Effect.Effect<unknown, E, S>, { idle }: { readonly idle: Duration.Input }) =>
    Latch.make().pipe(
        Effect.flatMap((startLatch) => {
            const idleTimeout = startLatch.await.pipe(Effect.timeoutOption(idle), Effect.flatMap(Option.match({ onNone: () => Effect.succeedNone, onSome: () => Effect.never })));
            return queue
                .take((value, delivery) => Effect.andThen(startLatch.open, work(value, delivery)).pipe(Effect.catchCauseIf(Predicate.not(Cause.hasInterruptsOnly), HostingError.from({ _tag: 'Unavailable' }, `delivery ${delivery.id}, attempt ${delivery.attempts}`))))
                .pipe(Effect.catchTag('HostingError', Effect.logWarning), Effect.asSome, Effect.raceFirst(idleTimeout));
        }),
        Effect.repeat({ while: Option.isSome }),
        Effect.asVoid,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { drainQueue };
