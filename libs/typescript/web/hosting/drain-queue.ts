import { type Duration, Effect, Latch, Option } from 'effect';
import type { PersistedQueue } from 'effect/persistence';

// --- [OPERATIONS] ----------------------------------------------------------------------

const drainQueue = <A, R, E, S>(queue: PersistedQueue.PersistedQueue<A, R>, work: (value: A, delivery: { readonly id: string; readonly attempts: number }) => Effect.Effect<unknown, E, S>, { idle }: { readonly idle: Duration.Input }) =>
    Latch.make().pipe(
        Effect.flatMap((started) => {
            const emptied = started.await.pipe(Effect.timeoutOption(idle), Effect.flatMap(Option.match({ onNone: () => Effect.succeedNone, onSome: () => Effect.never })));
            return queue.take((value, delivery) => Effect.andThen(started.open, work(value, delivery))).pipe(Effect.asSome, Effect.raceFirst(emptied));
        }),
        Effect.repeat({ while: Option.isSome }),
        Effect.asVoid,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { drainQueue };
