import { createRequire } from 'node:module';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import type { API, formatDiagnostics, sortAndDeduplicateDiagnostics } from '@typescript/native/async';
import { Array, Cause, Effect, Option, Stream, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const openSolution = Effect.fnUntraced(function* (root: string, compiler: string, solution: string) {
    const library = yield* Effect.tryPromise({
        try: (): Promise<{ readonly API: typeof API; readonly formatDiagnostics: typeof formatDiagnostics; readonly sortAndDeduplicateDiagnostics: typeof sortAndDeduplicateDiagnostics }> => import(pathToFileURL(createRequire(join(root, 'package.json')).resolve(`${compiler}/async`)).href),
        catch: (cause) => new Cause.UnknownError(cause, `${compiler} does not resolve async from ${root}`),
    });
    const api = yield* Effect.acquireDisposable(Effect.sync(() => new library.API({ cwd: root })));
    const entry = resolve(root, solution);
    const parsedConfigs = yield* Stream.runCollect(
        Stream.paginate({ paths: [entry], visited: new Set([entry]) }, ({ paths, visited }) =>
            Effect.map(
                Effect.forEach(
                    paths,
                    (path) =>
                        Effect.map(Effect.tryPromise({ try: () => api.parseConfigFile(path), catch: (cause) => new Cause.UnknownError(cause, `the compiler refused ${path}`) }), ({ fileNames, options, errors, projectReferences = [] }) => ({
                            path,
                            files: new Set<string>(fileNames),
                            options,
                            errors,
                            references: projectReferences.map(Struct.get('path')),
                        })),
                    { concurrency: 'unbounded' },
                ),
                (configs) => {
                    const next = Array.dedupe(configs.flatMap(Struct.get('references'))).filter((path) => !visited.has(path));
                    return [configs, Array.isReadonlyArrayNonEmpty(next) ? Option.some({ paths: next, visited: visited.union(new Set(next)) }) : Option.none()] as const;
                },
            ),
        ),
    );
    return { api, library, parsedConfigs };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openSolution };
