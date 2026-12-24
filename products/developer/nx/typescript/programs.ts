import { createRequire } from 'node:module';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import type { API, formatDiagnostics, sortAndDeduplicateDiagnostics } from '@typescript/native/async';
import type { serverFS } from '@typescript/native/fs';
import { Array, Cause, Effect, MutableRef, Option, Stream, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const openSolution = Effect.fnUntraced(function* (root: string, compiler: string, solution: string, track: boolean) {
    const require = createRequire(join(root, 'package.json'));
    const load = <A>(entry: string) => Effect.tryPromise({ try: (): Promise<A> => import(pathToFileURL(require.resolve(`${compiler}/${entry}`)).href), catch: (cause) => new Cause.UnknownError(cause, `${compiler} does not resolve ${entry} from ${root}`) });
    const reads = MutableRef.make<readonly string[]>([]);
    const [library, host] = yield* Effect.all(
        [
            load<{ readonly API: typeof API; readonly formatDiagnostics: typeof formatDiagnostics; readonly sortAndDeduplicateDiagnostics: typeof sortAndDeduplicateDiagnostics }>('async'),
            track
                ? Effect.map(
                      load<{ readonly serverFS: typeof serverFS }>('fs'),
                      ({ serverFS: { useOS } }) =>
                          ({
                              fs: {
                                  directoryExists: useOS,
                                  getAccessibleEntries: useOS,
                                  realpath: useOS,
                                  stat: useOS,
                                  writeFile: useOS,
                                  removeFile: useOS,
                                  fileExists: useOS,
                                  readFile: (file: string): typeof useOS => {
                                      MutableRef.update(reads, Array.append(file));
                                      return useOS;
                                  },
                              },
                          }) as const,
                  )
                : Effect.succeed({}),
        ],
        { concurrency: 'unbounded' },
    );
    const api = yield* Effect.acquireDisposable(Effect.sync(() => new library.API({ cwd: root, ...host })));
    const entry = resolve(root, solution);
    const programs = yield* Stream.runCollect(
        Stream.paginate({ paths: [entry], seen: new Set([entry]) }, ({ paths, seen }) =>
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
                            configs: MutableRef.getAndSet(reads, []),
                        })),
                    { concurrency: track ? 1 : 'unbounded' },
                ),
                (parsed) => {
                    const next = Array.dedupe(parsed.flatMap(Struct.get('references'))).filter((path) => !seen.has(path));
                    return [parsed, Option.liftPredicate({ paths: next, seen: seen.union(new Set(next)) }, () => Array.isReadonlyArrayNonEmpty(next))] as const;
                },
            ),
        ),
    );
    return { api, library, programs };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openSolution };
