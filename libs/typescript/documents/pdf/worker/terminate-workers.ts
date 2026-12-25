import { Effect, Predicate } from 'effect';
import { Worker } from 'effect/workers';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isTerminable = (worker: unknown): worker is { readonly terminate: () => unknown } => Predicate.hasProperty(worker, 'terminate');

const terminateWorkers = Effect.fnUntraced(function* <A, E, R>(start: Effect.Effect<A, E, R>) {
    const spawn = yield* Worker.Spawner;
    const spawned = yield* Effect.acquireRelease(
        Effect.sync(() => new Set<unknown>()),
        (workers) =>
            Effect.sync(() => {
                [...workers].filter(isTerminable).forEach((worker) => {
                    worker.terminate();
                });
            }),
    );
    return yield* Effect.provideService(start, Worker.Spawner, (id) => {
        const worker = spawn(id);
        spawned.add(worker);
        return worker;
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { terminateWorkers };
