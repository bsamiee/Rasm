import { registerHooks } from 'node:module';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { parentPort, workerData } from 'node:worker_threads';
import { Array, Cause, Effect, Option, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Data = Schema.Struct({ module: Schema.String, task: Schema.Unknown });

// --- [COMPOSITION] ---------------------------------------------------------------------

await Effect.gen(function* () {
    const { module, task } = yield* Schema.decodeUnknownEffect(Data)(workerData);
    const { evaluate } = yield* Effect.promise((): Promise<{ readonly evaluate: (task: unknown, edges: readonly (readonly [url: string, specifier: string])[]) => Effect.Effect<{ readonly loaded?: readonly string[] }, Error> }> => import(pathToFileURL(module).href));
    const edges: (readonly [url: string, specifier: string])[] = [];
    registerHooks({
        resolve: (specifier, context, nextResolve) => {
            const resolved = nextResolve(specifier, context);
            edges.push([resolved.url, specifier]);
            return resolved;
        },
    });
    const { loaded = [], ...reply } = yield* evaluate(task, edges);
    parentPort?.postMessage({ ...reply, loaded: [...loaded, ...Array.getSomes(edges.map(([url]) => Option.liftThrowable(fileURLToPath)(url)))] });
}).pipe(
    Effect.catchCause((cause) => Effect.die(Cause.prettyErrors(cause)[0])),
    Effect.runPromise,
);
