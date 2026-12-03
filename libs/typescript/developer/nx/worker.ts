import { createRequire, registerHooks } from 'node:module';
import { sep } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { parentPort, workerData } from 'node:worker_threads';
import { Array, Cause, Effect, Option, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const imported = <A>(specifier: string, from: string) => Effect.tryPromise({ try: (): Promise<A> => import(pathToFileURL(createRequire(from).resolve(specifier)).href), catch: (cause) => new Cause.UnknownError(cause, `${from} resolves no ${specifier}`) });

const source = (url: string) => Option.filter(Option.liftThrowable(fileURLToPath)(url), (at) => !at.split(sep).includes('node_modules'));

const answer = <S extends Schema.Decoder<unknown>>(task: S, body: (task: S['Type'], edges: readonly (readonly [url: string, specifier: string, parent: string])[]) => Effect.fn.Return<{ readonly loaded?: readonly string[]; readonly [field: string]: unknown }, Error>) => {
    const edges: (readonly [url: string, specifier: string, parent: string])[] = [];
    registerHooks({
        resolve: (specifier, context, nextResolve) => {
            const resolved = nextResolve(specifier, context);
            edges.push(...(context.parentURL === undefined ? [] : [[resolved.url, specifier, context.parentURL] as const]));
            return resolved;
        },
    });
    return Schema.decodeUnknownEffect(task)(workerData).pipe(
        Effect.flatMap((decoded) => Effect.fnUntraced(body)(decoded, edges)),
        Effect.map(({ loaded = [], ...reply }) => ({
            reply,
            loaded: [...loaded, ...Array.getSomes(edges.map(([url]) => source(url)))],
            imports: Array.getSomes(edges.map(([, specifier, parent]) => Option.map(source(parent), (from) => [specifier, from] as const))),
        })),
        Effect.map((message) => parentPort?.postMessage(message)),
        Effect.catchCause((cause) => Effect.die(Cause.prettyErrors(cause)[0])),
        Effect.runPromise,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { answer, imported };
