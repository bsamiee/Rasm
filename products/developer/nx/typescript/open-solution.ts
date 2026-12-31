import { createRequire } from 'node:module';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import type { API, formatDiagnostics, sortAndDeduplicateDiagnostics } from '@typescript/native/async';
import type { createFileSystemFromSnapshot, createFileSystemLayer } from '@typescript/native/fs';
import { Cause, Effect, Option, Stream, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const SCRIPT = /\.(?:[cm]?[jt]s|[jt]sx)$/v;

// --- [TYPES] ---------------------------------------------------------------------------

type CompilerModules = {
    readonly async: { readonly API: typeof API; readonly formatDiagnostics: typeof formatDiagnostics; readonly sortAndDeduplicateDiagnostics: typeof sortAndDeduplicateDiagnostics };
    readonly fs: { readonly createFileSystemFromSnapshot: typeof createFileSystemFromSnapshot; readonly createFileSystemLayer: typeof createFileSystemLayer };
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const openSolution = Effect.fnUntraced(function* (root: string, compiler: string, solution: string) {
    const require = createRequire(join(root, 'package.json'));
    const load = <K extends keyof CompilerModules>(subpath: K) => Effect.tryPromise({ try: (): Promise<CompilerModules[K]> => import(pathToFileURL(require.resolve(`${compiler}/${subpath}`)).href), catch: (cause) => new Cause.UnknownError(cause, `${compiler} does not resolve ${subpath} from ${root}`) });
    const library = yield* load('async');
    const api = yield* Effect.acquireDisposable(Effect.try({ try: () => new library.API({ cwd: root }), catch: (cause) => new Cause.UnknownError(cause, `${compiler} failed to start in ${root}`) }));
    const entry = new Set([resolve(root, solution)]);

    const parse = Effect.fnUntraced(function* (path: string) {
        const { fileNames, options, errors, projectReferences = [] } = yield* Effect.tryPromise({ try: () => api.parseConfigFile(path), catch: (cause) => new Cause.UnknownError(cause, `the compiler refused ${path}`) });
        const references = projectReferences.map((reference) => resolve(reference.path, reference.path.endsWith('.json') ? '' : 'tsconfig.json'));
        return { path, files: fileNames.filter((file) => SCRIPT.test(file)), options, errors, references };
    });

    const parsedConfigs = yield* Stream.runCollect(
        Stream.paginate({ paths: entry, visited: entry }, ({ paths, visited }) =>
            Effect.map(Effect.forEach(paths, parse, { concurrency: 'unbounded' }), (configs) => {
                const next = new Set(configs.flatMap(Struct.get('references'))).difference(visited);
                return [configs, next.size === 0 ? Option.none() : Option.some({ paths: next, visited: visited.union(next) })] as const;
            }),
        ),
    );

    return { api, library, parsedConfigs, loadFileSystem: load('fs') };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openSolution };
