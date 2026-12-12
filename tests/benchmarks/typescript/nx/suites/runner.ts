import { join } from 'node:path';
import { execPath } from 'node:process';
import { stripVTControlCharacters } from 'node:util';
import type { ProjectGraph } from '@nx/devkit';
import { Sample } from '@rasm/nx/benchmark/sample';
import { NxError } from '@rasm/nx/errors';
import { run } from '@rasm/process/child/run';
import { benchmarkDigest } from '@rasm/testing/nx/digest';
import { GraphSession } from '@rasm/testing/nx/graph-session';
import { Hyperfine } from '@rasm/testing/nx/hyperfine';
import { WorkspaceEnv } from '@rasm/testing/nx/workspace-env';
import { Array, Cause, Effect, Option, Order, Predicate, Record, Result, Struct } from 'effect';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { formatTargetsAndProjects } from 'nx/src/tasks-runner/life-cycles/formatting-utils';
import type { TestUserConfig } from 'vitest/config';
import { resolveConfig } from 'vitest/node';
import type { BenchmarkEntry } from '#/benchmark-entry';
import type { Context } from '#/context';
import manifest from '#/package.json' with { type: 'json' };
import { runProfile } from '#/runs';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VITEST_NODE_SAMPLE7 = ['@rasm/test-format', '@rasm/test-color', '@rasm/test-vector', '@rasm/test-process', '@rasm/test-rpc', '@rasm/test-macos-automation', '@rasm/test-object-model'] as const;

const SUITES: Record.ReadonlyRecord<string, { readonly executors: readonly string[]; readonly targets: readonly string[]; readonly limit?: number; readonly batchCount?: number }> = {
    'typescript:check:sample20': { executors: ['@rasm/nx-typescript:check'], targets: ['check'], limit: 20, batchCount: 1 },
    'typescript:check:full': { executors: ['@rasm/nx-typescript:check'], targets: ['check'], batchCount: 1 },
    'typescript:check:publishable': { executors: ['@rasm/nx-typescript:check'], targets: ['check--typescript'], batchCount: 1 },
    'rust:cargo:check': { executors: ['@rasm/nx-rust:cargo'], targets: ['check', 'check--clippy'] },
    'dotnet:build': { executors: ['@rasm/nx-dotnet:build'], targets: ['build', 'build--dotnet'] },
    'vitest:test': { executors: ['@rasm/nx-vitest:test'], targets: ['test', 'test--vitest'], limit: 12 },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const isOxlintTarget = ({ executor, options }: { readonly executor: string; readonly options?: unknown }) => executor !== '@rasm/nx-typescript:check' || options === undefined || (Predicate.hasProperty(options, 'oxlint') && options.oxlint !== undefined);

const discoverSuites = (graph: ProjectGraph, priorProjects: Record.ReadonlyRecord<string, readonly string[]> = {}) => {
    const rows = Record.toEntries(graph.nodes)
        .filter(([, { data }]) => data.root !== '.')
        .toSorted(Order.mapInput(Order.String, ([project]) => project))
        .flatMap(([project, { data }]) => Record.toEntries(data.targets ?? {}).flatMap(([target, { executor, options }]: readonly [string, { readonly executor?: string | undefined; readonly options?: unknown }]) => Array.fromNullishOr(executor).map((name) => ({ project, data, target, executor: name, options }))));
    const computed = Record.toEntries(SUITES).flatMap(([id, { executors, targets, limit = Infinity, ...bounds }]) => {
        const prior = new Set(limit < Infinity ? (priorProjects[id] ?? []) : []);
        const preferred = Array.dedupeWith(
            rows
                .filter(
                    ({ project, data, target, executor, options }) =>
                        targets.includes(target) && executors.includes(executor) && isOxlintTarget({ executor, options }) && !(target.startsWith('test') && (project === manifest.name || project === '@rasm/test-nx-graph' || data.tags?.includes('docker') === true || data.metadata?.['host'] !== undefined)),
                )
                .toSorted(Order.mapInput(Order.Number, ({ target }) => targets.indexOf(target))),
            (left, right) => left.project === right.project,
        );
        return Record.values(Array.groupBy(preferred, Struct.get('target')))
            .toSorted(
                Order.combine(
                    Order.mapInput(Order.flip(Order.Number), (group) => group.length),
                    Order.mapInput(Order.String, (group) => Array.headNonEmpty(group).target),
                ),
            )
            .slice(0, 1)
            .map((group) => {
                const held = new Set(group.map(Struct.get('project')));
                const kept = prior.intersection(held);
                return { id, ...bounds, ...Struct.pick(Array.headNonEmpty(group), ['executor', 'target']), projects: [...kept, ...held.difference(kept)].slice(0, limit).toSorted(Order.String) };
            });
    });
    const oxlintProjects = new Set(rows.filter(({ executor, options }) => executor === '@rasm/nx-typescript:check' && isOxlintTarget({ executor, options })).map(Struct.get('project')));
    const fullProjects = new Set(computed.find(({ id }) => id === 'typescript:check:full')?.projects);
    const publishableProjects = new Set(computed.find(({ id }) => id === 'typescript:check:publishable')?.projects);
    const covered = fullProjects.union(publishableProjects);
    return fullProjects.isDisjointFrom(publishableProjects) && covered.size === oxlintProjects.size && oxlintProjects.isSubsetOf(covered)
        ? Result.succeed(computed)
        : Result.fail(NxError.of({ _tag: 'Refused', detail: `Check suites must form a disjoint partition of all ${oxlintProjects.size} Oxlint non-root TypeScript projects` }, 'runner'));
};

const measureBatch = Effect.fnUntraced(function* (
    {
        id,
        executor,
        target,
        projects,
        batchCount,
    }: {
        readonly id: string;
        readonly executor: string;
        readonly target: string;
        readonly projects: readonly string[];
        readonly batchCount?: number;
    },
    { graph, nxJson, mode, compareUnbatched, profileDir }: Context,
) {
    const subject = `runner:${id}`;
    const args = ['run-many', `--targets=${target}`, `--projects=${projects.join(',')}`, '--skip-nx-cache', '--exclude-task-dependencies'];
    const tasks = Record.values(createTaskGraph(graph, {}, [...projects], [target], undefined, {}, true).tasks);
    const expectedSummary = stripVTControlCharacters(`Successfully ran ${formatTargetsAndProjects([...projects], [target], tasks)}`);
    if (!(tasks.length === projects.length && tasks.length > 0)) {
        return yield* NxError.of({ _tag: 'Refused', detail: 'run-many task coverage differs from selected projects' }, subject);
    }

    const session = yield* GraphSession.open('false');
    const prerequisites = Record.values(createTaskGraph(graph, {}, [...projects], [target], undefined, {}).tasks)
        .filter((task) => !(task.target.target === target && projects.includes(task.target.project)) && graph.nodes[task.target.project]?.data.targets?.[task.target.target]?.executor !== executor)
        .map(Struct.get('target'));
    if (!target.startsWith('build') && Array.isReadonlyArrayNonEmpty(prerequisites)) {
        yield* Effect.forEach(
            Record.toEntries(Array.groupBy(prerequisites, Struct.get('target'))).toSorted(Order.mapInput(Order.String, ([name]) => name)),
            ([name, held]) =>
                run(
                    [
                        execPath,
                        WorkspaceEnv.nx,
                        'run-many',
                        `--targets=${name}`,
                        `--projects=${Array.dedupe(held.map(Struct.get('project')))
                            .toSorted(Order.String)
                            .join(',')}`,
                    ],
                    { env: WorkspaceEnv.clean({ ...session.variables, NX_BATCH_MODE: 'true' }), extendEnv: false },
                ),
            { discard: true },
        );
    }
    const prime = (held: GraphSession) => held.showProjects().pipe(Effect.flatMap(({ stdout }) => GraphSession.verifyProjects(Record.keys(graph.nodes).toSorted(Order.String))(stdout)));
    yield* prime(session);
    const { batch } = runProfile(mode);
    const spec = {
        args,
        runs: batch,
        traced: { graph, nxJson },
        ...(profileDir !== undefined && { profileDir }),
        verify: (stdout: string) => {
            const lines = new Set(
                stripVTControlCharacters(stdout)
                    .split(/\r?\n/u)
                    .map((line) => line.trim()),
            );
            const observed = projects.filter((project) => lines.has(`- ${project}`));
            const success = Array.fromIterable(lines).some((line) => line.endsWith(expectedSummary));
            return success && observed.length === projects.length
                ? Effect.succeed(benchmarkDigest(`${expectedSummary}\n${observed.join('\n')}`))
                : Effect.fail(NxError.of({ _tag: 'Refused', detail: 'run-many did not report successful completion of every selected project', findings: [`Expected: ${expectedSummary}; observed projects: ${observed.join(', ')}`] }, subject));
        },
    };
    const measured = yield* Hyperfine.run({
        ...spec,
        variables: { ...session.variables, NX_BATCH_MODE: 'true', NX_TASKS_RUNNER_DYNAMIC_OUTPUT: 'false' },
        label: subject,
    });
    const trace = yield* Effect.fromOption(measured.trace).pipe(Effect.mapError(() => NxError.of({ _tag: 'Missing', expected: 'Nx diagnostic task trace' }, subject)));
    const { batchInvocations } = measured.timingsMs;
    const mean = Sample.of(measured.wallClockSamples).mean();
    const findings = [
        ...(mean <= 0 ? ['non-positive measured wall-clock'] : []),
        ...(batchInvocations === 0 ? ['no batch invocation recorded'] : []),
        ...(batchCount !== undefined && batchInvocations !== batchCount ? [`expected ${batchCount} batch invocation(s), received ${batchInvocations}`] : []),
        ...(trace.cacheHits > 0 ? [`unexpected cache hits: ${trace.cacheHits}`] : []),
        ...(trace.cacheableCount === tasks.length ? [] : [`trace recorded ${trace.cacheableCount} of ${tasks.length} selected tasks`]),
    ];
    if (!Array.isReadonlyArrayEmpty(findings)) {
        return yield* NxError.of({ _tag: 'Refused', detail: 'batched executor invariant failed', findings: [findings.join('\n')] }, subject);
    }
    const unbatched = yield* compareUnbatched && id === 'typescript:check:sample20'
        ? Effect.asSome(
              Effect.gen(function* () {
                  const control = yield* GraphSession.open('false');
                  yield* prime(control);
                  return yield* Hyperfine.run({
                      ...spec,
                      variables: { ...control.variables, NX_DAEMON: 'false', NX_BATCH_MODE: 'false', NX_TASKS_RUNNER_DYNAMIC_OUTPUT: 'false' },
                      label: `${subject}:unbatched`,
                  });
              }).pipe(
                  Effect.filterOrFail(
                      (raw) => raw.timingsMs.batchInvocations === 0 && raw.digest === measured.digest,
                      () => NxError.of({ _tag: 'Refused', detail: 'unbatched control did not execute the same projects without batching' }, subject),
                  ),
                  Effect.map((raw) => {
                      const unbatchedMeanWallSeconds = Sample.of(raw.wallClockSamples).mean();
                      return { metrics: Hyperfine.metrics(raw), meanWallSeconds: unbatchedMeanWallSeconds, batchSpeedup: unbatchedMeanWallSeconds / mean };
                  }),
              ),
          )
        : Effect.succeedNone;
    const entry: BenchmarkEntry = {
        name: subject,
        digest: measured.digest,
        metrics: Hyperfine.metrics(measured, {
            project_count: { samples: [projects.length], polarity: 'higher', budget: 'ceiling' },
            batch_invocations: { samples: [batchInvocations], budget: 'ceiling' },
            non_batched_fallback: { samples: [batchCount === undefined ? Number(batchInvocations === 0) : Math.abs(batchInvocations - batchCount)], budget: 'zero-tolerance' },
            batch_collapse_ratio: { samples: [projects.length / batchInvocations], polarity: 'higher', budget: 'ceiling' },
            tasks_per_second: { samples: Array.map(measured.wallClockSamples, (seconds) => projects.length / seconds), polarity: 'higher', budget: 'latency' },
            critical_path_ms: { samples: [trace.criticalPathMs], unit: 'ms', budget: 'ceiling' },
            coordinator_overhead_ms: { samples: [trace.coordinatorOverheadMs], unit: 'ms', budget: 'ceiling' },
            cache_hits: { samples: [trace.cacheHits], budget: 'zero-tolerance' },
        }),
    };
    return {
        entry,
        detail: {
            id,
            executor,
            target,
            projects,
            meanWallSeconds: mean,
            batchInvocations,
            trace,
            ...Option.match(unbatched, { onNone: () => ({}), onSome: (control) => ({ unbatched: control }) }),
        },
    };
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

const runnerSuite = {
    name: 'runner',
    discoverSuites,
    run: Effect.fnUntraced(function* (context: Context) {
        const { workspaceRoot, graph, mode } = context;
        const discovered = yield* Effect.fromResult(discoverSuites(graph));
        const activeIds = mode === 'smoke' ? ['typescript:check:sample20'] : Record.keys(SUITES);
        const active = discovered.filter(({ id }) => activeIds.includes(id)).map((entry) => (mode === 'smoke' ? { ...entry, projects: entry.projects.slice(0, 3) } : entry));
        const missing = Array.difference(activeIds, active.map(Struct.get('id')));
        const shortened = active.filter(({ id, projects }) => mode !== 'smoke' && id === 'typescript:check:sample20' && projects.length !== SUITES[id]?.limit);
        const coverageFindings = [...missing.map((id) => `missing required suite: ${id}`), ...shortened.map(({ id, projects }) => `${id} selected ${projects.length} projects instead of ${SUITES[id]?.limit}`)];
        if (!Array.isReadonlyArrayEmpty(coverageFindings)) {
            return yield* NxError.of({ _tag: 'Refused', detail: 'runner benchmark lost coverage', findings: [coverageFindings.join(', ')] }, 'runner');
        }
        const batches = yield* Effect.forEach(active, (entry) => measureBatch(entry, context));
        const vitestSample = yield* mode === 'smoke'
            ? Effect.succeedNone
            : Effect.asSome(
                  Effect.gen(function* () {
                      const missingProjects = VITEST_NODE_SAMPLE7.filter((project) => graph.nodes[project]?.data.targets?.['test']?.executor !== '@rasm/nx-vitest:test');
                      if (!Array.isReadonlyArrayEmpty(missingProjects)) {
                          return yield* NxError.of({ _tag: 'Refused', detail: 'Vitest Node sample lost benchmark coverage', findings: [missingProjects.join(', ')] }, 'runner');
                      }
                      return yield* measureBatch({ id: 'vitest:node-sample7', executor: '@rasm/nx-vitest:test', target: 'test', projects: VITEST_NODE_SAMPLE7 }, context);
                  }),
              );
        const distinctNodeViteServers = yield* Effect.tryPromise({
            try: () => resolveConfig({ config: join(workspaceRoot, 'vitest.config.ts'), watch: false } satisfies TestUserConfig),
            catch: (cause) => NxError.of({ _tag: 'Refused', detail: 'failed to resolve root vitest.config.ts', findings: [Cause.pretty(Cause.fail(cause))] }, 'runner'),
        }).pipe(Effect.map((resolved) => new Set(resolved.test.resolvedProjects.filter(({ hidden, projectConfig }) => hidden !== true && !projectConfig.browser.enabled).map(({ viteConfig }) => viteConfig)).size));
        if (distinctNodeViteServers !== 1) {
            return yield* NxError.of({ _tag: 'Mismatch', field: 'distinct Node Vite servers', expected: '1', actual: `${distinctNodeViteServers}` }, 'runner');
        }
        const serverEntry: BenchmarkEntry = {
            name: 'runner:vitest:vite-servers',
            digest: benchmarkDigest(`vite-servers:${distinctNodeViteServers}`),
            metrics: {
                distinct_node_vite_servers: { samples: [distinctNodeViteServers], budget: 'ceiling' },
                extra_vite_servers: { samples: [Math.abs(distinctNodeViteServers - 1)], budget: 'zero-tolerance' },
            },
        };
        const all = [...batches, ...Option.toArray(vitestSample)];
        return {
            benchmarks: [...all.map(Struct.get('entry')), serverEntry],
            details: { discovered, batches: all.map(Struct.get('detail')), distinctNodeViteServers },
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { runnerSuite };
