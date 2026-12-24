import { basename } from 'node:path';
import { hashArray, type PostTasksExecution, type TaskResult } from '@nx/devkit';
import { createTaskId, isCacheableTask, nxVersion } from '@nx/devkit/internal';
import { ATTR_PROCESS_COMMAND_ARGS, ATTR_PROCESS_WORKING_DIRECTORY } from '@opentelemetry/semantic-conventions/incubating';
import { Operation } from '@rasm/metrics/operation';
import { NxWorkspace } from '@rasm/nx/workspace';
import { OtlpTelemetry } from '@rasm/telemetry/otlp';
import { Array, Config, ConfigProvider, Context, Duration, Effect, Exit, FileSystem, Layer, Logger, Metric, Number, Option, Order, Predicate, Record, Schema, String, Struct, type Tracer } from 'effect';
import { Headers, HttpTraceContext } from 'effect/http';
import { Otlp } from 'effect/observability';
import { expandOutputs } from 'nx/src/native';
import { getInvocationAncestorPids } from 'nx/src/tasks-runner/task-env';
import { TaskRecord } from '#/record';

// --- [VALUES] --------------------------------------------------------------------------

const executed = ['failure', 'stopped', 'miss', 'uncacheable'] as const;
const outcomes = [...executed, 'remote_hit', 'local_hit', 'local_kept', 'skipped'] as const;
const executedOutcomes: ReadonlySet<(typeof outcomes)[number]> = new Set(executed);
const successfulStatuses: ReadonlySet<TaskResult['status']> = new Set(['success', 'local-cache', 'local-cache-kept-existing', 'remote-cache']);

const CLOCK_TICKS = 100;
const inputKinds = { packages: /^(?:npm|nuget):/v, environment: /^(?:env|runtime):/v, workspace: /^(?:file|json|workspace):/v };

const tasks = Metric.counter('nx.tasks', { incremental: true, attributes: { unit: '{task}' } });
const compilations = Metric.gauge('compiler.cache.requests', { attributes: { unit: '{request}' } });
const taskDuration = Operation.duration('nx.task.duration', []);
const runDuration = Operation.duration('nx.run.duration', []);

// --- [TYPES] ---------------------------------------------------------------------------

const Counts = Schema.Record(Schema.String, Schema.Finite);
const Languages = Schema.Struct({ counts: Counts });
const CompilerCache = Schema.fromJsonString(Schema.Struct({ stats: Schema.Struct({ cache_hits: Languages, cache_misses: Languages, cache_errors: Languages, not_cached: Counts }) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeAttempt = Schema.decodeEffect(TaskRecord.Attempt);
const encodeRecord = Schema.encodeEffect(TaskRecord.Json);

const elapsed = (start: number, end: number) => Duration.millis(Math.max(0, end - start));
const nanos = (millis: number) => BigInt(Math.round(millis)) * 1_000_000n;
const setting = (variable: string) => Config.option(Config.String(variable)).pipe(Effect.map(Option.filter(String.hasNonWhitespace)));

const occupied = (intervals: readonly (readonly [number, number])[]) =>
    Array.reduce(
        Array.sortWith(intervals, ([start]) => start, Order.Number),
        { until: globalThis.Number.NEGATIVE_INFINITY, total: 0 },
        (covered, [start, end]) => {
            const finish = Math.max(start, end);
            return { until: Math.max(covered.until, finish), total: covered.total + Math.max(0, finish - Math.max(start, covered.until)) };
        },
    ).total;

const classify = ({ status, code, task }: TaskResult) => ({
    ...task.target,
    ...Struct.pick(task, ['id', 'hash']),
    code,
    inputs: Record.fromIterableWith(
        Map.groupBy(status === 'success' && isCacheableTask(task) ? Record.toEntries(task.hashDetails?.nodes ?? {}) : [], ([input]) => (input.startsWith(`${task.target.project}:`) ? 'project' : (Struct.keys(inputKinds).find((kind) => inputKinds[kind].test(input)) ?? 'dependencies'))),
        ([kind, parts]) => [`nx.task.input.${kind}`, hashArray(parts.flat())],
    ),
    outcome: ({ success: isCacheableTask(task) ? 'miss' : 'uncacheable', failure: 'failure', stopped: 'stopped', skipped: 'skipped', 'local-cache': 'local_hit', 'local-cache-kept-existing': 'local_kept', 'remote-cache': 'remote_hit' } as const)[status],
    interval: task.continuous === true || task.startTime === undefined || task.endTime === undefined ? undefined : ([task.startTime, task.endTime] as const),
});

const severity = Order.mapInput(Order.Number, (outcome: (typeof outcomes)[number]) => outcomes.indexOf(outcome));
const order = Order.combineAll<ReturnType<typeof classify>>([Order.mapInput(severity, ({ outcome }) => outcome), Order.mapInput(Order.flip(Order.Number), ({ interval: [start, end] = [1, 0] }) => end - start), Order.mapInput(Order.String, ({ project }) => project), Order.mapInput(Order.String, ({ target }) => target)]);

const cpuTime = FileSystem.FileSystem.use((files) => files.readFileString('/proc/self/stat')).pipe(
    Effect.map((stat) => ({ 'process.cpu.time': Number.sumAll(stat.slice(stat.lastIndexOf(')')).split(' ').slice(12, 16).map(globalThis.Number)) / CLOCK_TICKS })),
    Effect.orElseSucceed(Record.empty<string, number>),
);

const compilerCache = Config.String('RUSTC_WRAPPER').pipe(
    Effect.filterOrFail((wrapper) => basename(wrapper) === 'sccache'),
    Effect.flatMap((sccache) =>
        Effect.flatMap(
            Effect.promise(() => import('@rasm/process/child/run')),
            ({ run }) => run([sccache, '--show-stats', '--stats-format', 'json']),
        ),
    ),
    Effect.flatMap(({ stdout }) => Schema.decodeEffect(CompilerCache)(stdout)),
    Effect.flatMap(({ stats: { cache_hits, cache_misses, cache_errors, not_cached } }) =>
        Effect.forEach(
            Record.toEntries({ hit: cache_hits.counts, miss: cache_misses.counts, error: cache_errors.counts, uncacheable: not_cached }).flatMap(([outcome, counts]) => Record.toEntries(counts).map(([subject, count]) => ({ outcome, subject, count }))),
            ({ outcome, subject, count }) => compilations.pipe(Metric.withAttributes({ 'compiler.cache.outcome': outcome, 'compiler.cache.subject': subject }), Metric.update(count)),
            { discard: true },
        ),
    ),
    Effect.ignore,
);

const measure = Effect.fnUntraced(function* (
    rows: readonly ReturnType<typeof classify>[],
    verdict: string,
    { id, argv, workspaceRoot, startTime, endTime }: Parameters<PostTasksExecution>[1],
    attribution: { readonly attempt: TaskRecord['attempt']; readonly requestId: string; readonly parentTask: string | undefined; readonly traceParent: Tracer.ExternalSpan | undefined },
) {
    const { attempt, requestId, parentTask, traceParent } = attribution;
    const role = TaskRecord.role(attempt);
    const selected = new Set(attempt?.selected);
    const native = selected.size === 0 ? rows : rows.filter((row) => !selected.has(row.id));
    const executedIntervals = (list: readonly ReturnType<typeof classify>[]) => list.flatMap(({ outcome, target, interval }) => (executedOutcomes.has(outcome) && interval !== undefined ? [{ target, interval }] : []));
    const ran = executedIntervals(native);
    const allRan = native === rows ? ran : executedIntervals(rows);
    yield* Effect.forEach(native, ({ target, outcome }) => tasks.pipe(Metric.withAttributes({ 'nx.task.target': target, 'nx.task.outcome': outcome }), Metric.update(1)), { discard: true });
    yield* allRan.length === 0 ? Effect.void : compilerCache;
    yield* Effect.forEach(Record.toEntries(Array.groupBy(ran, Struct.get('target'))), ([target, members]) => taskDuration.pipe(Metric.withAttributes({ 'nx.task.target': target }), Metric.update(Duration.millis(occupied(members.map(Struct.get('interval')))))), { discard: true });
    const wall = elapsed(startTime, endTime);
    yield* runDuration.pipe(Metric.withAttributes({ 'nx.run.outcome': verdict, 'nx.run.role': role }), Metric.update(wall));
    const tracer = yield* Effect.tracer;
    const record = (name: string, [start, end]: readonly [number, number], failure: string | undefined, attributes: Record.ReadonlyRecord<string, unknown>, parent?: Tracer.AnySpan) => {
        const span = tracer.span({ name, parent: Option.fromUndefinedOr(parent), annotations: Context.empty(), links: [], startTime: nanos(start), kind: 'internal', root: parent === undefined, sampled: true });
        Record.toEntries(attributes).forEach(([key, value]) => span.attribute(key, value));
        span.end(nanos(Math.max(start, end)), failure === undefined ? Exit.void : Exit.fail(failure));
        return span;
    };
    const attemptAttributes =
        attempt === undefined
            ? {}
            : { 'nx.attempt.id': attempt.id, 'nx.source.id': attempt.source.working, 'nx.source.head': attempt.source.head, 'nx.source.index': attempt.source.staged, 'nx.source.base': attempt.source.base, 'nx.worker': attempt.worker, 'nx.worker.system': attempt.system, 'nx.origin': attempt.origin };
    const targets = new Set(rows.map(Struct.get('target')));
    const command = argv.slice(2);
    const asked = Array.dedupe(command.flatMap((word) => word.split(/[,:=]/v)).filter((word) => targets.has(word)));
    const allIntervals = allRan.map(Struct.get('interval'));
    const occupiedDuration = Duration.millis(occupied(allIntervals));
    const cumulativeTaskDuration = Duration.millis(Number.sumAll(allIntervals.map(([start, end]) => Math.max(0, end - start))));
    const run = record(
        ['nx', ...asked].join(' '),
        [startTime, endTime],
        verdict === 'failure' ? verdict : undefined,
        {
            ...(yield* cpuTime),
            ...attemptAttributes,
            ...(parentTask !== undefined && { 'nx.task.parent': parentTask }),
            'nx.request.id': requestId,
            'nx.run.id': id,
            'nx.run.outcome': verdict,
            'nx.run.role': role,
            'nx.run.wall.duration': Duration.toSeconds(wall),
            'nx.run.occupied.duration': Duration.toSeconds(occupiedDuration),
            'nx.run.task.duration': Duration.toSeconds(cumulativeTaskDuration),
            [ATTR_PROCESS_COMMAND_ARGS]: command,
            [ATTR_PROCESS_WORKING_DIRECTORY]: workspaceRoot,
        },
        traceParent,
    );
    yield* Effect.forEach(
        rows,
        ({ interval, ...row }) => {
            const failure = row.outcome === 'failure' ? `${row.id} failed` : undefined;
            const attributes = {
                ...attemptAttributes,
                ...(selected.has(row.id) && { 'nx.task.forwarded': true }),
                ...Record.filter(
                    { ...row.inputs, 'nx.request.id': requestId, 'nx.run.id': id, 'nx.run.role': role, 'nx.task.project': row.project, 'nx.task.target': row.target, 'nx.task.configuration': row.configuration, 'nx.task.outcome': row.outcome, 'nx.task.hash': row.hash, 'nx.task.code': row.code },
                    Predicate.isNotUndefined,
                ),
            };
            const span = interval === undefined ? run : record(row.target, interval, failure, attributes, run);
            return failure === undefined ? Effect.void : Effect.logError(failure).pipe(Effect.annotateLogs(attributes), Effect.withParentSpan(span));
        },
        { discard: true },
    );
});

const exporter = Otlp.layerFromConfig({ resource: { serviceName: 'nx', serviceVersion: typeof nxVersion === 'string' ? nxVersion : undefined } }).pipe(
    Layer.provide(OtlpTelemetry.environment),
    Layer.provide(ConfigProvider.layerAdd(ConfigProvider.fromEnvRecord({ OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE: 'delta', OTEL_EXPORTER_OTLP_TIMEOUT: '500' }), { asPrimary: true })),
);

const formatDuration = (duration: Duration.Duration) => (Duration.toSeconds(duration) < 1 ? `${Duration.toSeconds(duration)}s` : Duration.format(duration));
const cell = (text: string) => `\`${text.replaceAll('|', globalThis.String.raw`\|`).replaceAll(/[\n\r]/gv, ' ')}\``;

const recordTasks = Effect.fnUntraced(function* (context: Parameters<PostTasksExecution>[1]) {
    const { id, taskResults, startTime, endTime, workspaceRoot } = context;
    const [files, terminal] = yield* Effect.all([FileSystem.FileSystem, Logger.CurrentLoggers]);
    const nested = getInvocationAncestorPids().length > 0;
    const written = (variable: string, write: (path: string) => Effect.Effect<void, Error>) => setting(variable).pipe(Effect.flatMap(Option.match({ onNone: () => Effect.void, onSome: write })));
    const { attempt, inheritedRequest, parentTask, traceParent } = yield* Effect.all({
        attempt: setting(TaskRecord.request).pipe(Effect.flatMap(Option.match({ onNone: () => Effect.undefined, onSome: decodeAttempt }))),
        inheritedRequest: nested ? setting(NxWorkspace.invocation).pipe(Effect.map(Option.getOrUndefined)) : Effect.undefined,
        parentTask: nested
            ? Effect.all({ project: setting('NX_TASK_TARGET_PROJECT'), target: setting('NX_TASK_TARGET_TARGET'), configuration: setting('NX_TASK_TARGET_CONFIGURATION') }).pipe(
                  Effect.map(({ project, target, configuration }) =>
                      Option.all([project, target]).pipe(
                          Option.map(([p, t]) => createTaskId(p, t, Option.getOrUndefined(configuration))),
                          Option.getOrUndefined,
                      ),
                  ),
              )
            : Effect.undefined,
        traceParent: setting('TRACEPARENT').pipe(Effect.map(Option.flatMap((header) => HttpTraceContext.fromHeaders(Headers.fromInput({ traceparent: header })))), Effect.map(Option.getOrUndefined)),
    });
    const requestId = attempt?.request ?? inheritedRequest ?? id;
    const deliver = written(TaskRecord.variable, (path) =>
        encodeRecord({ ...context, version: 1, attempt, taskResults: Record.map(taskResults, (entry) => ({ ...entry, task: { ...entry.task, outputs: successfulStatuses.has(entry.status) && entry.task.outputs.length > 0 ? expandOutputs(workspaceRoot, entry.task.outputs) : [] } })) }).pipe(
            Effect.flatMap((record) => files.writeFileString(`${path}.${id}`, record)),
            Effect.andThen(files.rename(`${path}.${id}`, path)),
        ),
    );
    const report = Array.match(Record.values(taskResults).map(classify), {
        onEmpty: Array.empty,
        onNonEmpty: (rows) => {
            const reached = Array.min(Array.map(rows, Struct.get('outcome')), severity);
            const verdict = reached === 'failure' || reached === 'stopped' ? reached : 'success';
            return [
                measure(rows, verdict, context, { attempt, requestId, parentTask, traceParent }).pipe(
                    Effect.updateService(Logger.CurrentLoggers, (all) => all.difference(terminal)),
                    Effect.provide(exporter, { local: true }),
                    Effect.provideService(Metric.MetricRegistry, new Map()),
                    Effect.catchCause((cause) => Effect.logWarning('Nx task telemetry export failed', cause)),
                ),
                written('GITHUB_STEP_SUMMARY', (path) => {
                    const groups = Array.groupBy(rows, Struct.get('outcome'));
                    const count = (...keys: readonly (typeof outcomes)[number][]) => keys.reduce((total, key) => total + (groups[key]?.length ?? 0), 0);
                    const hits = count('remote_hit', 'local_hit', 'local_kept');
                    const cacheable = hits + count('miss');
                    const label = (outcome: string) => outcome.replaceAll('_', ' ');
                    return files.writeFileString(
                        path,
                        [
                            `### Nx · ${rows.length} ${rows.length === 1 ? 'task' : 'tasks'} · ${formatDuration(elapsed(startTime, endTime))}${cacheable === 0 ? '' : ` · ${Math.round((100 * hits) / cacheable)}% cache hit`}`,
                            '',
                            `<details${rows.length <= 10 || verdict === 'failure' ? ' open' : ''}>`,
                            `<summary><b>Tasks</b> &nbsp; ${outcomes.flatMap((outcome) => (count(outcome) === 0 ? [] : [`${count(outcome)} ${label(outcome)}`])).join(' · ')}</summary>`,
                            '',
                            '| Project | Target | Outcome | Duration |',
                            '|:--|:--|:--|--:|',
                            ...Array.sort(rows, order).map(
                                ({ project, target, configuration, outcome, interval }) => `| ${cell(project)} | ${cell(configuration === undefined ? target : `${target}:${configuration}`)} | ${String.capitalize(label(outcome))} | ${interval === undefined ? '—' : formatDuration(elapsed(...interval))} |`,
                            ),
                            '',
                            '</details>',
                            '',
                        ].join('\n'),
                        { flag: 'a' },
                    );
                }).pipe(Effect.catchCause((cause) => Effect.logWarning('Nx step summary write failed', cause))),
            ];
        },
    });
    yield* Effect.all([nested ? Effect.void : deliver, ...report], { concurrency: 'unbounded', discard: true });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { recordTasks };
