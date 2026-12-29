import { findPackageJSON } from 'node:module';
import { basename, dirname, join, relative } from 'node:path';
import { pathToFileURL } from 'node:url';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { runBenchmarks } from '@rasm/bench/run-benchmarks';
import { API } from '@typescript/native/async';
import { Array, Effect, Record, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const modes = ['profile'] as const;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

(import.meta.main ? runMain : undefined)?.(
    runBenchmarks({
        project: import.meta.dirname,
        ecosystem: 'typescript',
        modes,
        suites: {
            typecheck: Effect.fnUntraced(function* ({ workspace, mode, profiles }) {
                const libraries = join(workspace, 'libs', 'typescript');
                const api = yield* Effect.acquireDisposable(Effect.sync(() => new API({ cwd: workspace })));
                const { projectReferences = [] } = yield* Effect.promise(() => api.parseConfigFile(join(workspace, 'tsconfig.json')));
                const programs = yield* Effect.forEach(projectReferences, ({ path }) =>
                    Effect.map(
                        Effect.promise(() => api.parseConfigFile(path)),
                        ({ fileNames, options }) => {
                            const runtime = basename(path, '.json');
                            const compiler = { ...Struct.omit(options, ['declarationDir', 'outDir', 'plugins']), Effect: undefined, checkers: 1, rootDir: workspace };
                            return Map.groupBy(fileNames, (file) => findPackageJSON('.', pathToFileURL(file)))
                                .entries()
                                .flatMap(([manifest, files]) =>
                                    Array.fromNullishOr(manifest).flatMap((file) => {
                                        const library = relative(libraries, dirname(file));
                                        return library.startsWith('..') ? [] : [{ name: `${library} ${runtime}`, files, options: compiler }];
                                    }),
                                )
                                .toArray();
                        },
                    ),
                );
                yield* mode === 'profile'
                    ? Effect.acquireRelease(
                          Effect.promise(() => api.debug.startCPUProfile(profiles)),
                          () => Effect.promise(() => api.debug.stopCPUProfile()),
                      )
                    : Effect.void;
                return yield* Effect.forEach(
                    programs.flat(),
                    Effect.fnUntraced(function* ({ name, files, options }) {
                        const program = yield* Effect.acquireDisposable(Effect.promise(() => api.createProgram(files, options)));
                        yield* Effect.promise(() => program.getSemanticDiagnostics(files));
                        const { instantiationCount, typeCount, symbolCount } = yield* Effect.promise(() => program.getStatistics());
                        return { name, metrics: Record.map({ type_instantiations: instantiationCount, type_count: typeCount, symbol_count: symbolCount }, (count) => ({ samples: Array.of(count), unit: 'count' as const, budget: 'instructions' as const, sampling: 'exact' as const })) };
                    }, Effect.scoped),
                );
            }, Effect.scoped),
        },
    }).pipe(Effect.provide(layer)),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { modes };
