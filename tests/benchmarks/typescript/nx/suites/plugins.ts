import { ProfileReport } from '@rasm/nx/benchmark/profile';
import { Sample } from '@rasm/nx/benchmark/sample';
import { NxError } from '@rasm/nx/errors';
import { benchmarkDigest } from '@rasm/testing/nx/digest';
import { GraphSession } from '@rasm/testing/nx/graph-session';
import { Array, Effect, FileSystem, Number, Order, Record, Struct } from 'effect';
import { capabilitiesOfConfiguredPlugins } from 'nx/src/project-graph/plugins/get-plugins';
import type { BenchmarkEntry } from '#/benchmark-entry';
import type { Context } from '#/context';
import { runProfile } from '#/runs';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOOKS = { load_ms: 'pluginsLoad', create_nodes_ms: 'pluginsCreateNodes', create_dependencies_ms: 'pluginsCreateDependencies' } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const pluginsSuite = {
    name: 'plugins',
    run: Effect.fnUntraced(function* ({ mode, graph, workspaceRoot, nxJson }: Context) {
        const expected = Array.sort(Record.keys(graph.nodes), Order.String);
        const measure = Effect.fnUntraced(function* (name: 'cold' | 'warm') {
            const count = runProfile(mode)[name].minRuns;
            const fs = yield* FileSystem.FileSystem;
            const session = yield* GraphSession.open('false');
            yield* Effect.when(session.showProjects().pipe(Effect.flatMap(({ stdout }) => GraphSession.verifyProjects(expected)(stdout))), Effect.succeed(name === 'warm'));
            return yield* Effect.forEach(
                Array.makeBy(count, (index) => index),
                Effect.fnUntraced(function* (iteration) {
                    yield* Effect.when(session.clear(), Effect.succeed(name === 'cold'));
                    const perfDir = yield* fs.makeTempDirectoryScoped({ prefix: `nx-bench-plugins-${iteration}-` });
                    const output = yield* session.showProjects({ NX_PERF_LOGGING: perfDir });
                    yield* GraphSession.verifyProjects(expected)(output.stdout);
                    yield* session.reset();
                    return ProfileReport.aggregate(yield* ProfileReport.read(perfDir));
                }, Effect.scoped),
            );
        }, Effect.scoped);
        const measured = yield* Effect.all({ cold: measure('cold'), warm: measure('warm') });
        const { cold, warm } = measured;
        const pluginWork = (reports: typeof warm) => reports.map((report) => Number.sumAll(Record.values(HOOKS).flatMap((hook) => Record.values(report[hook]))));
        const separation = Sample.of(pluginWork(warm)).compare(Sample.of(pluginWork(cold)));
        yield* Effect.filterOrFail(
            Effect.succeed(separation),
            ({ pValue, shift }) => pValue < 0.01 && shift > 0,
            () => NxError.of({ _tag: 'Refused', detail: `cold and warm plugin graph regimes did not separate (p=${separation.pValue}, shift=${separation.shift})` }, 'plugins'),
        ).pipe(Effect.when(Effect.succeed(mode !== 'smoke')));
        const configured = (nxJson.plugins ?? []).map((plugin) => (typeof plugin === 'string' ? plugin : plugin.plugin));
        const capabilities = yield* Effect.tryPromise({
            try: () => capabilitiesOfConfiguredPlugins(nxJson, workspaceRoot),
            catch: NxError.from({ _tag: 'Refused', detail: 'cannot read configured plugin capabilities' }, workspaceRoot),
        });
        yield* Effect.filterOrFail(
            Effect.succeed(configured),
            (plugins) => plugins.length > 0 && capabilities.length >= plugins.length,
            () => NxError.of({ _tag: 'Missing', expected: 'configured plugin capabilities' }, workspaceRoot),
        );
        const plugins = Array.zip(configured, capabilities).map(([name, caps]) => ({
            name,
            hooks: ['load_ms' as const, ...Array.fromNullishOr(caps.createNodesPattern === undefined ? undefined : ('create_nodes_ms' as const)), ...Array.fromNullishOr(caps.hasCreateDependencies ? ('create_dependencies_ms' as const) : undefined)],
        }));
        const benchmarks = yield* Effect.forEach(Record.toEntries(measured), ([name, samples]) =>
            Effect.forEach(
                plugins,
                Effect.fnUntraced(function* ({ name: plugin, hooks }) {
                    const metrics = yield* Effect.forEach(
                        hooks,
                        Effect.fnUntraced(function* (metric) {
                            const values = yield* Effect.forEach(samples, (row) =>
                                Effect.fromOption(Record.get(row[HOOKS[metric]], plugin)).pipe(
                                    Effect.mapError(() => NxError.of({ _tag: 'Missing', expected: `plugin ${metric} performance span` }, plugin)),
                                    Effect.filterOrFail(
                                        (value) => globalThis.Number.isFinite(value) && value >= 0,
                                        (value) => NxError.of({ _tag: 'Refused', detail: `invalid ${metric} duration ${value}` }, plugin),
                                    ),
                                ),
                            );
                            return yield* Array.match(values, {
                                onEmpty: () => NxError.of({ _tag: 'Missing', expected: `${metric} samples` }, plugin),
                                onNonEmpty: (series) => Effect.succeed([metric, { samples: series, unit: 'ms', budget: 'latency' }] as const),
                            });
                        }),
                    );
                    return {
                        name: `plugin:${plugin}:${name}`,
                        digest: benchmarkDigest([plugin, ...hooks, GraphSession.digest(expected)].join('\n')),
                        metrics: Record.fromEntries(metrics),
                    } satisfies BenchmarkEntry;
                }),
            ),
        );
        return { benchmarks: Array.flatten(benchmarks), details: { plugins: plugins.map(Struct.get('name')), separation } };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { pluginsSuite };
