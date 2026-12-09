import { availableParallelism, cpus, platform, release, totalmem } from 'node:os';
import { dirname, join } from 'node:path';
import { env, execPath, version } from 'node:process';
import { fileURLToPath } from 'node:url';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { createProjectFileMapUsingProjectGraph, createProjectGraphAsync, type NxJsonConfiguration, type ProjectGraph, workspaceRoot } from '@nx/devkit';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Console, DateTime, Effect, FileSystem, Formatter, Number, Option, Order, Path, Predicate, Record, Result, Schema, Struct } from 'effect';
import { Command, Flag } from 'effect/cli';
import { CommandLine } from 'effect/process';
import { readNxJson } from 'nx/src/config/nx-json';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { PerformanceAnalysis } from 'nx/src/tasks-runner/life-cycles/performance-analysis';
import { getThreadPoolSize } from 'nx/src/tasks-runner/task-orchestrator';
import type { TestUserConfig } from 'vitest/config';
import { resolveConfig } from 'vitest/node';
import manifest from '#/package.json' with { type: 'json' };
import { Probe } from '#/probe';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NX = fileURLToPath(import.meta.resolve('nx/bin/nx'));
const NX_ENV = { NX_DAEMON: 'false', NX_TUI: 'false', NX_NO_CLOUD: 'true' };
const SHOW = ['show', 'projects', '--json'];
const RUNS = { warm: { warmup: 2, minRuns: 10 }, cold: { warmup: 1, minRuns: 5 }, affected: { warmup: 1, minRuns: 5 }, batch: { warmup: 1, minRuns: 3 } };
const VITEST_NODE_SAMPLE7 = ['@rasm/test-format', '@rasm/test-color', '@rasm/test-vector', '@rasm/test-process', '@rasm/test-rpc', '@rasm/test-macos-automation', '@rasm/test-object-model'];
const SECONDS = new Intl.NumberFormat(undefined, { style: 'unit', unit: 'second', unitDisplay: 'narrow', maximumFractionDigits: 3 });
const DECIMAL = new Intl.NumberFormat(undefined, { maximumFractionDigits: 3 });

const SUITES: Record.ReadonlyRecord<string, { readonly executors: readonly string[]; readonly targets: readonly string[]; readonly limit?: number }> = {
    'typescript:check:sample20': { executors: ['@rasm/nx-typescript:check'], targets: ['check'], limit: 20 },
    'typescript:check:full': { executors: ['@rasm/nx-typescript:check'], targets: ['check'] },
    'typescript:check:publishable': { executors: ['@rasm/nx-typescript:check'], targets: ['check--typescript'] },
    'rust:cargo:check': { executors: ['@rasm/nx-rust:cargo', '@rasm/nx-cargo:cargo'], targets: ['check', 'check--clippy'] },
    'dotnet:build': { executors: ['@rasm/nx-dotnet:build'], targets: ['build', 'build--dotnet'] },
    'vitest:test': { executors: ['@rasm/nx-vitest:test'], targets: ['test', 'test--vitest'], limit: 12 },
};

// --- [MODELS] --------------------------------------------------------------------------

const Summary = Schema.Struct({ count: Schema.Int, mean: Schema.Finite, stddev: Schema.NullOr(Schema.Finite), median: Schema.Finite, min: Schema.Finite, max: Schema.Finite });

const Hyperfine = Schema.fromJsonString(
    Schema.Struct({
        results: Schema.NonEmptyArray(
            Schema.Struct({
                summary: Schema.Struct({
                    time_wall_clock: Summary,
                    time_user: Schema.optionalKey(Summary),
                    time_system: Schema.optionalKey(Summary),
                    memory_peak_resident: Schema.optionalKey(Summary),
                    instructions: Schema.optionalKey(Summary),
                }),
            }),
        ),
    }),
);

class Profile extends Schema.Opaque<Profile>()(
    Schema.Struct({
        role: Schema.Literals(['main', 'plugin-worker', 'task-worker', 'daemon']),
        wallClockMs: Schema.Finite,
        entries: Schema.Array(Schema.Struct({ name: Schema.String, durationMs: Schema.Finite, source: Schema.Literals(['js', 'native']) })),
        gc: Schema.optionalKey(Schema.Struct({ totalMs: Schema.Finite, majorMs: Schema.Finite, count: Schema.Int })),
        eventLoopDelay: Schema.optionalKey(Schema.Struct({ p99Ms: Schema.NullOr(Schema.Finite) })),
    }).pipe(Schema.fromJsonString),
) {}

const Span = Schema.Struct({
    name: Schema.String,
    ph: Schema.Literal('X'),
    ts: Schema.Finite,
    dur: Schema.Finite,
    args: Schema.Struct({
        target: Schema.Struct({ project: Schema.String, target: Schema.String, configuration: Schema.optionalKey(Schema.String) }),
        status: Schema.Literals(['success', 'failure', 'skipped', 'local-cache-kept-existing', 'local-cache', 'remote-cache', 'stopped']),
    }),
});

const Timed = Schema.Struct({
    time_wall_clock: Schema.Struct({ mean: Schema.Finite }),
    memory_peak_resident: Schema.optionalKey(Schema.Struct({ max: Schema.Finite })),
    instructions: Schema.optionalKey(Schema.Struct({ mean: Schema.Finite })),
    timingsMs: Schema.optionalKey(Schema.Struct({ batchInvocations: Schema.Int })),
    projects: Schema.String.pipe(Schema.Array, Schema.optionalKey),
});

class Baseline extends Schema.Opaque<Baseline>()(
    Schema.Struct({
        nxShowProjects: Schema.optional(Schema.Struct({ warm: Timed, cold: Timed })),
        affected: Schema.optional(Timed),
        cacheInvalidation: Schema.optional(Schema.Struct({ totalFalseInvalidations: Schema.Int, readmeAffectedTasks: Schema.Int, minLeafCacheHitRatePct: Schema.Finite })),
        batchExecutors: Schema.optional(Schema.Record(Schema.String, Timed)),
        conformance: Schema.optional(Timed),
        vitest: Schema.optional(Schema.Struct({ nodeSample7: Schema.optionalKey(Timed), distinctNodeViteServers: Schema.Int })),
        cache: Schema.optional(Schema.Struct({ nodeCompileCacheFiles: Schema.Int })),
    }),
) {}

const METRICS = {
    'cacheInvalidation.totalFalseInvalidations': { tier: 'deterministic', unit: 'count', read: ({ cacheInvalidation }) => cacheInvalidation?.totalFalseInvalidations },
    'cacheInvalidation.readmeAffectedTasks': { tier: 'deterministic', unit: 'count', read: ({ cacheInvalidation }) => cacheInvalidation?.readmeAffectedTasks },
    'cacheInvalidation.minLeafCacheHitRatePct': { tier: 'deterministic', unit: '%', read: ({ cacheInvalidation }) => cacheInvalidation?.minLeafCacheHitRatePct },
    'batch.oxlintFull.batchInvocations': { tier: 'deterministic', unit: 'count', read: ({ batchExecutors }) => batchExecutors?.['typescript:check:full']?.timingsMs?.batchInvocations },
    'batch.oxlintSample20.batchInvocations': { tier: 'deterministic', unit: 'count', read: ({ batchExecutors }) => batchExecutors?.['typescript:check:sample20']?.timingsMs?.batchInvocations },
    'batch.oxlintSample20.wallSeconds': { tier: 'timing', unit: 's', read: ({ batchExecutors }) => batchExecutors?.['typescript:check:sample20']?.time_wall_clock.mean },
    'batch.oxlintPublishable.batchInvocations': { tier: 'deterministic', unit: 'count', read: ({ batchExecutors }) => batchExecutors?.['typescript:check:publishable']?.timingsMs?.batchInvocations },
    'nxShowProjects.warm.wallSeconds': { tier: 'timing', unit: 's', read: ({ nxShowProjects }) => nxShowProjects?.warm.time_wall_clock.mean },
    'nxShowProjects.cold.wallSeconds': { tier: 'timing', unit: 's', read: ({ nxShowProjects }) => nxShowProjects?.cold.time_wall_clock.mean },
    'nxShowProjects.cold.maxRssBytes': { tier: 'timing', unit: 'bytes', read: ({ nxShowProjects }) => nxShowProjects?.cold.memory_peak_resident?.max },
    'affected.wallSeconds': { tier: 'timing', unit: 's', read: ({ affected }) => affected?.time_wall_clock.mean },
    'conformance.wallSeconds': { tier: 'timing', unit: 's', read: ({ conformance }) => conformance?.time_wall_clock.mean },
    'vitest.nodeSample7.wallSeconds': { tier: 'timing', unit: 's', read: ({ vitest }) => vitest?.nodeSample7?.time_wall_clock.mean },
    'vitest.distinctNodeViteServers': { tier: 'deterministic', unit: 'count', read: ({ vitest }) => vitest?.distinctNodeViteServers },
    'cache.nodeCompileCacheFiles': { tier: 'deterministic', unit: 'count', read: ({ cache }) => cache?.nodeCompileCacheFiles },
} satisfies Record.ReadonlyRecord<string, { readonly tier: 'deterministic' | 'timing'; readonly unit: string; readonly read: (report: Baseline) => number | undefined }>;

class Budgets extends Schema.Opaque<Budgets>()(
    Schema.Struct({
        regressionMultiplier: Schema.Finite,
        bounds: Schema.Record(Schema.Literals(Record.keys(METRICS)), Schema.Struct({ min: Schema.optionalKey(Schema.Finite), max: Schema.optionalKey(Schema.Finite) })),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const sums = (entries: readonly { readonly name: string; readonly durationMs: number }[]) => Record.map(Array.groupBy(entries, Struct.get('name')), (rows) => Number.round(Number.sumAll(rows.map(Struct.get('durationMs'))), 2));
const peak = (values: readonly number[]) => Number.round(Array.reduce(values, 0, Number.max), 2);
const scripts = (profiles: readonly Profile[]) => profiles.flatMap(Struct.get('entries')).filter(({ source }) => source === 'js');

const plugins = (profiles: readonly Profile[], pattern: RegExp) => {
    const renamed = profiles.flatMap(({ role, entries }) => entries.filter(({ source, name }) => source === 'js' && pattern.test(name)).map(({ name, durationMs }) => ({ role, name: name.replace(pattern, '$<plugin>'), durationMs })));
    return { ...sums(renamed.filter(({ role }) => role !== 'main')), ...sums(renamed.filter(({ role }) => role === 'main')) };
};

const timings = (profiles: readonly Profile[]) => {
    const main = profiles.filter(({ role }) => role === 'main');
    const owned = Array.isReadonlyArrayNonEmpty(main) ? main : profiles;
    const spans = sums(scripts(owned));
    const everywhere = sums(scripts(profiles));
    const gc = profiles.flatMap((profile) => Array.fromNullishOr(profile.gc));
    return {
        jsWallClockMs: peak(owned.map(Struct.get('wallClockMs'))),
        codeLoading: spans['code-loading'] ?? 0,
        loadDefaultNxPlugins: spans['loadDefaultNxPlugins'] ?? 0,
        loadSpecifiedNxPlugins: spans['loadSpecifiedNxPlugins'] ?? 0,
        createProjectGraphAsync: spans['createProjectGraphAsync'] ?? 0,
        retrieveProjectConfigurations: spans['createProjectGraphAsync >> retrieve-project-configurations'] ?? 0,
        buildProjectConfigs: spans['build-project-configs'] ?? 0,
        createNodesMerge: spans['createNodes:merge'] ?? 0,
        createDependencies: spans['createDependencies'] ?? 0,
        writeCache: spans['write cache'] ?? 0,
        hashMultipleTasks: everywhere['hashMultipleTasks'] ?? 0,
        taskOrchestratorRunBatch: everywhere['TaskOrchestrator-run-batch'] ?? 0,
        taskExecution: peak(
            scripts(owned)
                .filter(({ name }) => name === 'task-execution')
                .map(Struct.get('durationMs')),
        ),
        batchInvocations: scripts(profiles).filter(({ name }) => name === 'TaskOrchestrator-run-batch').length,
        gcTotalMs: Number.round(Number.sumAll(gc.map(Struct.get('totalMs'))), 2),
        gcMajorMs: Number.round(Number.sumAll(gc.map(Struct.get('majorMs'))), 2),
        gcCount: Number.sumAll(gc.map(Struct.get('count'))),
        eldP99Ms: peak(profiles.flatMap(({ eventLoopDelay }) => Array.fromNullishOr(eventLoopDelay?.p99Ms))),
        pluginsLoad: plugins(profiles, /^Load Nx Plugin: (?<plugin>.+)$/u),
        pluginsCreateNodes: plugins(profiles, /^(?<plugin>.+):createNodes$/u),
        nativeSpans: sums(profiles.flatMap(Struct.get('entries')).filter(({ source }) => source === 'native')),
    };
};

const trace = (events: readonly unknown[], graph: ProjectGraph, nxJson: NxJsonConfiguration = {}) =>
    Option.liftPredicate(
        events.flatMap((event) => Option.toArray(Schema.decodeUnknownOption(Span)(event))),
        Array.isReadonlyArrayNonEmpty,
    ).pipe(
        Option.flatMapNullishOr((spans) => {
            const configured = spans.map(({ args }) => args.target).filter(({ project, target }) => graph.nodes[project]?.data.targets?.[target]?.executor !== undefined);
            const configurations = Array.dedupe(configured.map(Struct.get('configuration')));
            const taskGraph = createTaskGraph(graph, {}, Array.dedupe(configured.map(Struct.get('project'))), Array.dedupe(configured.map(Struct.get('target'))), configurations.length === 1 ? configurations[0] : undefined, {});
            return new PerformanceAnalysis(
                new Map(spans.map(({ name, ts, dur }) => [name, { startTime: ts / 1000, endTime: (ts + dur) / 1000, continuous: false }] as const)),
                new Map(spans.map(({ name, args }) => [name, args.status] as const)),
                taskGraph,
                new Map(),
                getThreadPoolSize({ lifeCycle: {}, ...Struct.pick(nxJson, ['parallel']) }, taskGraph).discrete,
                { skipNxCache: true, nxJson },
            ).summary();
        }),
        Option.map(({ criticalPathDuration, coordinatorOverhead }) => ({ criticalPathMs: Number.round(criticalPathDuration, 2), coordinatorOverheadMs: Number.round(coordinatorOverhead, 2) })),
    );

const prepare = (words: readonly string[], host: NodeJS.Platform = platform()) => Effect.fromResult(host === 'win32' ? Result.map(CommandLine.join(words, { format: 'windows' }), (command) => `"${command}"`) : CommandLine.join(words));

const cleanEnv = (variables: Record.ReadonlyRecord<string, string> = {}) => ({
    ...Record.filter(env, (value, key) => value !== undefined && !key.startsWith('NX_SELF_HOSTED_REMOTE_CACHE_')),
    ...NX_ENV,
    ...variables,
});

const isOxlintTarget = ({ executor, options }: { readonly executor: string; readonly options?: unknown }) => executor !== '@rasm/nx-typescript:check' || options === undefined || (Predicate.hasProperty(options, 'oxlint') && options.oxlint !== undefined);

const suites = (graph: ProjectGraph, baseline: Option.Option<Baseline>) => {
    const rows = Record.toEntries(graph.nodes)
        .filter(([, { data }]) => data.root !== '.')
        .toSorted(Order.mapInput(Order.String, ([project]) => project))
        .flatMap(([project, { data }]) => Record.collect(data.targets ?? {}, (target, { executor, options }: { readonly executor?: string | undefined; readonly options?: unknown }) => (executor === undefined ? [] : [{ project, data, target, executor, options }])).flat());
    const computed = Record.toEntries(SUITES).flatMap(([id, { executors, targets, limit = Infinity }]) => {
        const prior = new Set(
            baseline.pipe(
                Option.filter(() => limit < Infinity),
                Option.flatMapNullishOr(({ batchExecutors }) => batchExecutors?.[id]?.projects),
                Option.getOrElse(Array.empty<string>),
            ),
        );
        const preferred = Array.dedupeWith(
            rows
                .filter(({ project, data, target, executor, options }) => targets.includes(target) && executors.includes(executor) && isOxlintTarget({ executor, options }) && !(target.startsWith('test') && (project === manifest.name || data.tags?.includes('docker') === true || data.metadata?.['host'] !== undefined)))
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
                return { id, ...Struct.pick(Array.headNonEmpty(group), ['executor', 'target']), projects: (kept.size > 0 ? kept : held).values().take(limit).toArray().toSorted(Order.String) };
            });
    });
    const oxlintProjects = new Set(rows.filter(({ executor, options }) => executor === '@rasm/nx-typescript:check' && isOxlintTarget({ executor, options })).map(Struct.get('project')));
    const fullProjects = new Set(computed.find(({ id }) => id === 'typescript:check:full')?.projects);
    const publishableProjects = new Set(computed.find(({ id }) => id === 'typescript:check:publishable')?.projects);
    const covered = fullProjects.union(publishableProjects);
    return fullProjects.isDisjointFrom(publishableProjects) && covered.size === oxlintProjects.size && oxlintProjects.isSubsetOf(covered)
        ? computed
        : new Cause.UnknownError(oxlintProjects, `Check suites must form a disjoint partition of all ${oxlintProjects.size} Oxlint non-root TypeScript projects`).pipe(Effect.fail, Effect.runSync);
};

const gate = ({ report, budgets, baseline, deterministicOnly }: { readonly report: Baseline; readonly budgets: Budgets; readonly baseline: Option.Option<Baseline>; readonly deterministicOnly: boolean }) =>
    Record.toEntries(METRICS).flatMap(([metric, { tier, unit, read }]) =>
        Option.fromUndefinedOr(read(report)).pipe(
            Option.map((current) => {
                const prior = baseline.pipe(
                    Option.flatMapNullishOr(read),
                    Option.filter((value) => tier === 'timing' && value > 0),
                    Option.getOrUndefined,
                );
                const { min = -Infinity, max = Infinity } = budgets.bounds[metric];
                const ceiling = Number.round(Number.min(max, (prior ?? Infinity) * budgets.regressionMultiplier), 3);
                const failure = tier === 'timing' && deterministicOnly ? 'warn' : 'fail';
                return { metric, tier, unit, current, baseline: prior, ...budgets.bounds[metric], ...(ceiling < Infinity && { max: ceiling }), status: Number.between(current, { minimum: min, maximum: ceiling }) ? 'pass' : failure };
            }),
            Option.toArray,
        ),
    );

const measure = Effect.fnUntraced(function* ({
    args,
    runs,
    variables = {},
    prepared,
    traced,
}: {
    readonly args: readonly string[];
    readonly runs: { readonly warmup: number; readonly minRuns: number };
    readonly variables?: Record.ReadonlyRecord<string, string>;
    readonly prepared?: string;
    readonly traced?: { readonly graph: ProjectGraph; readonly nxJson: NxJsonConfiguration };
}) {
    const fs = yield* FileSystem.FileSystem;
    const path = yield* Path.Path;
    const work = yield* fs.makeTempDirectoryScoped({ prefix: 'nx-bench-' });
    const [perf, events, exported] = [path.join(work, 'perf'), path.join(work, 'trace.json'), path.join(work, 'hyperfine.json')];
    const command = [execPath, NX, ...args] as const;
    yield* run(command, { env: cleanEnv({ ...variables, NX_PERF_LOGGING: perf, ...(traced !== undefined && { NX_PROFILE: events }) }), extendEnv: false });
    const profiles = yield* fs.readDirectory(perf).pipe(
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())),
        Effect.flatMap(Effect.forEach((name) => fs.readFileString(path.join(perf, name)).pipe(Effect.flatMap(Schema.decodeEffect(Profile))), { concurrency: 'unbounded' })),
    );
    const critical = yield* Option.fromUndefinedOr(traced).pipe(
        Option.map(({ graph, nxJson }) =>
            fs.readFileString(events).pipe(
                Effect.flatMap(Schema.decodeEffect(Schema.Unknown.pipe(Schema.Array, Schema.fromJsonString))),
                Effect.map((decoded) => trace(decoded, graph, nxJson)),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
            ),
        ),
        Effect.transposeOption,
        Effect.map(Option.flatten),
    );
    yield* run(
        [
            'hyperfine',
            '--style=none',
            '-N',
            '--metrics',
            'time_wall_clock,time_user,time_system,memory_peak_resident,instructions',
            '--warmup',
            `${runs.warmup}`,
            '--min-runs',
            `${runs.minRuns}`,
            '--export-json',
            exported,
            ...Array.fromNullishOr(prepared).flatMap((script) => ['--prepare', script]),
            yield* Effect.fromResult(CommandLine.join(command)),
        ],
        {
            env: cleanEnv(variables),
            extendEnv: false,
        },
    );
    const { summary } = Array.headNonEmpty((yield* fs.readFileString(exported).pipe(Effect.flatMap(Schema.decodeEffect(Hyperfine)))).results);
    return { ...summary, timingsMs: timings(profiles), ...Option.getOrUndefined(critical) };
}, Effect.scoped);

const prebuild = ({ graph, projects, target, excludeExecutor }: { readonly graph: ProjectGraph; readonly projects: readonly string[]; readonly target: string; readonly excludeExecutor: string }) => {
    const prerequisites = Record.values(createTaskGraph(graph, {}, [...projects], [target], undefined, {}).tasks)
        .filter((task) => !(task.target.target === target && projects.includes(task.target.project)) && graph.nodes[task.target.project]?.data.targets?.[task.target.target]?.executor !== excludeExecutor)
        .map(Struct.get('target'));
    return Effect.forEach(
        Record.toEntries(Array.groupBy(prerequisites, Struct.get('target'))).toSorted(Order.mapInput(Order.String, ([name]) => name)),
        ([name, held]) =>
            run(
                [
                    execPath,
                    NX,
                    'run-many',
                    `--targets=${name}`,
                    `--projects=${Array.dedupe(held.map(Struct.get('project')))
                        .toSorted(Order.String)
                        .join(',')}`,
                ],
                { env: cleanEnv({ NX_BATCH_MODE: 'true' }), extendEnv: false },
            ),
        { discard: true },
    ).pipe(Effect.when(Effect.succeed(!target.startsWith('build') && Array.isReadonlyArrayNonEmpty(prerequisites))));
};

const report = Effect.fnUntraced(function* ({ suite, baseline, budgets, compareUnbatched, deterministicOnly }: Command.Command.Config.Infer<typeof flags>) {
    const fs = yield* FileSystem.FileSystem;
    const [head, now, graph] = yield* Effect.all(
        [run(['git', 'rev-parse', 'HEAD']).pipe(Effect.map(({ stdout }) => stdout.trim())), DateTime.now, Effect.tryPromise({ try: () => createProjectGraphAsync({ exitOnError: false }), catch: (cause) => new Cause.UnknownError(cause, `Failed to construct project graph for ${workspaceRoot}`) })],
        { concurrency: 'unbounded' },
    );
    const nxJson = readNxJson(workspaceRoot);
    const selected = (name: typeof suite) => Effect.succeed(suite === 'all' || suite === name);
    const nxShowProjects = yield* Effect.all({
        warm: measure({ args: SHOW, runs: RUNS.warm }),
        cold: Effect.all({ directory: fs.makeTempDirectoryScoped({ prefix: 'nx-bench-cold-' }), prepared: prepare([execPath, '-e', "require('node:fs').rmSync(process.env.NX_WORKSPACE_DATA_DIRECTORY, { recursive: true, force: true })"]) }).pipe(
            Effect.flatMap(({ directory, prepared }) => measure({ args: SHOW, runs: RUNS.cold, variables: { NX_WORKSPACE_DATA_DIRECTORY: directory }, prepared })),
        ),
    }).pipe(Effect.when(selected('graph')));
    const cacheInvalidation = yield* Effect.tryPromise({ try: () => createProjectFileMapUsingProjectGraph(graph), catch: (cause) => new Cause.UnknownError(cause, `Failed to enumerate workspace files for ${workspaceRoot}`) }).pipe(
        Effect.flatMap((files) => Probe.evaluate(graph, nxJson, Probe.select(graph, files))),
        Effect.when(selected('affected')),
    );
    const affected = yield* cacheInvalidation.pipe(
        Option.map(({ results }) => {
            const probeFile = Array.findFirst(results, ({ probe }) => Predicate.isTagged(probe, 'LeafSource')).pipe(
                Option.map(({ probe }) => probe.file),
                Option.getOrElse(() => 'package.json'),
            );
            return Effect.map(measure({ args: ['show', 'projects', '--affected', `--files=${probeFile}`, '--json'], runs: RUNS.affected }), (measured) => ({ probeFile, ...measured }));
        }),
        Effect.transposeOption,
    );
    const batchExecutors = yield* Effect.forEach(
        suites(graph, baseline),
        Effect.fnUntraced(function* ({ id, executor, target, projects }) {
            const args = ['run-many', `--targets=${target}`, `--projects=${projects.join(',')}`, '--skip-nx-cache', '--exclude-task-dependencies'];
            yield* prebuild({ graph, projects, target, excludeExecutor: executor });
            const measured = yield* measure({ args, runs: RUNS.batch, variables: { NX_BATCH_MODE: 'true' }, traced: { graph, nxJson } });
            const unbatched = yield* measure({ args, runs: RUNS.batch, variables: { NX_BATCH_MODE: 'false' } }).pipe(Effect.when(Effect.succeed(compareUnbatched && id === 'typescript:check:sample20')));
            return [id, { executor, target, projects, ...measured, unbatched: Option.getOrUndefined(unbatched) }] as const;
        }),
    ).pipe(Effect.map(Record.fromEntries), Effect.when(selected('batch')));
    const conformance = yield* measure({ args: ['conformance:check'], runs: RUNS.batch }).pipe(Effect.when(selected('conformance')));
    const vitestProjects = VITEST_NODE_SAMPLE7.filter((project) => graph.nodes[project] !== undefined);
    const vitest = yield* Effect.all({
        nodeSample7: prebuild({ graph, projects: vitestProjects, target: 'test', excludeExecutor: '@rasm/nx-vitest:test' }).pipe(
            Effect.andThen(
                measure({
                    args: ['run-many', '-t', 'test', '--skip-nx-cache', '--exclude-task-dependencies', `--projects=${vitestProjects.join(',')}`],
                    runs: RUNS.batch,
                    variables: { NX_BATCH_MODE: 'true' },
                    traced: { graph, nxJson },
                }),
            ),
            Effect.when(Effect.succeed(Array.isReadonlyArrayNonEmpty(vitestProjects))),
        ),
        distinctNodeViteServers: Effect.tryPromise({
            try: () => resolveConfig({ config: join(workspaceRoot, 'vitest.config.ts'), watch: false } satisfies TestUserConfig),
            catch: (cause) => new Cause.UnknownError(cause, `Failed to resolve Vitest config at ${join(workspaceRoot, 'vitest.config.ts')}`),
        }).pipe(Effect.map((resolved) => new Set(resolved.test.resolvedProjects.filter(({ hidden, projectConfig }) => hidden !== true && !projectConfig.browser.enabled).map(({ viteConfig }) => viteConfig)).size)),
    }).pipe(
        Effect.map(({ nodeSample7, distinctNodeViteServers }) => ({
            distinctNodeViteServers,
            ...Option.match(nodeSample7, { onNone: () => ({}), onSome: (held) => ({ nodeSample7: held }) }),
        })),
        Effect.when(selected('vitest')),
    );
    const cache = yield* Effect.scoped(
        Effect.gen(function* () {
            const compileDir = yield* fs.makeTempDirectoryScoped({ prefix: 'nx-bench-compile-cache-' });
            const workspaceDir = yield* fs.makeTempDirectoryScoped({ prefix: 'nx-bench-cache-graph-' });
            const variables = { NX_WORKSPACE_DATA_DIRECTORY: workspaceDir, NODE_COMPILE_CACHE: compileDir };
            yield* run([execPath, NX, ...SHOW], { env: cleanEnv(variables), extendEnv: false });
            yield* run([execPath, NX, ...SHOW], { env: cleanEnv(variables), extendEnv: false });
            const entries = yield* fs.readDirectory(compileDir, { recursive: true });
            const files = yield* Effect.filter(
                entries,
                (entry) =>
                    fs.stat(join(compileDir, entry)).pipe(
                        Effect.map(({ type }) => type === 'File'),
                        Effect.orElseSucceed(() => false),
                    ),
                { concurrency: 'unbounded' },
            );
            return { nodeCompileCacheFiles: files.length };
        }),
    ).pipe(Effect.when(selected('cache')));
    const measured = {
        nxShowProjects: Option.getOrUndefined(nxShowProjects),
        affected: Option.getOrUndefined(affected),
        cacheInvalidation: Option.getOrUndefined(cacheInvalidation),
        batchExecutors: Option.getOrUndefined(batchExecutors),
        conformance: Option.getOrUndefined(conformance),
        vitest: Option.getOrUndefined(vitest),
        cache: Option.getOrUndefined(cache),
    };
    const targets = Record.values(graph.nodes).flatMap(({ data }) => Record.keys(data.targets ?? {}));
    return {
        capturedAt: DateTime.formatIso(now),
        head,
        machine: { platform: platform(), release: release(), nodeVersion: version, cpuModel: cpus()[0]?.model ?? 'unknown', cpuCores: availableParallelism(), totalMemoryBytes: totalmem() },
        projectGraph: { projects: Record.size(graph.nodes), edges: Number.sumAll(Record.values(graph.dependencies).map(Struct.get('length'))), uniqueTargets: new Set(targets).size, targetInstances: targets.length },
        ...measured,
        comparisons: gate({ report: measured, budgets, baseline, deterministicOnly }),
    };
}, Effect.scoped);

const table = (heading: string, columns: Record.ReadonlyRecord<string, string>, rows: readonly (readonly (string | number)[])[]) =>
    Array.match(rows, { onEmpty: () => [], onNonEmpty: (held) => [heading, '', `| ${Record.keys(columns).join(' | ')} |`, `| ${Record.values(columns).join(' | ')} |`, ...held.map((cells) => `| ${cells.join(' | ')} |`), ''] });
const cell = (value: Option.Option<number>, unit: string) => Option.match(value, { onNone: () => '—', onSome: (held) => `${DECIMAL.format(held)}${unit}` });
const over = (numerator: number | undefined, denominator: number | undefined) => Option.flatMap(Option.all([Option.fromUndefinedOr(numerator), Option.fromUndefinedOr(denominator)]), ([held, by]) => Number.divide(held, by));
const mib = (bytes: number | undefined) => cell(over(bytes, 1024 ** 2), ' MiB');

const markdown = ({
    head,
    machine,
    projectGraph,
    nxShowProjects,
    affected,
    cacheInvalidation,
    batchExecutors,
    conformance,
    vitest,
    cache,
    comparisons,
}: Omit<Effect.Success<ReturnType<typeof report>>, 'conformance' | 'vitest' | 'cache'> & Partial<Pick<Effect.Success<ReturnType<typeof report>>, 'conformance' | 'vitest' | 'cache'>>) =>
    [
        `# Nx Workspace Benchmark Report (\`${head.slice(0, 9)}\`)`,
        '',
        `- **Graph**: ${projectGraph.projects} projects, ${projectGraph.edges} edges, ${projectGraph.uniqueTargets} unique targets (${projectGraph.targetInstances} instances)`,
        `- **Machine**: ${machine.platform} ${machine.release}, Node ${machine.nodeVersion}, ${machine.cpuCores} cores (${machine.cpuModel}), ${mib(machine.totalMemoryBytes)} RAM`,
        `- **Gate**: **${comparisons.every(({ status }) => status !== 'fail') ? 'PASS' : 'FAIL'}**`,
        '',
        ...table(
            '## Project Graph (`nx show projects`)',
            { Mode: '---', Mean: '---:', Median: '---:', Range: '---', 'Peak RSS': '---:', 'JS Wall (ms)': '---:', 'GC (ms)': '---:', 'ELD p99 (ms)': '---:' },
            Array.fromNullishOr(nxShowProjects)
                .flatMap(Record.toEntries)
                .map(([mode, { time_wall_clock, memory_peak_resident, timingsMs }]) => [
                    mode,
                    SECONDS.format(time_wall_clock.mean),
                    SECONDS.format(time_wall_clock.median),
                    SECONDS.formatRange(time_wall_clock.min, time_wall_clock.max),
                    mib(memory_peak_resident?.max),
                    timingsMs.jsWallClockMs,
                    timingsMs.gcTotalMs,
                    timingsMs.eldP99Ms,
                ]),
        ),
        ...table(
            '### Top Plugin `createNodes` (Cold)',
            { Plugin: '---', 'Cold `createNodes` (ms)': '---:', 'Warm `createNodes` (ms)': '---:', 'Load (ms)': '---:' },
            Record.toEntries(nxShowProjects?.cold.timingsMs.pluginsCreateNodes ?? {})
                .toSorted(Order.mapInput(Order.flip(Order.Number), ([, milliseconds]) => milliseconds))
                .map(([plugin, milliseconds]) => [`\`${plugin}\``, milliseconds, nxShowProjects?.warm.timingsMs.pluginsCreateNodes[plugin] ?? 0, nxShowProjects?.cold.timingsMs.pluginsLoad[plugin] ?? 0]),
        ),
        ...table(
            '## Affected Calculation Latency (`nx show projects --affected`)',
            { 'Probe File': '---', Mean: '---:', Median: '---:', Range: '---', Runs: '---:' },
            Array.fromNullishOr(affected).map(({ probeFile, time_wall_clock }) => [`\`${probeFile}\``, SECONDS.format(time_wall_clock.mean), SECONDS.format(time_wall_clock.median), SECONDS.formatRange(time_wall_clock.min, time_wall_clock.max), time_wall_clock.count]),
        ),
        ...table(
            '## Cache Hit-Rate & False-Invalidation Matrix',
            { Ecosystem: '---', Probe: '---', File: '---', 'Affected / Total': '---:', 'Cache Hit %': '---:', 'False Invalidations': '---:' },
            (cacheInvalidation?.results ?? []).map(({ probe, affectedTasks, totalTasks, cacheHitRatePct, falseInvalidations }) => [Predicate.isTagged(probe, 'Readme') ? '—' : probe.ecosystem, probe._tag, `\`${probe.file}\``, `${affectedTasks}/${totalTasks}`, `${cacheHitRatePct}%`, falseInvalidations.length]),
        ),
        ...table(
            '## Batched Executor Throughput',
            { Suite: '---', Executor: '---', Projects: '---:', Wall: '---:', 'Tasks/s': '---:', Batches: '---:', Collapse: '---:', 'Critical Path': '---:', Speedup: '---:', 'Peak RSS': '---:' },
            Record.toEntries(batchExecutors ?? {}).map(([id, row]) => [
                `\`${id}\``,
                `\`${row.executor}\``,
                row.projects.length,
                SECONDS.format(row.time_wall_clock.mean),
                cell(over(row.projects.length, row.time_wall_clock.mean), ''),
                row.timingsMs.batchInvocations,
                cell(over(row.projects.length, row.timingsMs.batchInvocations), 'x'),
                cell(Option.fromUndefinedOr(row.criticalPathMs), ' ms'),
                cell(over(row.unbatched?.time_wall_clock.mean, row.time_wall_clock.mean), 'x'),
                mib(row.memory_peak_resident?.max),
            ]),
        ),
        ...table('## Conformance, Vitest & Node Compile Cache', { Surface: '---', Value: '---:' }, [
            ...Array.fromNullishOr(conformance).map(({ time_wall_clock }) => ['`nx conformance:check`', SECONDS.format(time_wall_clock.mean)]),
            ...Array.fromNullishOr(vitest?.nodeSample7).map(({ time_wall_clock }) => ['Vitest Node sample (7)', SECONDS.format(time_wall_clock.mean)]),
            ...Array.fromNullishOr(vitest).map(({ distinctNodeViteServers }) => ['Distinct Node Vite servers', distinctNodeViteServers]),
            ...Array.fromNullishOr(cache).map(({ nodeCompileCacheFiles }) => ['Node compile-cache files', nodeCompileCacheFiles]),
        ]),
        ...table(
            '## Regression Gate',
            { Metric: '---', Tier: '---', Current: '---:', Baseline: '---:', Budget: '---:', Delta: '---:', Status: ':---:' },
            comparisons.map(({ metric, tier, unit, current, baseline, min, max, status }) => [
                `\`${metric}\``,
                tier,
                `${DECIMAL.format(current)} ${unit}`,
                cell(Option.fromUndefinedOr(baseline), ` ${unit}`),
                [...Array.fromNullishOr(min).map((value) => `>= ${DECIMAL.format(value)} ${unit}`), ...Array.fromNullishOr(max).map((value) => `<= ${DECIMAL.format(value)} ${unit}`)].join(', '),
                cell(
                    Option.map(over(current, baseline), (value) => (value - 1) * 100),
                    '%',
                ),
                status.toUpperCase(),
            ]),
        ),
    ].join('\n');

// --- [COMPOSITION] ---------------------------------------------------------------------

const flags = {
    suite: Flag.Literals('suite', ['all', 'graph', 'affected', 'batch', 'conformance', 'vitest', 'cache']).pipe(Flag.withDefault('all'), Flag.withDescription('Benchmark suite to execute: all, graph, affected, batch, conformance, vitest, or cache')),
    baseline: Flag.FileSchema('baseline', Baseline).pipe(Flag.optional, Flag.withDescription('Earlier JSON report to compute deltas from and tighten timing budgets against')),
    budgets: Flag.FileSchema('budgets', Budgets).pipe(Flag.withDescription('JSON budgets file stating the bound of every metric and the regression multiplier')),
    out: Flag.Path('out').pipe(Flag.optional, Flag.withDescription('Output path for the JSON report, readable as a later --baseline')),
    markdown: Flag.Path('markdown').pipe(Flag.optional, Flag.withDescription('Output path for the Markdown summary (e.g. $GITHUB_STEP_SUMMARY)')),
    compareUnbatched: Flag.Boolean('compare-unbatched').pipe(Flag.withDefault(false), Flag.withDescription('Also time NX_BATCH_MODE=false on the Oxlint sample to measure batch speedup')),
    gate: Flag.Boolean('gate').pipe(Flag.withDefault(false), Flag.withDescription('Exit non-zero when any active regression budget fails')),
    deterministicOnly: Flag.Boolean('deterministic-only').pipe(Flag.withDefault(false), Flag.withDescription('Fail --gate only on deterministic invariants and report timing and RSS breaches as warnings')),
};

const Benchmark = { Hyperfine, timings, trace, prepare, suites, gate, markdown };

if (import.meta.main) {
    Command.make(
        'nx-bench',
        flags,
        Effect.fnUntraced(function* (options) {
            const fs = yield* FileSystem.FileSystem;
            const measured = yield* report(options);
            const summary = markdown(measured);
            yield* Effect.forEach(
                Array.getSomes([Option.map(options.out, (path) => ({ path, content: Formatter.formatJson(measured, { space: 4 }) })), Option.map(options.markdown, (path) => ({ path, content: summary }))]),
                ({ path, content }) => Effect.andThen(fs.makeDirectory(dirname(path), { recursive: true }), fs.writeFileString(path, `${content}\n`)),
                { discard: true },
            );
            yield* Console.log(summary);
            const failed = measured.comparisons.filter(({ status }) => status === 'fail');
            yield* Effect.when(new Cause.UnknownError(failed, `Nx benchmark regression gate failed: ${failed.map(({ metric, current, unit }) => `${metric}=${current}${unit}`).join(', ')}`), Effect.succeed(options.gate && Array.isReadonlyArrayNonEmpty(failed)));
        }),
    ).pipe(Command.withDescription('Measures Nx graph creation, affected calculation, cache invalidation accuracy, and batched executor throughput'), Command.run({ version: '0.1.0' }), Effect.provide(layer), runMain());
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Benchmark };
