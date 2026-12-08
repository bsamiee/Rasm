import { execFileSync } from 'node:child_process';
import { dirname } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import type { ProjectGraph } from '@nx/devkit';
import { Workspace } from '@rasm/testing/workspace';
import { Array, Effect, Formatter, Option, Result, Schema } from 'effect';
import { expect, it } from 'vitest';
import { Benchmark } from '#/benchmark';
import budgets from '#/budgets.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCRIPT = fileURLToPath(import.meta.resolve('#/benchmark'));
const REMOVE = "require('node:fs').rmSync(process.env.NX_WORKSPACE_DATA_DIRECTORY, { recursive: true, force: true })";

const PROFILES: Parameters<typeof Benchmark.timings>[0] = [
    {
        role: 'main',
        wallClockMs: 769.15,
        entries: [
            { name: 'code-loading', durationMs: 22.19, source: 'js' },
            { name: 'loadDefaultNxPlugins', durationMs: 6.09, source: 'js' },
            { name: 'loadSpecifiedNxPlugins', durationMs: 265.23, source: 'js' },
            { name: 'Load Nx Plugin: @rasm/nx-typescript', durationMs: 41.5, source: 'js' },
            { name: 'createProjectGraphAsync', durationMs: 769.15, source: 'js' },
            { name: 'createProjectGraphAsync >> retrieve-project-configurations', durationMs: 705.14, source: 'js' },
            { name: 'build-project-configs', durationMs: 437.32, source: 'js' },
            { name: 'createNodes:merge', durationMs: 38.37, source: 'js' },
            { name: 'createDependencies', durationMs: 20.68, source: 'js' },
            { name: 'write cache', durationMs: 24.25, source: 'js' },
            { name: 'hashMultipleTasks', durationMs: 18.4, source: 'js' },
            { name: 'TaskOrchestrator-run-batch', durationMs: 512.7, source: 'js' },
            { name: 'task-execution', durationMs: 520.4, source: 'js' },
            { name: 'task-execution', durationMs: 519.1, source: 'js' },
            { name: 'workspace_context:hash', durationMs: 11.2, source: 'native' },
        ],
        gc: { totalMs: 14.5, majorMs: 4.2, count: 3 },
        eventLoopDelay: { p99Ms: 18.4 },
    },
    {
        role: 'plugin-worker',
        wallClockMs: 288.14,
        entries: [
            { name: 'Load Nx Plugin: @rasm/nx-typescript', durationMs: 41.5, source: 'js' },
            { name: '@rasm/nx-typescript:createNodes', durationMs: 288.14, source: 'js' },
        ],
        gc: { totalMs: 5.5, majorMs: 1.8, count: 2 },
        eventLoopDelay: { p99Ms: 25.6 },
    },
    { role: 'plugin-worker', wallClockMs: 5, entries: [{ name: 'Load Nx Plugin: @rasm/nx-rust', durationMs: 4.5, source: 'js' }], eventLoopDelay: { p99Ms: null } },
];

const GRAPH: ProjectGraph = {
    nodes: {
        core: { name: 'core', type: 'lib', data: { root: 'libs/core', targets: { build: { executor: 'nx:noop', dependsOn: ['^build'] }, check: { executor: 'nx:noop' } } } },
        app: { name: 'app', type: 'app', data: { root: 'apps/app', targets: { build: { executor: 'nx:noop', dependsOn: ['^build'] }, check: { executor: 'nx:noop' } } } },
    },
    dependencies: { core: [], app: [{ source: 'app', target: 'core', type: 'static' }] },
};

const BASELINE = Option.some({
    nxShowProjects: { warm: { time_wall_clock: { mean: 0.93 } }, cold: { time_wall_clock: { mean: 4.92 }, memory_peak_resident: { max: 2_534_391_808 } } },
    batchExecutors: { 'typescript:check:sample20': { time_wall_clock: { mean: 8.36 } } },
});

const CLEAN = {
    nxShowProjects: { warm: { time_wall_clock: { mean: 0.85 } }, cold: { time_wall_clock: { mean: 4.5 }, memory_peak_resident: { max: 2_200_000_000 } } },
    cacheInvalidation: { totalFalseInvalidations: 0, readmeAffectedTasks: 0, minLeafCacheHitRatePct: 98.5 },
    batchExecutors: { 'typescript:check:sample20': { time_wall_clock: { mean: 3.8 }, timingsMs: { batchInvocations: 1 } } },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const span = ({ project, target, ts, dur }: { readonly project: string; readonly target: string; readonly ts: number; readonly dur: number }) => ({ name: `${project}:${target}`, ph: 'X', pid: 100, tid: 0, ts, dur, args: { target: { project, target }, status: 'success' } });

// --- [COMPOSITION] ---------------------------------------------------------------------

it('decodes hyperfine 2.0 wall, CPU, and peak RSS summaries', () => {
    const { summary } = Array.headNonEmpty(
        Result.getOrThrow(
            Schema.decodeResult(Benchmark.Hyperfine)(
                Formatter.formatJson({
                    schema_version: 2,
                    results: [
                        {
                            command: 'nx show projects --json',
                            summary: {
                                time_wall_clock: { unit: 'second', count: 5, mean: 0.93, stddev: 0.02, median: 0.92, min: 0.9, max: 0.97 },
                                time_user: { unit: 'second', count: 5, mean: 1.14, stddev: 0.03, median: 1.13, min: 1.1, max: 1.19 },
                                time_system: { unit: 'second', count: 5, mean: 0.86, stddev: 0.01, median: 0.86, min: 0.84, max: 0.88 },
                                memory_peak_resident: { unit: 'byte', count: 5, mean: 440_000_000, stddev: 1_000_000, median: 440_000_000, min: 438_000_000, max: 443_695_104 },
                            },
                        },
                    ],
                }),
            ),
        ).results,
    );

    expect([summary.time_wall_clock, summary.time_user?.mean, summary.time_system?.mean, summary.memory_peak_resident?.max]).toStrictEqual([{ count: 5, mean: 0.93, stddev: 0.02, median: 0.92, min: 0.9, max: 0.97 }, 1.14, 0.86, 443_695_104]);
});

it('decodes a single-run hyperfine report with null stddev and no resource summaries', () => {
    const { summary } = Array.headNonEmpty(Result.getOrThrow(Schema.decodeResult(Benchmark.Hyperfine)(Formatter.formatJson({ results: [{ summary: { time_wall_clock: { count: 1, mean: 0.95, stddev: null, median: 0.95, min: 0.95, max: 0.95 } } }] }))).results);

    expect([summary.time_wall_clock.stddev, summary.memory_peak_resident]).toStrictEqual([null, undefined]);
});

it('aggregates main and plugin-worker spans without double-counting plugin loads or task execution', () => {
    expect(Benchmark.timings(PROFILES)).toStrictEqual({
        jsWallClockMs: 769.15,
        codeLoading: 22.19,
        loadDefaultNxPlugins: 6.09,
        loadSpecifiedNxPlugins: 265.23,
        createProjectGraphAsync: 769.15,
        retrieveProjectConfigurations: 705.14,
        buildProjectConfigs: 437.32,
        createNodesMerge: 38.37,
        createDependencies: 20.68,
        writeCache: 24.25,
        hashMultipleTasks: 18.4,
        taskOrchestratorRunBatch: 512.7,
        taskExecution: 520.4,
        batchInvocations: 1,
        gcTotalMs: 20,
        gcMajorMs: 6,
        gcCount: 5,
        eldP99Ms: 25.6,
        pluginsLoad: { '@rasm/nx-typescript': 41.5, '@rasm/nx-rust': 4.5 },
        pluginsCreateNodes: { '@rasm/nx-typescript': 288.14 },
        nativeSpans: { 'workspace_context:hash': 11.2 },
    });
});

it('computes critical path and coordinator overhead from task-graph edges alone, honoring nxJson.parallel', () => {
    const thread = { name: 'thread_name', ph: 'M', pid: 100, tid: 0, ts: 0, args: { name: 'Group #1' } };
    const independent = [span({ project: 'core', target: 'check', ts: 1_000_000, dur: 400_000 }), span({ project: 'app', target: 'check', ts: 1_450_000, dur: 300_000 })];

    expect([
        Benchmark.trace([thread, span({ project: 'core', target: 'build', ts: 1_000_000, dur: 400_000 }), span({ project: 'app', target: 'build', ts: 1_450_000, dur: 300_000 })], GRAPH),
        Benchmark.trace([thread], GRAPH),
        Benchmark.trace(independent, GRAPH),
        Benchmark.trace(independent, GRAPH, { parallel: 1 }),
    ]).toStrictEqual([Option.some({ criticalPathMs: 700, coordinatorOverheadMs: 50 }), Option.none(), Option.some({ criticalPathMs: 400, coordinatorOverheadMs: 350 }), Option.some({ criticalPathMs: 400, coordinatorOverheadMs: 0 })]);
});

it('quotes posix prepare commands for sh -c and wraps windows prepare commands for cmd.exe /C', () => {
    expect([Effect.runSync(Benchmark.prepare(['/opt/my node/bin/node', '-e', REMOVE], 'darwin')), Effect.runSync(Benchmark.prepare([String.raw`C:\Program Files\nodejs\node.exe`, '-e', REMOVE], 'win32')), Effect.runSync(Benchmark.prepare([String.raw`C:\node\node.exe`, '-e', REMOVE], 'win32'))]).toStrictEqual([
        String.raw`'/opt/my node/bin/node' -e 'require('\''node:fs'\'').rmSync(process.env.NX_WORKSPACE_DATA_DIRECTORY, { recursive: true, force: true })'`,
        `""${String.raw`C:\Program Files\nodejs\node.exe`}" -e "${REMOVE}""`,
        `"${String.raw`C:\node\node.exe`} -e "${REMOVE}""`,
    ]);
});

it.for([
    { title: 'passes a run inside every bound', report: CLEAN, deterministicOnly: false, want: [] },
    {
        title: 'fails deterministic regressions under deterministic-only',
        report: { ...CLEAN, cacheInvalidation: { ...CLEAN.cacheInvalidation, totalFalseInvalidations: 2, minLeafCacheHitRatePct: 82 }, batchExecutors: { 'typescript:check:sample20': { time_wall_clock: { mean: 3.8 }, timingsMs: { batchInvocations: 2 } } } },
        deterministicOnly: true,
        want: [
            ['cacheInvalidation.totalFalseInvalidations', 'fail'],
            ['cacheInvalidation.minLeafCacheHitRatePct', 'fail'],
            ['batch.oxlintSample20.batchInvocations', 'fail'],
        ],
    },
    { title: 'fails a suite that stopped batching', report: { ...CLEAN, batchExecutors: { 'typescript:check:sample20': { time_wall_clock: { mean: 3.8 }, timingsMs: { batchInvocations: 0 } } } }, deterministicOnly: true, want: [['batch.oxlintSample20.batchInvocations', 'fail']] },
    { title: 'fails a timing regression in strict mode', report: { ...CLEAN, nxShowProjects: { ...CLEAN.nxShowProjects, warm: { time_wall_clock: { mean: 1.25 } } } }, deterministicOnly: false, want: [['nxShowProjects.warm.wallSeconds', 'fail']] },
    { title: 'warns on a timing regression under deterministic-only', report: { ...CLEAN, nxShowProjects: { ...CLEAN.nxShowProjects, warm: { time_wall_clock: { mean: 1.25 } } } }, deterministicOnly: true, want: [['nxShowProjects.warm.wallSeconds', 'warn']] },
])('gate $title', ({ report, deterministicOnly, want }) => {
    expect(
        Benchmark.gate({ report, budgets, baseline: BASELINE, deterministicOnly })
            .filter(({ status }) => status !== 'pass')
            .map(({ metric, status }) => [metric, status]),
    ).toStrictEqual(want);
});

it('discovers every batched suite and renders every summary table', () => {
    const suites = Benchmark.suites(
        {
            nodes: {
                '@rasm/a': { name: '@rasm/a', type: 'lib', data: { root: 'libs/a', targets: { check: { executor: '@rasm/nx-typescript:check' } } } },
                '@rasm/crate': { name: '@rasm/crate', type: 'lib', data: { root: 'libs/crate', targets: { check: { executor: '@rasm/nx-rust:cargo' } } } },
                'Rasm.Lib': { name: 'Rasm.Lib', type: 'lib', data: { root: 'libs/cs', targets: { build: { executor: '@rasm/nx-dotnet:build' } } } },
                '@rasm/test-a': { name: '@rasm/test-a', type: 'lib', data: { root: 'tests/a', targets: { test: { executor: '@rasm/nx-vitest:test' } } } },
                '@rasm/test-db': { name: '@rasm/test-db', type: 'lib', data: { root: 'tests/db', tags: ['docker'], targets: { test: { executor: '@rasm/nx-vitest:test' } } } },
                '@rasm/test-host': { name: '@rasm/test-host', type: 'lib', data: { root: 'tests/host', metadata: { host: 'adobe' }, targets: { test: { executor: '@rasm/nx-vitest:test' } } } },
                '@rasm/test-nx-graph': { name: '@rasm/test-nx-graph', type: 'lib', data: { root: 'tests/graph', targets: { test: { executor: '@rasm/nx-vitest:test' } } } },
            },
            dependencies: {},
        },
        Option.none(),
    );
    const markdown = Benchmark.markdown({
        capturedAt: '2026-12-06T09:21:00.000Z',
        head: '7ca1e7c69f4b14e7352d072b9afaea93658bd63b',
        machine: { platform: 'darwin', release: '25.0.0', nodeVersion: 'v27.0.0', cpuModel: 'Apple M4', cpuCores: 12, totalMemoryBytes: 34_359_738_368 },
        projectGraph: { projects: 5, edges: 0, uniqueTargets: 3, targetInstances: 5 },
        nxShowProjects: undefined,
        cacheInvalidation: undefined,
        affected: { probeFile: 'libs/a/src/index.ts', time_wall_clock: { count: 5, mean: 0.42, stddev: 0.02, median: 0.41, min: 0.39, max: 0.45 }, timingsMs: Benchmark.timings(PROFILES) },
        batchExecutors: {
            'typescript:check:sample20': {
                executor: '@rasm/nx-typescript:check',
                target: 'check',
                projects: ['@rasm/a'],
                time_wall_clock: { count: 3, mean: 1.5, stddev: 0.1, median: 1.4, min: 1.3, max: 1.6 },
                timingsMs: Benchmark.timings(PROFILES),
                criticalPathMs: 700,
                coordinatorOverheadMs: 50,
                unbatched: undefined,
            },
        },
        comparisons: Benchmark.gate({ report: CLEAN, budgets, baseline: Option.none(), deterministicOnly: false }),
    });

    expect([suites.map(({ id }) => id), suites.find(({ id }) => id === 'vitest:test')?.projects]).toStrictEqual([['typescript:check:sample20', 'typescript:check:full', 'rust:cargo:check', 'dotnet:build', 'vitest:test'], ['@rasm/test-a']]);
    expect(['# Nx Workspace Benchmark Report (`7ca1e7c69`)', '## Affected Calculation Latency', 'libs/a/src/index.ts', '## Batched Executor Throughput', '700 ms', '## Regression Gate', 'cacheInvalidation.totalFalseInvalidations'].filter((needle) => !markdown.includes(needle))).toStrictEqual([]);
});

it('prints CLI help with exit 0 when invoked directly under Node', () => {
    const output = execFileSync(...Workspace.spawned(execPath, ['--disable-warning=ExperimentalWarning', SCRIPT, '--help'], { cwd: dirname(SCRIPT), encoding: 'utf-8', stdio: ['ignore', 'pipe', 'pipe'] }));

    expect(['nx-bench', '--suite', '--deterministic-only'].filter((needle) => !output.includes(needle))).toStrictEqual([]);
});
