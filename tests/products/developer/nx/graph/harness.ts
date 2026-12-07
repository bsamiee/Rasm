import { cpus, platform, release, totalmem } from 'node:os';
import { dirname, resolve } from 'node:path';
import process, { env, execPath, version as nodeVersion } from 'node:process';
import { fileURLToPath } from 'node:url';
import { createProjectGraphAsync, type NxJsonConfiguration, type ProjectGraph, workspaceRoot } from '@nx/devkit';
import { runtime } from '@rasm/nx/runtime';
import { Array, Cause, Console, DateTime, Effect, FileSystem, Function, Number as EffectNumber, Option, Order, Path, pipe, Predicate, Record, Result, Schema, Stream, String as EffectString, Struct } from 'effect';
import { Command, Flag } from 'effect/cli';
import { ChildProcess, CommandLine } from 'effect/process';
import { readNxJson } from 'nx/src/config/nx-json';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import type { TaskResult } from 'nx/src/tasks-runner/life-cycle';
import { PerformanceAnalysis, type TaskTiming } from 'nx/src/tasks-runner/life-cycles/performance-analysis';
import { getThreadPoolSize } from 'nx/src/tasks-runner/task-orchestrator';
import defaultBudgets from '#/budgets.json' with { type: 'json' };
import { invalidation } from '#/invalidation';
import packageJson from '#/package.json' with { type: 'json' };

// --- [TYPES] ---------------------------------------------------------------------------

interface BatchSuite {
    readonly id: string;
    readonly executor: string;
    readonly target: string;
    readonly projects: readonly string[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUITE_KINDS = ['all', 'graph', 'affected', 'batch'] as const;
const NX_BENCH_ENV = { NX_DAEMON: 'false', NX_TUI: 'false', NX_NO_CLOUD: 'true' } as const;
const RUN_COUNTS = {
    graphWarm: { warmup: 2, minRuns: 10 },
    graphCold: { warmup: 1, minRuns: 5 },
    affected: { warmup: 1, minRuns: 5 },
    batch: { warmup: 1, minRuns: 3 },
} as const;

const BATCH_EXECUTORS: readonly { readonly id: string; readonly executors: readonly string[]; readonly targets: readonly string[]; readonly limit?: number; readonly excludeSelf?: boolean; readonly excludeHosted?: boolean }[] = [
    { id: 'rust:cargo:check', executors: ['@rasm/nx-rust:cargo', '@rasm/nx-cargo:cargo'], targets: ['check', 'check--clippy'] },
    { id: 'dotnet:build', executors: ['@rasm/nx-dotnet:build'], targets: ['build', 'build--dotnet'] },
    { id: 'vitest:test', executors: ['@rasm/nx-vitest:test'], targets: ['test', 'test--vitest'], limit: 12, excludeSelf: true, excludeHosted: true },
];

// --- [MODELS] --------------------------------------------------------------------------

const ComparisonTier = Schema.Literals(['deterministic', 'timing']);
const ComparisonStatus = Schema.Literals(['pass', 'warn', 'fail']);
const TaskStatus = Schema.Literals(['success', 'failure', 'skipped', 'local-cache-kept-existing', 'local-cache', 'remote-cache', 'stopped']);

class ProfileEntry extends Schema.Opaque<ProfileEntry>()(
    Schema.Struct({
        name: Schema.String,
        durationMs: Schema.Finite,
        source: Schema.Literals(['js', 'native']),
        startTime: Schema.optionalKey(Schema.Finite),
    }),
) {}

class ProfileReport extends Schema.Opaque<ProfileReport>()(
    Schema.Struct({
        pid: Schema.Int,
        role: Schema.Literals(['main', 'plugin-worker', 'task-worker', 'daemon']),
        command: Schema.String,
        timestamp: Schema.String,
        wallClockMs: Schema.Finite,
        entries: Schema.Array(ProfileEntry),
        gc: Schema.optionalKey(Schema.Struct({ totalMs: Schema.Finite, majorMs: Schema.Finite, count: Schema.Int })),
        eventLoopDelay: Schema.optionalKey(Schema.Struct({ p50Ms: Schema.NullOr(Schema.Finite), p99Ms: Schema.NullOr(Schema.Finite), maxMs: Schema.NullOr(Schema.Finite) })),
    }),
) {}

const ProfileReportJson = Schema.fromJsonString(ProfileReport);

const TaskTraceSpan = Schema.Struct({
    name: Schema.String,
    ph: Schema.Literal('X'),
    ts: Schema.Finite,
    dur: Schema.Finite,
    tid: Schema.Int,
    args: Schema.Struct({
        target: Schema.Struct({ project: Schema.String, target: Schema.String, configuration: Schema.optionalKey(Schema.String) }),
        status: TaskStatus,
    }),
});

const TraceJson = Schema.Unknown.pipe(Schema.Array, Schema.fromJsonString);

const HyperfineSummary = Schema.Struct({
    count: Schema.Int,
    mean: Schema.Finite,
    stddev: Schema.NullOr(Schema.Finite),
    median: Schema.Finite,
    min: Schema.Finite,
    max: Schema.Finite,
});

const HyperfineReport = Schema.fromJsonString(
    Schema.Struct({
        schema_version: Schema.Literal(2),
        results: Schema.NonEmptyArray(
            Schema.Struct({
                command: Schema.String,
                summary: Schema.Struct({
                    time_wall_clock: HyperfineSummary,
                    time_user: Schema.optionalKey(HyperfineSummary),
                    time_system: Schema.optionalKey(HyperfineSummary),
                    memory_peak_resident: Schema.optionalKey(HyperfineSummary),
                }),
            }),
        ),
    }),
);

class ProfileTimings extends Schema.Opaque<ProfileTimings>()(
    Schema.Struct({
        jsWallClockMs: Schema.Finite,
        codeLoading: Schema.Finite,
        loadDefaultNxPlugins: Schema.Finite,
        loadSpecifiedNxPlugins: Schema.Finite,
        createProjectGraphAsync: Schema.Finite,
        retrieveProjectConfigurations: Schema.Finite,
        buildProjectConfigs: Schema.Finite,
        createNodesMerge: Schema.Finite,
        createDependencies: Schema.Finite,
        writeCache: Schema.Finite,
        hashMultipleTasks: Schema.Finite,
        taskOrchestratorRunBatch: Schema.Finite,
        taskExecution: Schema.Finite,
        batchInvocations: Schema.Int,
        gcTotalMs: Schema.Finite,
        gcMajorMs: Schema.Finite,
        gcCount: Schema.Int,
        eldP99Ms: Schema.Finite,
        pluginsLoad: Schema.Record(Schema.String, Schema.Finite),
        pluginsCreateNodes: Schema.Record(Schema.String, Schema.Finite),
        nativeSpans: Schema.Record(Schema.String, Schema.Finite),
    }),
) {}

class GraphRunMetrics extends Schema.Opaque<GraphRunMetrics>()(
    Schema.Struct({
        command: Schema.String,
        wallSeconds: Schema.Finite,
        medianSeconds: Schema.Finite,
        minSeconds: Schema.Finite,
        maxSeconds: Schema.Finite,
        stddevSeconds: Schema.Finite,
        runs: Schema.Int,
        userSeconds: Schema.Finite,
        sysSeconds: Schema.Finite,
        maxRssBytes: Schema.Int,
        timingsMs: ProfileTimings,
    }),
) {}

class AffectedMetrics extends Schema.Opaque<AffectedMetrics>()(
    Schema.Struct({
        probeFile: Schema.String,
        warmWallSeconds: Schema.Finite,
        medianSeconds: Schema.Finite,
        minSeconds: Schema.Finite,
        maxSeconds: Schema.Finite,
        runs: Schema.Int,
        timingsMs: ProfileTimings,
    }),
) {}

class BatchMetrics extends Schema.Opaque<BatchMetrics>()(
    Schema.Struct({
        id: Schema.String,
        executor: Schema.String,
        target: Schema.String,
        projects: Schema.Array(Schema.String),
        projectCount: Schema.Int,
        wallSeconds: Schema.Finite,
        medianSeconds: Schema.Finite,
        tasksPerSecond: Schema.Finite,
        batchInvocations: Schema.Int,
        batchCollapseRatio: Schema.Finite,
        taskOrchestratorRunBatchMs: Schema.Finite,
        hashMultipleTasksMs: Schema.Finite,
        maxRssBytes: Schema.Int,
        criticalPathMs: Schema.optionalKey(Schema.Finite),
        coordinatorOverheadMs: Schema.optionalKey(Schema.Finite),
        unbatchedWallSeconds: Schema.optionalKey(Schema.Finite),
        batchSpeedupRatio: Schema.optionalKey(Schema.Finite),
    }),
) {}

class Budgets extends Schema.Opaque<Budgets>()(
    Schema.Struct({
        schemaVersion: Schema.Int,
        deterministic: Schema.Struct({
            maxFalseInvalidations: Schema.Int,
            maxReadmeAffectedTasks: Schema.Int,
            minSingleLeafCacheHitRatePct: Schema.Finite,
            maxOxlintBatchInvocations: Schema.Int,
        }),
        timing: Schema.Struct({
            maxRegressionMultiplier: Schema.Finite,
            nxShowProjectsWarmMaxSeconds: Schema.Finite,
            nxShowProjectsColdMaxSeconds: Schema.Finite,
            nxShowProjectsColdMaxRssBytes: Schema.Int,
            nxAffectedWarmMaxSeconds: Schema.Finite,
            checkOxlintSample20MaxSeconds: Schema.Finite,
        }),
    }),
) {}

const BudgetsJson = Schema.fromJsonString(Budgets);

class Baseline extends Schema.Opaque<Baseline>()(
    Schema.Struct({
        nxShowProjects: Schema.optionalKey(
            Schema.Struct({
                warm: Schema.optionalKey(Schema.Struct({ wallSeconds: Schema.Finite })),
                cold: Schema.optionalKey(Schema.Struct({ wallSeconds: Schema.Finite, maxRssBytes: Schema.optionalKey(Schema.Int) })),
            }),
        ),
        affected: Schema.optionalKey(Schema.Struct({ warmWallSeconds: Schema.Finite })),
        checkOxlintSample20: Schema.optionalKey(Schema.Struct({ projects: Schema.String.pipe(Schema.Array, Schema.optionalKey), wallSeconds: Schema.Finite })),
        batchExecutors: Schema.optionalKey(Schema.Record(Schema.String, Schema.Struct({ wallSeconds: Schema.Finite }))),
    }),
) {}

const BaselineJson = Schema.fromJsonString(Baseline);

class Comparison extends Schema.Opaque<Comparison>()(
    Schema.Struct({
        metric: Schema.String,
        tier: ComparisonTier,
        unit: Schema.String,
        current: Schema.Finite,
        baseline: Schema.optionalKey(Schema.Finite),
        budget: Schema.Finite,
        direction: Schema.Literals(['max', 'min']),
        deltaPct: Schema.optionalKey(Schema.Finite),
        status: ComparisonStatus,
    }),
) {}

const opaqueCodec = <A, E>(schema: Schema.Codec<A, E>): Schema.Codec<A, E> => schema;

class BenchmarkReport extends Schema.Opaque<BenchmarkReport>()(
    Schema.Struct({
        schemaVersion: Schema.Int,
        capturedAt: Schema.String,
        git: Schema.Struct({ head: Schema.String }),
        machine: Schema.Struct({
            platform: Schema.String,
            release: Schema.String,
            nodeVersion: Schema.String,
            cpuModel: Schema.String,
            cpuCores: Schema.Int,
            totalMemoryBytes: Schema.Int,
        }),
        projectGraph: Schema.Struct({ projects: Schema.Int, edges: Schema.Int, uniqueTargets: Schema.Int, targetInstances: Schema.Int }),
        nxShowProjects: Schema.optionalKey(Schema.Struct({ warm: opaqueCodec(GraphRunMetrics), cold: opaqueCodec(GraphRunMetrics) })),
        affected: AffectedMetrics.pipe(opaqueCodec, Schema.optionalKey),
        cacheInvalidation: invalidation.InvalidationSummary.pipe(opaqueCodec, Schema.optionalKey),
        checkOxlintSample20: Schema.optionalKey(Schema.Struct({ projects: Schema.Array(Schema.String), wallSeconds: Schema.Finite, maxRssBytes: Schema.Int })),
        batchExecutors: Schema.Record(Schema.String, opaqueCodec(BatchMetrics)),
        comparisons: Comparison.pipe(opaqueCodec, Schema.Array),
        gatePassed: Schema.Boolean,
    }),
) {}

const BenchmarkReportJson = Schema.fromJsonString(BenchmarkReport, { space: 4 });

// --- [SERVICES] ------------------------------------------------------------------------

const NX = fileURLToPath(import.meta.resolve('nx/bin/nx'));
const DEFAULT_BUDGETS = Result.getOrThrow(Schema.decodeResult(Budgets)(defaultBudgets));

// --- [OPERATIONS] ----------------------------------------------------------------------

const round = (value: number, digits = 2): number => {
    const scale = 10 ** digits;
    return Math.round(value * scale) / scale;
};

const sumByName = (entries: readonly ProfileEntry[]): ReadonlyMap<string, number> => new Map(Record.toEntries(Array.groupBy(entries, Struct.get('name'))).map(([name, rows]) => [name, round(EffectNumber.sumAll(rows.map(Struct.get('durationMs'))))] as const));

const groupPluginSpans = (entries: readonly ProfileEntry[], extract: (name: string) => Option.Option<string>): Record<string, number> =>
    pipe(
        entries,
        Array.filterMap((entry) =>
            entry.source === 'js'
                ? Option.match(extract(entry.name), {
                      onNone: () => Result.failVoid,
                      onSome: (key) => Result.succeed([key, entry.durationMs] as const),
                  })
                : Result.failVoid,
        ),
        Array.groupBy(([key]) => key),
        Record.map((rows) => round(EffectNumber.sumAll(rows.map(([, duration]) => duration)))),
    );

const parseProfileReports = (reports: readonly ProfileReport[]): ProfileTimings => {
    const mainReports = reports.filter(({ role }) => role === 'main');
    const allEntries = reports.flatMap(Struct.get('entries'));
    const mainEntries = mainReports.flatMap(Struct.get('entries'));
    const workerEntries = reports.filter(({ role }) => role !== 'main').flatMap(Struct.get('entries'));
    const jsSource = (mainEntries.length > 0 ? mainEntries : allEntries).filter(({ source }) => source === 'js');
    const jsSums = sumByName(jsSource);
    const allJsEntries = allEntries.filter(({ source }) => source === 'js');
    const allJsSums = sumByName(allJsEntries);
    const batchEntries = allJsEntries.filter(({ name }) => name === 'TaskOrchestrator-run-batch');
    const taskExecutions = jsSource.filter(({ name }) => name === 'task-execution').map(Struct.get('durationMs'));
    const gcReports = Array.getSomes(reports.map(({ gc }) => Option.fromUndefinedOr(gc)));
    const eldValues = Array.filter(
        reports.map(({ eventLoopDelay }) => eventLoopDelay?.p99Ms),
        Predicate.isNumber,
    );
    const wallClocks = (mainReports.length > 0 ? mainReports : reports).map(Struct.get('wallClockMs'));
    const pluginSpans = (extract: (name: string) => Option.Option<string>) => ({ ...groupPluginSpans(workerEntries, extract), ...groupPluginSpans(mainEntries, extract) });
    return {
        jsWallClockMs: wallClocks.length === 0 ? 0 : round(Math.max(...wallClocks)),
        codeLoading: jsSums.get('code-loading') ?? 0,
        loadDefaultNxPlugins: jsSums.get('loadDefaultNxPlugins') ?? 0,
        loadSpecifiedNxPlugins: jsSums.get('loadSpecifiedNxPlugins') ?? 0,
        createProjectGraphAsync: jsSums.get('createProjectGraphAsync') ?? 0,
        retrieveProjectConfigurations: jsSums.get('createProjectGraphAsync >> retrieve-project-configurations') ?? 0,
        buildProjectConfigs: jsSums.get('build-project-configs') ?? 0,
        createNodesMerge: jsSums.get('createNodes:merge') ?? 0,
        createDependencies: jsSums.get('createDependencies') ?? 0,
        writeCache: jsSums.get('write cache') ?? 0,
        hashMultipleTasks: allJsSums.get('hashMultipleTasks') ?? 0,
        taskOrchestratorRunBatch: round(EffectNumber.sumAll(batchEntries.map(Struct.get('durationMs')))),
        taskExecution: taskExecutions.length === 0 ? 0 : round(Math.max(...taskExecutions)),
        batchInvocations: batchEntries.length,
        gcTotalMs: round(EffectNumber.sumAll(gcReports.map(Struct.get('totalMs')))),
        gcMajorMs: round(EffectNumber.sumAll(gcReports.map(Struct.get('majorMs')))),
        gcCount: EffectNumber.sumAll(gcReports.map(Struct.get('count'))),
        eldP99Ms: eldValues.length === 0 ? 0 : round(Math.max(...eldValues)),
        pluginsLoad: pluginSpans((name) => (name.startsWith('Load Nx Plugin: ') ? Option.some(name.slice('Load Nx Plugin: '.length)) : Option.none())),
        pluginsCreateNodes: pluginSpans((name) => (name.endsWith(':createNodes') ? Option.some(name.slice(0, -':createNodes'.length)) : Option.none())),
        nativeSpans: Record.fromEntries(sumByName(allEntries.filter(({ source }) => source === 'native'))),
    };
};

const decodeTaskTraceSpan = Schema.decodeUnknownOption(TaskTraceSpan);

const analyzeTaskTrace = (rawEvents: readonly unknown[], projectGraph: ProjectGraph, nxJson?: NxJsonConfiguration): Option.Option<{ readonly criticalPathMs: number; readonly coordinatorOverheadMs: number }> => {
    const spans = Array.getSomes(rawEvents.map((event) => decodeTaskTraceSpan(event)));
    if (spans.length === 0) {
        return Option.none();
    }
    const timings = new Map<string, TaskTiming>(spans.map((span) => [span.name, { startTime: span.ts / 1000, endTime: (span.ts + span.dur) / 1000, continuous: false }]));
    const statuses = new Map<string, TaskResult['status']>(spans.map((span) => [span.name, span.args.status]));
    const configuredSpans = spans.filter(({ args: { target } }) => projectGraph.nodes[target.project]?.data.targets?.[target.target]?.executor !== undefined);
    const projects = Array.dedupe(configuredSpans.map(({ args }) => args.target.project));
    const targets = Array.dedupe(configuredSpans.map(({ args }) => args.target.target));
    const configurations = Array.dedupe(configuredSpans.map(({ args }) => args.target.configuration));
    const configuration = configurations.length === 1 ? configurations[0] : undefined;
    const taskGraph = createTaskGraph(projectGraph, {}, projects, targets, configuration, {});
    const { discrete: parallel } = getThreadPoolSize(nxJson?.parallel === undefined ? { lifeCycle: {} } : { lifeCycle: {}, parallel: nxJson.parallel }, taskGraph);
    const summary = new PerformanceAnalysis(timings, statuses, taskGraph, new Map(), parallel, { skipNxCache: true, ...(nxJson !== undefined && { nxJson }) }).summary();
    return summary === null ? Option.none() : Option.some({ criticalPathMs: round(summary.criticalPathDuration), coordinatorOverheadMs: round(summary.coordinatorOverhead) });
};

const effectiveMax = (goalMax: number, baselineValue: number | undefined, multiplier: number) => (baselineValue === undefined || baselineValue <= 0 ? goalMax : round(Math.min(goalMax, baselineValue * multiplier), 3));

const checkMetric = ({
    metric,
    tier,
    unit,
    current,
    budget,
    direction,
    minFloor,
    baseline,
    deterministicOnly,
}: {
    readonly metric: string;
    readonly tier: typeof ComparisonTier.Type;
    readonly unit: string;
    readonly current: number;
    readonly budget: number;
    readonly direction: 'max' | 'min';
    readonly minFloor?: number;
    readonly baseline?: number | undefined;
    readonly deterministicOnly: boolean;
}): Comparison => {
    const passed = (direction === 'max' ? current <= budget : current >= budget) && (minFloor === undefined || current >= minFloor);
    const failureStatus: typeof ComparisonStatus.Type = tier === 'timing' && deterministicOnly ? 'warn' : 'fail';
    const status: typeof ComparisonStatus.Type = passed ? 'pass' : failureStatus;
    const deltaPct = baseline === undefined || baseline === 0 ? undefined : round(((current - baseline) / baseline) * 100);
    return { metric, tier, unit, current, ...(baseline !== undefined && { baseline }), budget, direction, ...(deltaPct !== undefined && { deltaPct }), status };
};

const evaluateBudgets = (
    report: Pick<BenchmarkReport, 'nxShowProjects' | 'affected' | 'cacheInvalidation' | 'batchExecutors'>,
    budgets: Budgets,
    baselineOpt: Option.Option<Baseline>,
    { deterministicOnly }: { readonly deterministicOnly: boolean },
): { readonly comparisons: readonly Comparison[]; readonly gatePassed: boolean } => {
    const base = Option.getOrUndefined(baselineOpt);
    const mult = budgets.timing.maxRegressionMultiplier;
    const oxlintSample = report.batchExecutors['typescript:check:sample20'];
    const oxlintFull = report.batchExecutors['typescript:check:full'];
    const timing = (metric: string, unit: string, current: number, goalMax: number, baseline?: number) => checkMetric({ metric, tier: 'timing', unit, current, budget: effectiveMax(goalMax, baseline, mult), direction: 'max', baseline, deterministicOnly });
    const comparisons: readonly Comparison[] = [
        ...(report.cacheInvalidation === undefined
            ? []
            : [
                  checkMetric({ metric: 'cacheInvalidation.totalFalseInvalidations', tier: 'deterministic', unit: 'count', current: report.cacheInvalidation.totalFalseInvalidations, budget: budgets.deterministic.maxFalseInvalidations, direction: 'max', deterministicOnly }),
                  checkMetric({ metric: 'cacheInvalidation.readmeAffectedTasks', tier: 'deterministic', unit: 'count', current: report.cacheInvalidation.readmeAffectedTasks, budget: budgets.deterministic.maxReadmeAffectedTasks, direction: 'max', deterministicOnly }),
                  checkMetric({ metric: 'cacheInvalidation.minLeafCacheHitRatePct', tier: 'deterministic', unit: '%', current: report.cacheInvalidation.minLeafCacheHitRatePct, budget: budgets.deterministic.minSingleLeafCacheHitRatePct, direction: 'min', deterministicOnly }),
              ]),
        ...(oxlintFull === undefined ? [] : [checkMetric({ metric: 'batch.oxlintFull.batchInvocations', tier: 'deterministic', unit: 'count', current: oxlintFull.batchInvocations, budget: budgets.deterministic.maxOxlintBatchInvocations, direction: 'max', minFloor: 1, deterministicOnly })]),
        ...(oxlintSample === undefined
            ? []
            : [
                  checkMetric({ metric: 'batch.oxlintSample20.batchInvocations', tier: 'deterministic', unit: 'count', current: oxlintSample.batchInvocations, budget: budgets.deterministic.maxOxlintBatchInvocations, direction: 'max', minFloor: 1, deterministicOnly }),
                  timing('batch.oxlintSample20.wallSeconds', 's', oxlintSample.wallSeconds, budgets.timing.checkOxlintSample20MaxSeconds, base?.checkOxlintSample20?.wallSeconds ?? base?.batchExecutors?.['typescript:check:sample20']?.wallSeconds),
              ]),
        ...(report.nxShowProjects === undefined
            ? []
            : [
                  timing('nxShowProjects.warm.wallSeconds', 's', report.nxShowProjects.warm.wallSeconds, budgets.timing.nxShowProjectsWarmMaxSeconds, base?.nxShowProjects?.warm?.wallSeconds),
                  timing('nxShowProjects.cold.wallSeconds', 's', report.nxShowProjects.cold.wallSeconds, budgets.timing.nxShowProjectsColdMaxSeconds, base?.nxShowProjects?.cold?.wallSeconds),
                  timing('nxShowProjects.cold.maxRssBytes', 'bytes', report.nxShowProjects.cold.maxRssBytes, budgets.timing.nxShowProjectsColdMaxRssBytes, base?.nxShowProjects?.cold?.maxRssBytes),
              ]),
        ...(report.affected === undefined ? [] : [timing('affected.warmWallSeconds', 's', report.affected.warmWallSeconds, budgets.timing.nxAffectedWarmMaxSeconds, base?.affected?.warmWallSeconds)]),
    ];
    return { comparisons, gatePassed: comparisons.every(({ status }) => status !== 'fail') };
};

const findDominantMatches = (projectGraph: ProjectGraph, executors: readonly string[], preferredTargets: readonly string[]) => {
    const matches = Record.keys(projectGraph.nodes)
        .toSorted(Order.String)
        .flatMap((project) => {
            const targets = projectGraph.nodes[project]?.data.targets ?? {};
            const target = preferredTargets.find((name) => {
                const candidate = targets[name]?.executor;
                return candidate !== undefined && executors.includes(candidate);
            });
            const executor = target === undefined ? undefined : targets[target]?.executor;
            return target === undefined || executor === undefined ? [] : [{ project, target, executor }];
        });
    const grouped = Record.values(Array.groupBy(matches, Struct.get('target'))).toSorted((left, right) => right.length - left.length || Order.String(left[0].target, right[0].target));
    return grouped[0] ?? [];
};

const selectBatchSamples = (projectGraph: ProjectGraph, baseline: Option.Option<Baseline>): readonly BatchSuite[] => {
    const tsMatches = findDominantMatches(projectGraph, ['@rasm/nx-typescript:check'], ['check', 'check--oxlint']);
    const tsProjects = new Set(tsMatches.map(Struct.get('project')));
    const matchedBaseline = (Option.getOrUndefined(baseline)?.checkOxlintSample20?.projects ?? []).filter((name) => tsProjects.has(name));
    const sample20 = (matchedBaseline.length > 0 ? matchedBaseline : tsMatches.slice(0, 20).map(Struct.get('project'))).toSorted(Order.String);
    const [tsHead] = tsMatches;
    const extra = BATCH_EXECUTORS.flatMap(({ id, executors, targets, limit, excludeSelf, excludeHosted }) => {
        const matched = findDominantMatches(projectGraph, executors, targets).filter(({ project }) => {
            if (excludeSelf === true && project === packageJson.name) {
                return false;
            }
            if (excludeHosted === true) {
                const data = projectGraph.nodes[project]?.data;
                if (data?.tags?.includes('docker') === true || data?.metadata?.['host'] !== undefined) {
                    return false;
                }
            }
            return true;
        });
        const [head] = matched;
        if (head === undefined) {
            return [];
        }
        const selected = limit === undefined ? matched : matched.slice(0, limit);
        return [{ id, executor: head.executor, target: head.target, projects: selected.map(Struct.get('project')) }];
    });
    if (tsHead === undefined) {
        return extra;
    }
    return [...(sample20.length > 0 ? [{ id: 'typescript:check:sample20', executor: tsHead.executor, target: tsHead.target, projects: sample20 }] : []), { id: 'typescript:check:full', executor: tsHead.executor, target: tsHead.target, projects: tsMatches.map(Struct.get('project')) }, ...extra];
};

const formatMiB = (bytes: number) => `${round(bytes / (1024 * 1024))} MiB`;

const markdownTable = (heading: string, headers: readonly string[], align: readonly string[], rows: readonly (readonly (string | number)[])[]): readonly string[] => (rows.length === 0 ? [] : [heading, '', `| ${headers.join(' | ')} |`, `| ${align.join(' | ')} |`, ...rows.map((cells) => `| ${cells.join(' | ')} |`), '']);

const renderMarkdownSummary = (report: BenchmarkReport): string => {
    const graphSection =
        report.nxShowProjects === undefined
            ? []
            : [
                  ...markdownTable(
                      '## Project Graph (`nx show projects`)',
                      ['Mode', 'Mean (s)', 'Median (s)', 'Min..Max (s)', 'Peak RSS', 'JS Wall (ms)', 'GC (ms)', 'ELD p99 (ms)'],
                      ['---', '---:', '---:', '---', '---:', '---:', '---:', '---:'],
                      [['warm', report.nxShowProjects.warm] as const, ['cold', report.nxShowProjects.cold] as const].map(([label, row]) => [
                          label,
                          `${row.wallSeconds}s`,
                          `${row.medianSeconds}s`,
                          `${row.minSeconds}..${row.maxSeconds}s`,
                          formatMiB(row.maxRssBytes),
                          row.timingsMs.jsWallClockMs,
                          row.timingsMs.gcTotalMs,
                          row.timingsMs.eldP99Ms,
                      ]),
                  ),
                  ...markdownTable(
                      '### Top Plugin `createNodes` (Cold)',
                      ['Plugin', 'Cold `createNodes` (ms)', 'Warm `createNodes` (ms)', 'Load (ms)'],
                      ['---', '---:', '---:', '---:'],
                      Record.toEntries(report.nxShowProjects.cold.timingsMs.pluginsCreateNodes)
                          .toSorted(([, left], [, right]) => right - left)
                          .map(([plugin, coldMs]) => [`\`${plugin}\``, coldMs, report.nxShowProjects?.warm.timingsMs.pluginsCreateNodes[plugin] ?? 0, report.nxShowProjects?.cold.timingsMs.pluginsLoad[plugin] ?? 0]),
                  ),
              ];
    const affectedSection =
        report.affected === undefined
            ? []
            : markdownTable(
                  '## Affected Calculation Latency (`nx show projects --affected`)',
                  ['Probe File', 'Mean (s)', 'Median (s)', 'Min..Max (s)', 'Runs'],
                  ['---', '---:', '---:', '---', '---:'],
                  [[`\`${report.affected.probeFile}\``, `${report.affected.warmWallSeconds}s`, `${report.affected.medianSeconds}s`, `${report.affected.minSeconds}..${report.affected.maxSeconds}s`, report.affected.runs]],
              );
    const invalidationSection =
        report.cacheInvalidation === undefined
            ? []
            : markdownTable(
                  '## Cache Hit-Rate & False-Invalidation Matrix',
                  ['Ecosystem', 'Kind', 'Probe File', 'Affected / Total', 'Cache Hit %', 'False Invalidations'],
                  ['---', '---', '---', '---:', '---:', '---:'],
                  report.cacheInvalidation.results.map(({ probe, affectedTasks, totalTasks, cacheHitRatePct, falseInvalidations }) => [probe.ecosystem, probe.kind, `\`${probe.file}\``, `${affectedTasks}/${totalTasks}`, `${cacheHitRatePct}%`, falseInvalidations.length]),
              );
    const batchSection = markdownTable(
        '## Batched Executor Throughput',
        ['Suite', 'Executor', 'Projects', 'Wall (s)', 'Tasks/s', 'Batches', 'Collapse', 'Critical Path', 'Speedup', 'Peak RSS'],
        ['---', '---', '---:', '---:', '---:', '---:', '---:', '---:', '---:', '---:'],
        Record.values(report.batchExecutors).map((row) => [
            `\`${row.id}\``,
            `\`${row.executor}\``,
            row.projectCount,
            `${row.wallSeconds}s`,
            row.tasksPerSecond,
            row.batchInvocations,
            `${row.batchCollapseRatio}x`,
            row.criticalPathMs === undefined ? '—' : `${row.criticalPathMs} ms`,
            row.batchSpeedupRatio === undefined ? '—' : `${row.batchSpeedupRatio}x`,
            formatMiB(row.maxRssBytes),
        ]),
    );
    const gateSection = markdownTable(
        '## Regression Gate',
        ['Metric', 'Tier', 'Current', 'Baseline', 'Budget', 'Delta', 'Status'],
        ['---', '---', '---:', '---:', '---:', '---:', ':---:'],
        report.comparisons.map((row) => [
            `\`${row.metric}\``,
            row.tier,
            `${row.current} ${row.unit}`,
            row.baseline === undefined ? '—' : `${row.baseline} ${row.unit}`,
            `${row.direction === 'max' ? '<=' : '>='} ${row.budget} ${row.unit}`,
            row.deltaPct === undefined ? '—' : `${row.deltaPct >= 0 ? '+' : ''}${row.deltaPct}%`,
            row.status.toUpperCase(),
        ]),
    );
    return [
        `# Nx Workspace Benchmark Report (\`${report.git.head.slice(0, 9)}\`)`,
        '',
        `- **Graph**: ${report.projectGraph.projects} projects, ${report.projectGraph.edges} edges, ${report.projectGraph.uniqueTargets} unique targets (${report.projectGraph.targetInstances} instances)`,
        `- **Machine**: ${report.machine.platform} ${report.machine.release}, Node ${report.machine.nodeVersion}, ${report.machine.cpuCores} cores (${report.machine.cpuModel}), ${formatMiB(report.machine.totalMemoryBytes)} RAM`,
        `- **Gate**: **${report.gatePassed ? 'PASS' : 'FAIL'}**`,
        '',
        ...graphSection,
        ...affectedSection,
        ...invalidationSection,
        ...batchSection,
        ...gateSection,
    ].join('\n');
};

const runCaptured = Effect.fnUntraced(function* (argv: Array.NonEmptyReadonlyArray<string>, cwd: string, extraEnv: Readonly<Record<string, string>> = {}) {
    const handle = yield* ChildProcess.make(argv[0], argv.slice(1), { cwd, env: { ...env, ...extraEnv }, stdin: 'ignore', detached: false });
    const [stdout, stderr, exitCode] = yield* Effect.all([handle.stdout.pipe(Stream.decodeText, Stream.mkString), handle.stderr.pipe(Stream.decodeText, Stream.mkString), handle.exitCode], { concurrency: 'unbounded' });
    return { stdout, stderr, exitCode };
}, Effect.scoped);

const quoteCommand = (words: readonly string[], format: CommandLine.Format = 'posix') => Effect.fromResult(CommandLine.join(words, { format })).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `Failed to quote command: ${words.join(' ')}`)));

const formatPrepareCommand = (words: readonly string[], targetPlatform: NodeJS.Platform = platform()) => (targetPlatform === 'win32' ? quoteCommand(words, 'windows').pipe(Effect.map((command) => `"${command}"`)) : quoteCommand(words, 'posix'));

const runHyperfine = Effect.fnUntraced(function* (nxArgs: readonly string[], { warmup, minRuns }: { readonly warmup: number; readonly minRuns: number }, extraEnv: Readonly<Record<string, string>>, prepareCommand?: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const jsonOut = path.join(yield* fs.makeTempDirectoryScoped({ prefix: 'nx-bench-hf-' }), 'hyperfine.json');
    const targetCmd = yield* quoteCommand([execPath, NX, ...nxArgs], 'posix');
    const argv = Array.make('hyperfine', '--style=none', '--warmup', String(warmup), '--min-runs', String(minRuns), '--export-json', jsonOut, ...(prepareCommand === undefined ? [] : ['--prepare', prepareCommand]), targetCmd);
    const { stderr, exitCode } = yield* runCaptured(argv, workspaceRoot, { ...NX_BENCH_ENV, ...extraEnv });
    if (exitCode !== 0) {
        return yield* new Cause.UnknownError(stderr, `hyperfine failed (${exitCode}) on nx ${nxArgs.join(' ')}`);
    }
    return Array.headNonEmpty((yield* fs.readFileString(jsonOut).pipe(Effect.flatMap(Schema.decodeEffect(HyperfineReport)))).results);
}, Effect.scoped);

const runProfiledPass = Effect.fnUntraced(function* (nxArgs: readonly string[], extraEnv: Readonly<Record<string, string>>, projectGraph?: ProjectGraph, nxJson?: NxJsonConfiguration) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const workDir = yield* fs.makeTempDirectoryScoped({ prefix: 'nx-bench-prof-' });
    const profileDir = path.join(workDir, 'perf');
    const traceFile = projectGraph === undefined ? undefined : path.join(workDir, 'trace.json');
    const { stderr, exitCode } = yield* runCaptured([execPath, NX, ...nxArgs], workspaceRoot, {
        ...NX_BENCH_ENV,
        NX_PERF_LOGGING: profileDir,
        ...(traceFile !== undefined && { NX_PROFILE: traceFile }),
        ...extraEnv,
    });
    if (exitCode !== 0) {
        return yield* new Cause.UnknownError(stderr, `Profiled nx ${nxArgs.join(' ')} exited ${exitCode}`);
    }
    const entries = yield* fs.readDirectory(profileDir).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())));
    const reports = yield* Effect.forEach(
        entries.filter((name) => name.endsWith('.json')),
        (name) => fs.readFileString(path.join(profileDir, name)).pipe(Effect.flatMap(Schema.decodeEffect(ProfileReportJson))),
        { concurrency: 'unbounded' },
    );
    const traceAnalysis =
        traceFile === undefined || projectGraph === undefined
            ? Option.none()
            : yield* fs.readFileString(traceFile).pipe(
                  Effect.flatMap(Schema.decodeEffect(TraceJson)),
                  Effect.map((events) => analyzeTaskTrace(events, projectGraph, nxJson)),
                  Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
              );
    return { timingsMs: parseProfileReports(reports), traceAnalysis };
}, Effect.scoped);

const benchmarkGraphMode = Effect.fnUntraced(function* (cold: boolean) {
    const fs = yield* FileSystem.FileSystem;
    const nxArgs = ['show', 'projects', '--json'] as const;
    const coldDataDir = cold ? yield* fs.makeTempDirectoryScoped({ prefix: 'nx-bench-cold-' }) : undefined;
    const extraEnv = coldDataDir === undefined ? {} : { NX_WORKSPACE_DATA_DIRECTORY: coldDataDir };
    const prepareCmd = coldDataDir === undefined ? undefined : yield* formatPrepareCommand([execPath, '-e', "require('node:fs').rmSync(process.env.NX_WORKSPACE_DATA_DIRECTORY, { recursive: true, force: true })"]);
    const hf = yield* runHyperfine(nxArgs, cold ? RUN_COUNTS.graphCold : RUN_COUNTS.graphWarm, extraEnv, prepareCmd);
    if (coldDataDir !== undefined) {
        yield* fs.remove(coldDataDir, { recursive: true, force: true });
    }
    const { timingsMs } = yield* runProfiledPass(nxArgs, extraEnv);
    const wall = hf.summary.time_wall_clock;
    return {
        command: `NX_DAEMON=false pnpm nx ${nxArgs.join(' ')}`,
        wallSeconds: round(wall.mean, 3),
        medianSeconds: round(wall.median, 3),
        minSeconds: round(wall.min, 3),
        maxSeconds: round(wall.max, 3),
        stddevSeconds: round(wall.stddev ?? 0, 3),
        runs: wall.count,
        userSeconds: round(hf.summary.time_user?.mean ?? 0, 3),
        sysSeconds: round(hf.summary.time_system?.mean ?? 0, 3),
        maxRssBytes: Math.round(hf.summary.memory_peak_resident?.max ?? 0),
        timingsMs,
    } satisfies GraphRunMetrics;
}, Effect.scoped);

const benchmarkAffectedLatency = Effect.fnUntraced(function* (probeFile: string) {
    const nxArgs = ['show', 'projects', '--affected', `--files=${probeFile}`, '--json'] as const;
    const hf = yield* runHyperfine(nxArgs, RUN_COUNTS.affected, {});
    const { timingsMs } = yield* runProfiledPass(nxArgs, {});
    const wall = hf.summary.time_wall_clock;
    return {
        probeFile,
        warmWallSeconds: round(wall.mean, 3),
        medianSeconds: round(wall.median, 3),
        minSeconds: round(wall.min, 3),
        maxSeconds: round(wall.max, 3),
        runs: wall.count,
        timingsMs,
    } satisfies AffectedMetrics;
});

const warmBatchPrerequisites = Effect.fnUntraced(function* (spec: BatchSuite, projectGraph: ProjectGraph) {
    if (spec.target === 'build' || spec.target.startsWith('build--')) {
        return;
    }
    const taskGraph = createTaskGraph(projectGraph, {}, [...spec.projects], [spec.target], undefined, {});
    const selectedIds = new Set(spec.projects.map((project) => `${project}:${spec.target}`));
    const prereqs = Record.values(taskGraph.tasks).filter(({ id, target }) => !selectedIds.has(id) && projectGraph.nodes[target.project]?.data.targets?.[target.target]?.executor !== spec.executor);
    const byTarget = Record.toEntries(Array.groupBy(prereqs, ({ target }) => target.target)).toSorted(([left], [right]) => Order.String(left, right));
    yield* Effect.forEach(
        byTarget,
        Effect.fnUntraced(function* ([target, tasks]) {
            const projects = Array.dedupe(tasks.map(({ target: { project } }) => project)).toSorted(Order.String);
            const { stderr, exitCode } = yield* runCaptured([execPath, NX, 'run-many', `--targets=${target}`, `--projects=${projects.join(',')}`], workspaceRoot, { ...NX_BENCH_ENV, NX_BATCH_MODE: 'true' });
            if (exitCode !== 0) {
                return yield* new Cause.UnknownError(stderr, `Prerequisite warm-up failed (${exitCode}) on ${target} before ${spec.id}`);
            }
        }),
        { discard: true },
    );
});

const benchmarkBatchSuite = Effect.fnUntraced(function* (spec: BatchSuite, projectGraph: ProjectGraph, nxJson: NxJsonConfiguration, compareUnbatched: boolean) {
    yield* warmBatchPrerequisites(spec, projectGraph);
    const nxArgs = ['run-many', `--targets=${spec.target}`, `--projects=${spec.projects.join(',')}`, '--skip-nx-cache', '--exclude-task-dependencies'] as const;
    const hf = yield* runHyperfine(nxArgs, RUN_COUNTS.batch, { NX_BATCH_MODE: 'true' });
    const { timingsMs, traceAnalysis } = yield* runProfiledPass(nxArgs, { NX_BATCH_MODE: 'true' }, projectGraph, nxJson);
    const unbatched = compareUnbatched && spec.id === 'typescript:check:sample20' ? Option.some(yield* runHyperfine(nxArgs, RUN_COUNTS.batch, { NX_BATCH_MODE: 'false' })) : Option.none();
    const wall = hf.summary.time_wall_clock;
    return {
        id: spec.id,
        executor: spec.executor,
        target: spec.target,
        projects: [...spec.projects],
        projectCount: spec.projects.length,
        wallSeconds: round(wall.mean, 3),
        medianSeconds: round(wall.median, 3),
        tasksPerSecond: wall.mean > 0 ? round(spec.projects.length / wall.mean) : 0,
        batchInvocations: timingsMs.batchInvocations,
        batchCollapseRatio: timingsMs.batchInvocations > 0 ? round(spec.projects.length / timingsMs.batchInvocations) : 0,
        taskOrchestratorRunBatchMs: timingsMs.taskOrchestratorRunBatch,
        hashMultipleTasksMs: timingsMs.hashMultipleTasks,
        maxRssBytes: Math.round(hf.summary.memory_peak_resident?.max ?? 0),
        ...Option.match(traceAnalysis, { onNone: () => ({}), onSome: Function.identity }),
        ...Option.match(unbatched, {
            onNone: () => ({}),
            onSome: (slow) => ({
                unbatchedWallSeconds: round(slow.summary.time_wall_clock.mean, 3),
                batchSpeedupRatio: wall.mean > 0 ? round(slow.summary.time_wall_clock.mean / wall.mean) : 1,
            }),
        }),
    } satisfies BatchMetrics;
});

const loadOptionalJson = Effect.fnUntraced(function* <A>(pathOpt: Option.Option<string>, codec: Schema.Codec<A, string>) {
    if (Option.isNone(pathOpt)) {
        return Option.none<A>();
    }
    const fs = yield* FileSystem.FileSystem;
    return Option.some(yield* fs.readFileString(resolve(workspaceRoot, pathOpt.value)).pipe(Effect.flatMap(Schema.decodeEffect(codec))));
});

const writeFileCreatingParent = Effect.fnUntraced(function* (targetPath: string, content: string) {
    const fs = yield* FileSystem.FileSystem;
    const resolved = resolve(workspaceRoot, targetPath);
    yield* fs.makeDirectory(dirname(resolved), { recursive: true });
    yield* fs.writeFileString(resolved, content);
});

const runHarness = Effect.fnUntraced(function* (options: {
    readonly suite: (typeof SUITE_KINDS)[number];
    readonly compare: Option.Option<string>;
    readonly budgets: Option.Option<string>;
    readonly out: Option.Option<string>;
    readonly markdown: Option.Option<string>;
    readonly updateBaseline: Option.Option<string>;
    readonly compareUnbatched: boolean;
    readonly gate: boolean;
    readonly deterministicOnly: boolean;
}) {
    const budgets = Option.getOrElse(yield* loadOptionalJson(options.budgets, BudgetsJson), () => DEFAULT_BUDGETS);
    const baseline = yield* loadOptionalJson(options.compare, BaselineJson);
    const [head, now, projectGraph] = yield* Effect.all(
        [
            runCaptured(['git', 'rev-parse', 'HEAD'], workspaceRoot).pipe(Effect.map(({ stdout, exitCode }) => (exitCode === 0 ? EffectString.trim(stdout) : 'unknown'))),
            DateTime.now,
            Effect.tryPromise({ try: () => createProjectGraphAsync({ exitOnError: false }), catch: (cause) => new Cause.UnknownError(cause, `Failed to construct project graph for ${workspaceRoot}`) }),
        ],
        { concurrency: 'unbounded' },
    );

    const nxJson = readNxJson(workspaceRoot);
    const nxShowProjects = options.suite === 'all' || options.suite === 'graph' ? { warm: yield* benchmarkGraphMode(false), cold: yield* benchmarkGraphMode(true) } : undefined;
    const cacheInvalidation = options.suite === 'all' || options.suite === 'affected' ? yield* invalidation.evaluateWorkspace(workspaceRoot, projectGraph, nxJson) : undefined;
    const affected = cacheInvalidation === undefined ? undefined : yield* benchmarkAffectedLatency(cacheInvalidation.results.find(({ probe }) => probe.kind === 'leaf-source')?.probe.file ?? 'package.json');
    const batchResults = options.suite === 'all' || options.suite === 'batch' ? yield* Effect.forEach(selectBatchSamples(projectGraph, baseline), (spec) => benchmarkBatchSuite(spec, projectGraph, nxJson, options.compareUnbatched)) : [];
    const batchExecutors = Record.fromEntries(batchResults.map((entry) => [entry.id, entry] as const));
    const sample20 = batchExecutors['typescript:check:sample20'];

    const { comparisons, gatePassed } = evaluateBudgets(
        {
            ...(nxShowProjects !== undefined && { nxShowProjects }),
            ...(affected !== undefined && { affected }),
            ...(cacheInvalidation !== undefined && { cacheInvalidation }),
            batchExecutors,
        },
        budgets,
        baseline,
        { deterministicOnly: options.deterministicOnly },
    );
    const nodes = Record.values(projectGraph.nodes);
    const allTargets = nodes.flatMap(({ data }) => Record.keys(data.targets ?? {}));
    const cpuList = cpus();
    const report: BenchmarkReport = {
        schemaVersion: 1,
        capturedAt: DateTime.formatIso(now),
        git: { head },
        machine: { platform: platform(), release: release(), nodeVersion, cpuModel: cpuList[0]?.model ?? 'unknown', cpuCores: cpuList.length, totalMemoryBytes: totalmem() },
        projectGraph: { projects: nodes.length, edges: EffectNumber.sumAll(Record.values(projectGraph.dependencies).map((list) => list.length)), uniqueTargets: new Set(allTargets).size, targetInstances: allTargets.length },
        ...(nxShowProjects !== undefined && { nxShowProjects }),
        ...(affected !== undefined && { affected }),
        ...(cacheInvalidation !== undefined && { cacheInvalidation }),
        ...(sample20 !== undefined && { checkOxlintSample20: { projects: sample20.projects, wallSeconds: sample20.wallSeconds, maxRssBytes: sample20.maxRssBytes } }),
        batchExecutors,
        comparisons,
        gatePassed,
    };

    const jsonText = `${yield* Schema.encodeEffect(BenchmarkReportJson)(report)}\n`;
    const markdownText = renderMarkdownSummary(report);
    yield* Effect.forEach(Array.getSomes([Option.map(options.out, (at) => [at, jsonText] as const), Option.map(options.updateBaseline, (at) => [at, jsonText] as const), Option.map(options.markdown, (at) => [at, `${markdownText}\n`] as const)]), ([targetPath, content]) => writeFileCreatingParent(targetPath, content), {
        discard: true,
    });
    yield* Console.log(markdownText);
    if (options.gate && !gatePassed) {
        const failed = comparisons.filter(({ status }) => status === 'fail').map(({ metric, current, budget, unit }) => `${metric}=${current}${unit} (budget ${budget}${unit})`);
        return yield* new Cause.UnknownError(failed, `Nx benchmark regression gate failed: ${failed.join(', ')}`);
    }
    return report;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const cli = Command.make(
    'nx-bench',
    {
        suite: Flag.Literals('suite', SUITE_KINDS).pipe(Flag.withDefault('all'), Flag.withDescription('Benchmark suite to execute: all, graph, affected, or batch')),
        compare: Flag.optional(Flag.Path('compare')).pipe(Flag.withDescription('Path to baseline.json to compute deltas and tighten regression budgets')),
        budgets: Flag.optional(Flag.Path('budgets')).pipe(Flag.withDescription('Path to budgets.json overriding the committed workspace regression budgets')),
        out: Flag.optional(Flag.Path('out')).pipe(Flag.withDescription('Output path for the structured JSON benchmark report')),
        markdown: Flag.optional(Flag.Path('markdown')).pipe(Flag.withDescription('Output path for the Markdown summary table (e.g. $GITHUB_STEP_SUMMARY)')),
        updateBaseline: Flag.optional(Flag.Path('update-baseline')).pipe(Flag.withDescription('Write this run as the new baseline JSON at the given path')),
        compareUnbatched: Flag.Boolean('compare-unbatched').pipe(Flag.withDefault(false), Flag.withDescription('Also time NX_BATCH_MODE=false on the Oxlint sample to measure batch speedup')),
        gate: Flag.Boolean('gate').pipe(Flag.withDefault(false), Flag.withDescription('Exit non-zero when any active regression budget fails')),
        deterministicOnly: Flag.Boolean('deterministic-only').pipe(Flag.withDefault(false), Flag.withDescription('Fail --gate only on deterministic invariants and report timing/RSS breaches as warnings')),
    },
    (flags) => Effect.asVoid(runHarness(flags)),
).pipe(Command.withDescription('Measures Nx graph creation, affected calculation, cache invalidation accuracy, and batched executor throughput'));

if (import.meta.main) {
    Command.run(cli, { version: '0.1.0' }).pipe(
        Effect.tapCause((cause) =>
            Effect.sync(() => {
                process.stderr.write(`${Cause.pretty(cause)}\n`);
                process.exitCode = 1;
            }),
        ),
        Effect.ignore,
        Effect.scoped,
        Effect.provide(runtime.layer),
        Effect.runFork,
    );
}

const harness = {
    DEFAULT_BUDGETS,
    ProfileReport,
    HyperfineReport,
    parseProfileReports,
    analyzeTaskTrace,
    evaluateBudgets,
    selectBatchSamples,
    formatPrepareCommand,
    renderMarkdownSummary,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { harness };
