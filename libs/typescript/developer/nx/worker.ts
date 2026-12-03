import { createRequire, registerHooks } from 'node:module';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { parentPort, workerData } from 'node:worker_threads';
import { Array, Cause, Effect, Option, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const importFrom = <A>(specifier: string, from: string) => Effect.tryPromise({ try: (): Promise<A> => import(pathToFileURL(createRequire(from).resolve(specifier)).href), catch: (cause) => new Cause.UnknownError(cause, `${from} resolves no ${specifier}`) });

const answer = <S extends Schema.Decoder<unknown>>(task: S, body: (task: S['Type'], edges: readonly (readonly [url: string, specifier: string])[]) => Effect.fn.Return<{ readonly loaded?: readonly string[]; readonly [field: string]: unknown }, Error>) => {
    const edges: (readonly [url: string, specifier: string])[] = [];
    registerHooks({
        resolve: (specifier, context, nextResolve) => {
            const resolved = nextResolve(specifier, context);
            edges.push([resolved.url, specifier]);
            return resolved;
        },
    });
    return Schema.decodeUnknownEffect(task)(workerData).pipe(
        Effect.flatMap((decoded) => Effect.fnUntraced(body)(decoded, edges)),
        Effect.map(({ loaded = [], ...reply }) => ({ ...reply, loaded: [...loaded, ...Array.getSomes(edges.map(([url]) => Option.liftThrowable(fileURLToPath)(url)))] })),
        Effect.map((message) => parentPort?.postMessage(message)),
        Effect.catchCause((cause) => Effect.die(Cause.prettyErrors(cause)[0])),
        Effect.runPromise,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { answer, importFrom };
