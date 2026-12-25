import { layerPlatform } from '@effect/platform-browser/BrowserWorker';
import { Effect, Layer } from 'effect';
import { Worker, WorkerError } from 'effect/workers';

// --- [COMPOSITION] ---------------------------------------------------------------------

const reporting = Layer.effect(
    Worker.WorkerPlatform,
    Effect.map(Worker.WorkerPlatform, (platform) => ({
        spawn: <O, I>(id: number) =>
            Effect.map(platform.spawn<O, I>(id), (worker) => ({
                ...worker,
                run: <A, E, R>(...input: Parameters<typeof worker.run<A, E, R>>) => Effect.catchDefect(worker.run(...input), (cause) => Effect.fail(new WorkerError.WorkerError({ reason: new WorkerError.WorkerSpawnError({ message: 'Worker did not start', cause }) }))),
            })),
    })),
).pipe(Layer.provide(layerPlatform));

const workerPlatform = (spawn: (id: number) => globalThis.Worker | MessagePort) =>
    Layer.merge(
        reporting,
        Layer.effect(
            Worker.Spawner,
            Effect.sync(() => new DisposableStack()).pipe(
                Effect.acquireDisposable,
                Effect.map((spawned) => (id: number) => spawned.adopt(spawn(id), (worker) => ('terminate' in worker ? worker.terminate() : worker.close()))),
            ),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { workerPlatform };
