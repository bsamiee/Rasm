import { execFileSync } from 'node:child_process';
import { dirname } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import type { ProjectGraph } from '@nx/devkit';
import { Workspace } from '@rasm/testing/workspace';
import { Effect, Option, Result, Schema } from 'effect';
import { describe, expect, it } from 'vitest';
import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SAMPLE_HYPERFINE_V2_JSON = JSON.stringify({
    schema_version: 2,
    metadata: { hyperfine_version: '2.0.0', start_time: '2026-12-06T12:00:00Z', platform: { os: 'Darwin', architecture: 'arm64' } },
    primary_metric: 'time_wall_clock',
    results: [
        {
            command: 'nx show projects --json',
            measurements: [],
            summary: {
                time_wall_clock: { unit: 'second', count: 5, mean: 0.93, stddev: 0.02, median: 0.92, min: 0.9, max: 0.97 },
                time_user: { unit: 'second', count: 5, mean: 1.14, stddev: 0.03, median: 1.13, min: 1.1, max: 1.19 },
                time_system: { unit: 'second', count: 5, mean: 0.86, stddev: 0.01, median: 0.86, min: 0.84, max: 0.88 },
                memory_peak_resident: { unit: 'byte', count: 5, mean: 440_000_000, stddev: 1_000_000, median: 440_000_000, min: 438_000_000, max: 443_695_104 },
            },
        },
    ],
});
const SAMPLE_HYPERFINE_V2_SINGLE_RUN_JSON = JSON.stringify({
    schema_version: 2,
    results: [
        {
            command: 'nx show projects --json',
            summary: {
                time_wall_clock: { count: 1, mean: 0.95, stddev: null, median: 0.95, min: 0.95, max: 0.95 },
            },
        },
    ],
});

const SAMPLE_PROFILES: readonly (typeof harness.ProfileReport.Type)[] = [
    {
        pid: 1001,
        role: 'main',
        command: 'nx show projects --json',
        timestamp: '2026-12-06T09:21:00.000Z',
        wallClockMs: 769.15,
        entries: [
            { name: 'code-loading', durationMs: 22.19, source: 'js', startTime: 0 },
            { name: 'loadDefaultNxPlugins', durationMs: 6.09, source: 'js', startTime: 22 },
            { name: 'loadSpecifiedNxPlugins', durationMs: 265.23, source: 'js', startTime: 29 },
            { name: 'Load Nx Plugin: @rasm/nx-typescript', durationMs: 41.5, source: 'js', startTime: 30 },
            { name: 'createProjectGraphAsync', durationMs: 769.15, source: 'js', startTime: 295 },
            { name: 'createProjectGraphAsync >> retrieve-project-configurations', durationMs: 705.14, source: 'js', startTime: 295 },
            { name: 'build-project-configs', durationMs: 437.32, source: 'js', startTime: 300 },
            { name: 'createNodes:merge', durationMs: 38.37, source: 'js', startTime: 740 },
            { name: 'createDependencies', durationMs: 20.68, source: 'js', startTime: 780 },
            { name: 'write cache', durationMs: 24.25, source: 'js', startTime: 801 },
            { name: 'hashMultipleTasks', durationMs: 18.4, source: 'js', startTime: 830 },
            { name: 'TaskOrchestrator-run-batch', durationMs: 512.7, source: 'js', startTime: 850 },
            { name: 'task-execution', durationMs: 520.4, source: 'js', startTime: 845 },
            { name: 'task-execution', durationMs: 519.1, source: 'js', startTime: 846 },
            { name: 'workspace_context:hash', durationMs: 11.2, source: 'native' },
        ],
        gc: { totalMs: 14.5, majorMs: 4.2, count: 3 },
        eventLoopDelay: { p50Ms: 1.2, p99Ms: 18.4, maxMs: 42.1 },
    },
    {
        pid: 1002,
        role: 'plugin-worker',
        command: '@rasm/nx-typescript',
        timestamp: '2026-12-06T09:21:00.000Z',
        wallClockMs: 288.14,
        entries: [
            { name: 'Load Nx Plugin: @rasm/nx-typescript', durationMs: 41.5, source: 'js', startTime: 30 },
            { name: '@rasm/nx-typescript:createNodes', durationMs: 288.14, source: 'js', startTime: 72 },
        ],
        gc: { totalMs: 5.5, majorMs: 1.8, count: 2 },
        eventLoopDelay: { p50Ms: null, p99Ms: 25.6, maxMs: 30 },
    },
    {
        pid: 1003,
        role: 'plugin-worker',
        command: '@rasm/nx-rust',
        timestamp: '2026-12-06T09:21:00.000Z',
        wallClockMs: 5,
        entries: [{ name: 'Load Nx Plugin: @rasm/nx-rust', durationMs: 4.5, source: 'js', startTime: 0 }],
        eventLoopDelay: { p50Ms: null, p99Ms: null, maxMs: null },
    },
];

// --- [SERVICES] ------------------------------------------------------------------------

const HARNESS_PATH = fileURLToPath(import.meta.resolve('#/harness'));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('harness.HyperfineReport', () => {
    it('decodes hyperfine 2.0 schema_version 2 wall, CPU, and peak RSS summaries', () => {
        const decoded = Result.getOrThrow(Schema.decodeResult(harness.HyperfineReport)(SAMPLE_HYPERFINE_V2_JSON));

        expect(decoded.results[0].summary.time_wall_clock).toStrictEqual({ count: 5, mean: 0.93, stddev: 0.02, median: 0.92, min: 0.9, max: 0.97 });
        expect(decoded.results[0].summary.time_user?.mean).toBe(1.14);
        expect(decoded.results[0].summary.time_system?.mean).toBe(0.86);
        expect(decoded.results[0].summary.memory_peak_resident?.max).toBe(443_695_104);
    });

    it('accepts single-run reports with null stddev and optional resource metrics omitted', () => {
        const decoded = Result.getOrThrow(Schema.decodeResult(harness.HyperfineReport)(SAMPLE_HYPERFINE_V2_SINGLE_RUN_JSON));

        expect(decoded.results[0].summary.time_wall_clock.stddev).toBeNull();
        expect(decoded.results[0].summary.memory_peak_resident).toBeUndefined();
    });
});

describe('harness.parseProfileReports', () => {
    it('aggregates Nx 24.2 main and plugin-worker spans without double-counting plugin loads or task execution', () => {
        const timings = harness.parseProfileReports(SAMPLE_PROFILES);

        expect(timings).toStrictEqual({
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
});

describe('harness.analyzeTaskTrace', () => {
    const graph: ProjectGraph = {
        nodes: {
            core: {
                name: 'core',
                type: 'lib',
                data: {
                    root: 'libs/core',
                    targets: {
                        build: { executor: 'nx:noop', dependsOn: ['^build'] },
                        check: { executor: 'nx:noop' },
                    },
                },
            },
            app: {
                name: 'app',
                type: 'app',
                data: {
                    root: 'apps/app',
                    targets: {
                        build: { executor: 'nx:noop', dependsOn: ['^build'] },
                        check: { executor: 'nx:noop' },
                    },
                },
            },
        },
        dependencies: {
            core: [],
            app: [{ source: 'app', target: 'core', type: 'static' }],
        },
    };

    it('computes critical path and coordinator overhead via Nx PerformanceAnalysis from real task-graph dependencies', () => {
        const trace = [
            { name: 'thread_name', ph: 'M', pid: 100, tid: 0, ts: 0, args: { name: 'Group #1' } },
            { name: 'core:build', ph: 'X', pid: 100, tid: 0, ts: 1_000_000, dur: 400_000, args: { target: { project: 'core', target: 'build' }, status: 'success' } },
            { name: 'app:build', ph: 'X', pid: 100, tid: 1, ts: 1_450_000, dur: 300_000, args: { target: { project: 'app', target: 'build' }, status: 'success' } },
        ];

        expect(harness.analyzeTaskTrace(trace, graph)).toStrictEqual(Option.some({ criticalPathMs: 700, coordinatorOverheadMs: 50 }));
        expect(harness.analyzeTaskTrace([{ name: 'thread_name', ph: 'M', pid: 100, tid: 0, ts: 0, args: { name: 'Group #1' } }], graph)).toStrictEqual(Option.none());
    });

    it('does not fabricate task edges or batch siblings from project deps or shared worker tid, and respects nxJson.parallel', () => {
        const independentTrace = [
            { name: 'core:check', ph: 'X', pid: 100, tid: 0, ts: 1_000_000, dur: 400_000, args: { target: { project: 'core', target: 'check' }, status: 'success' } },
            { name: 'app:check', ph: 'X', pid: 100, tid: 0, ts: 1_450_000, dur: 300_000, args: { target: { project: 'app', target: 'check' }, status: 'success' } },
        ];

        expect(harness.analyzeTaskTrace(independentTrace, graph)).toStrictEqual(Option.some({ criticalPathMs: 400, coordinatorOverheadMs: 350 }));
        expect(harness.analyzeTaskTrace(independentTrace, graph, { parallel: 1 })).toStrictEqual(Option.some({ criticalPathMs: 400, coordinatorOverheadMs: 0 }));
    });
});

describe('harness.formatPrepareCommand', () => {
    const rmScript = "require('node:fs').rmSync(process.env.NX_WORKSPACE_DATA_DIRECTORY, { recursive: true, force: true })";

    it('quotes posix prepare commands for sh -c and wraps windows prepare commands for cmd.exe /C', async () => {
        const posixCmd = await Effect.runPromise(harness.formatPrepareCommand(['/opt/my node/bin/node', '-e', rmScript], 'darwin'));
        const winSpaced = await Effect.runPromise(harness.formatPrepareCommand([String.raw`C:\Program Files\nodejs\node.exe`, '-e', rmScript], 'win32'));
        const winPlain = await Effect.runPromise(harness.formatPrepareCommand([String.raw`C:\node\node.exe`, '-e', rmScript], 'win32'));

        expect(posixCmd).toBe(String.raw`'/opt/my node/bin/node' -e 'require('\''node:fs'\'').rmSync(process.env.NX_WORKSPACE_DATA_DIRECTORY, { recursive: true, force: true })'`);
        expect(winSpaced).toBe(`""${String.raw`C:\Program Files\nodejs\node.exe`}" -e "${rmScript}""`);
        expect(winPlain).toBe(`"${String.raw`C:\node\node.exe`} -e "${rmScript}""`);
    });
});

describe('harness.evaluateBudgets', () => {
    const baseTimings = harness.parseProfileReports(SAMPLE_PROFILES);
    const makeGraphMetrics = (wallSeconds: number, maxRssBytes: number) => ({
        command: 'nx show projects --json',
        wallSeconds,
        medianSeconds: wallSeconds,
        minSeconds: wallSeconds,
        maxSeconds: wallSeconds,
        stddevSeconds: 0.01,
        runs: 5,
        userSeconds: 1,
        sysSeconds: 0.5,
        maxRssBytes,
        timingsMs: baseTimings,
    });

    const baseline = Option.some({
        nxShowProjects: { warm: { wallSeconds: 0.93 }, cold: { wallSeconds: 4.92, maxRssBytes: 2_534_391_808 } },
        checkOxlintSample20: { wallSeconds: 8.36 },
    });

    const cleanSample = {
        nxShowProjects: { warm: makeGraphMetrics(0.85, 400_000_000), cold: makeGraphMetrics(4.5, 2_200_000_000) },
        cacheInvalidation: { targets: ['check', 'build', 'test'], probesEvaluated: 6, totalFalseInvalidations: 0, readmeAffectedTasks: 0, minLeafCacheHitRatePct: 98.5, results: [] },
        batchExecutors: {
            'typescript:check:sample20': {
                id: 'typescript:check:sample20',
                executor: '@rasm/nx-typescript:check',
                target: 'check',
                projects: ['@rasm/a'],
                projectCount: 20,
                wallSeconds: 3.8,
                medianSeconds: 3.8,
                tasksPerSecond: 5.26,
                batchInvocations: 1,
                batchCollapseRatio: 20,
                taskOrchestratorRunBatchMs: 2500,
                hashMultipleTasksMs: 25,
                maxRssBytes: 600_000_000,
            },
        },
    };

    it('passes when deterministic invariants and timing/RSS budgets stay within bounds', () => {
        const result = harness.evaluateBudgets(cleanSample, harness.DEFAULT_BUDGETS, baseline, { deterministicOnly: false });

        expect(result.gatePassed).toBe(true);
        expect(result.comparisons.every(({ status }) => status === 'pass')).toBe(true);
    });

    it('fails the gate on deterministic false-invalidation or batch-collapse regressions even under deterministicOnly', () => {
        const broken = {
            ...cleanSample,
            cacheInvalidation: { ...cleanSample.cacheInvalidation, totalFalseInvalidations: 2, minLeafCacheHitRatePct: 82 },
            batchExecutors: { 'typescript:check:sample20': { ...cleanSample.batchExecutors['typescript:check:sample20'], batchInvocations: 2 } },
        };

        const result = harness.evaluateBudgets(broken, harness.DEFAULT_BUDGETS, baseline, { deterministicOnly: true });

        expect(result.gatePassed).toBe(false);
        expect(result.comparisons.filter(({ status }) => status === 'fail').map(({ metric }) => metric)).toStrictEqual(['cacheInvalidation.totalFalseInvalidations', 'cacheInvalidation.minLeafCacheHitRatePct', 'batch.oxlintSample20.batchInvocations']);
    });

    it('fails the gate when batchInvocations drops to zero (batching silently disabled)', () => {
        const unbatched = {
            ...cleanSample,
            batchExecutors: { 'typescript:check:sample20': { ...cleanSample.batchExecutors['typescript:check:sample20'], batchInvocations: 0 } },
        };

        const result = harness.evaluateBudgets(unbatched, harness.DEFAULT_BUDGETS, baseline, { deterministicOnly: true });

        expect(result.gatePassed).toBe(false);
        expect(result.comparisons.find(({ metric }) => metric === 'batch.oxlintSample20.batchInvocations')?.status).toBe('fail');
    });

    it('fails timing regressions in strict mode and downgrades them to warnings in deterministicOnly mode', () => {
        const slower = {
            ...cleanSample,
            nxShowProjects: { ...cleanSample.nxShowProjects, warm: makeGraphMetrics(1.25, 400_000_000) },
        };

        const strict = harness.evaluateBudgets(slower, harness.DEFAULT_BUDGETS, baseline, { deterministicOnly: false });
        const ci = harness.evaluateBudgets(slower, harness.DEFAULT_BUDGETS, baseline, { deterministicOnly: true });

        expect(strict.gatePassed).toBe(false);
        expect(strict.comparisons.find(({ metric }) => metric === 'nxShowProjects.warm.wallSeconds')?.status).toBe('fail');
        expect(ci.gatePassed).toBe(true);
        expect(ci.comparisons.find(({ metric }) => metric === 'nxShowProjects.warm.wallSeconds')?.status).toBe('warn');
    });
});

describe('harness.selectBatchSamples & renderMarkdownSummary', () => {
    it('discovers all four batched executors from the graph and renders all summary tables', () => {
        const graph: ProjectGraph = {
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
        };

        const suites = harness.selectBatchSamples(graph, Option.none());

        expect(suites.map(({ id }) => id)).toStrictEqual(['typescript:check:sample20', 'typescript:check:full', 'rust:cargo:check', 'dotnet:build', 'vitest:test']);
        expect(suites.find(({ id }) => id === 'vitest:test')?.projects).toStrictEqual(['@rasm/test-a']);

        const markdown = harness.renderMarkdownSummary({
            schemaVersion: 1,
            capturedAt: '2026-12-06T09:21:00.000Z',
            git: { head: '7ca1e7c69f4b14e7352d072b9afaea93658bd63b' },
            machine: { platform: 'darwin', release: '25.0.0', nodeVersion: 'v27.0.0', cpuModel: 'Apple M4', cpuCores: 12, totalMemoryBytes: 34_359_738_368 },
            projectGraph: { projects: 5, edges: 0, uniqueTargets: 3, targetInstances: 5 },
            affected: { probeFile: 'libs/a/src/index.ts', warmWallSeconds: 0.42, medianSeconds: 0.41, minSeconds: 0.39, maxSeconds: 0.45, runs: 5, timingsMs: harness.parseProfileReports(SAMPLE_PROFILES) },
            batchExecutors: {
                'typescript:check:sample20': {
                    id: 'typescript:check:sample20',
                    executor: '@rasm/nx-typescript:check',
                    target: 'check',
                    projects: ['@rasm/a'],
                    projectCount: 1,
                    wallSeconds: 1.5,
                    medianSeconds: 1.4,
                    tasksPerSecond: 0.67,
                    batchInvocations: 1,
                    batchCollapseRatio: 1,
                    taskOrchestratorRunBatchMs: 1200,
                    hashMultipleTasksMs: 10,
                    maxRssBytes: 256_000_000,
                    criticalPathMs: 700,
                    coordinatorOverheadMs: 50,
                },
            },
            comparisons: [{ metric: 'cacheInvalidation.totalFalseInvalidations', tier: 'deterministic', unit: 'count', current: 0, budget: 0, direction: 'max', status: 'pass' }],
            gatePassed: true,
        });

        expect(['# Nx Workspace Benchmark Report (`7ca1e7c69`)', '## Affected Calculation Latency', 'libs/a/src/index.ts', '## Batched Executor Throughput', '700 ms', '## Regression Gate', 'cacheInvalidation.totalFalseInvalidations'].map((needle) => markdown.includes(needle))).toStrictEqual([
            true,
            true,
            true,
            true,
            true,
            true,
            true,
        ]);
    });

    it('prints CLI help with exit 0 when invoked directly under Node', () => {
        const output = execFileSync(...Workspace.spawned(execPath, ['--disable-warning=ExperimentalWarning', HARNESS_PATH, '--help'], { cwd: dirname(HARNESS_PATH), encoding: 'utf-8', stdio: ['ignore', 'pipe', 'pipe'] }));

        expect(output).toContain('nx-bench');
        expect(output).toContain('--suite');
        expect(output).toContain('--deterministic-only');
    });
});
