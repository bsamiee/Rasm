import type { PostTasksExecution, TaskResult } from '@nx/devkit';
import { isCacheableTask, nxVersion } from '@nx/devkit/internal';
import { ATTR_PROCESS_COMMAND_ARGS, ATTR_PROCESS_WORKING_DIRECTORY } from '@opentelemetry/semantic-conventions/incubating';
import { Operation } from '@rasm/metrics/operation';
import { TaskRecord } from '@rasm/nx/executors/remote/record';
import { OtlpTelemetry } from '@rasm/telemetry/otlp';
import { Array, Config, ConfigProvider, Context, Duration, Effect, Exit, FileSystem, Layer, Logger, Metric, Option, Order, Predicate, Record, Schema, String, Struct, type Tracer } from 'effect';
import { Otlp } from 'effect/observability';
import { getInvocationAncestorPids } from 'nx/src/tasks-runner/task-env';

// --- [VALUES] --------------------------------------------------------------------------

const executed = ['failure', 'stopped', 'miss', 'uncacheable'] as const;
const outcomes = [...executed, 'remote_hit', 'local_hit', 'local_kept', 'skipped'] as const;

const range = { min: '50 millis', max: '1 hour', precision: 0.35 } as const;
const tasks = Metric.counter('nx.tasks', { incremental: true, attributes: { unit: '{task}' } });
const taskDuration = Operation.duration('nx.task.duration', range);
const runDuration = Operation.duration('nx.run.duration', range);

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeRecord = Schema.encodeEffect(TaskRecord.Json);

const elapsed = (start: number, end: number) => Duration.millis(Math.max(0, end - start));
const nanos = (millis: number) => BigInt(Math.round(millis)) * 1_000_000n;
const classify = ({ status, code, task }: TaskResult) => ({
    ...task.target,
    ...Struct.pick(task, ['id', 'hash']),
    code,
    outcome: ({ success: isCacheableTask(task) ? 'miss' : 'uncacheable', failure: 'failure', stopped: 'stopped', skipped: 'skipped', 'local-cache': 'local_hit', 'local-cache-kept-existing': 'local_kept', 'remote-cache': 'remote_hit' } as const)[status],
    interval: task.continuous === true || task.startTime === undefined || task.endTime === undefined ? undefined : ([task.startTime, task.endTime] as const),
});

const severity = Order.mapInput(Order.Number, (outcome: (typeof outcomes)[number]) => outcomes.indexOf(outcome));
const order = Order.combineAll<ReturnType<typeof classify>>([Order.mapInput(severity, ({ outcome }) => outcome), Order.mapInput(Order.flip(Order.Number), ({ interval: [start, end] = [1, 0] }) => end - start), Order.mapInput(Order.String, ({ project }) => project), Order.mapInput(Order.String, ({ target }) => target)]);

const measure = Effect.fnUntraced(function* (rows: readonly ReturnType<typeof classify>[], verdict: string, { id, argv, workspaceRoot, startTime, endTime }: Parameters<PostTasksExecution>[1]) {
    const groups = Array.groupBy(rows, Struct.get('outcome'));
    const ran = executed.flatMap((outcome) => (groups[outcome] ?? []).flatMap(({ target, interval }) => (interval === undefined ? [] : [{ target, outcome, interval }])));
    yield* Effect.forEach(rows, ({ project, target, outcome }) => tasks.pipe(Metric.withAttributes({ 'nx.task.project': project, 'nx.task.target': target, 'nx.task.outcome': outcome }), Metric.update(1)), { discard: true });
    yield* Effect.forEach(
        Record.toEntries(Array.groupBy(ran, Struct.get('target'))),
        ([target, members]) => {
            const intervals = Array.sortWith(members.map(Struct.get('interval')), ([start]) => start, Order.Number);
            const { total } = Array.reduce(intervals, { until: 0, total: 0 }, (covered, [start, end]) => ({ until: Math.max(covered.until, end), total: covered.total + Math.max(0, end - Math.max(start, covered.until)) }));
            return taskDuration.pipe(Metric.withAttributes({ 'nx.task.target': target, 'nx.task.outcome': Array.min(Array.map(members, Struct.get('outcome')), severity) }), Metric.update(Duration.millis(total)));
        },
        { discard: true },
    );
    yield* runDuration.pipe(Metric.withAttributes({ 'nx.run.outcome': verdict }), Metric.update(elapsed(startTime, endTime)));
    const tracer = yield* Effect.tracer;
    const record = (name: string, [start, end]: readonly [number, number], failure: string | undefined, attributes: Record.ReadonlyRecord<string, unknown>, parent?: Tracer.Span) => {
        const span = tracer.span({ name, parent: Option.fromUndefinedOr(parent), annotations: Context.empty(), links: [], startTime: nanos(start), kind: 'internal', root: parent === undefined, sampled: true });
        Record.toEntries(attributes).forEach(([key, value]) => span.attribute(key, value));
        span.end(nanos(end), failure === undefined ? Exit.void : Exit.fail(failure));
        return span;
    };
    const targets = new Set(rows.map(Struct.get('target')));
    const command = argv.slice(2);
    const asked = Array.dedupe(command.flatMap((word) => word.split(/[,:=]/v)).filter((word) => targets.has(word)));
    const run = record(['nx', ...asked].join(' '), [startTime, endTime], verdict === 'failure' ? verdict : undefined, { 'nx.run.id': id, 'nx.run.outcome': verdict, [ATTR_PROCESS_COMMAND_ARGS]: command, [ATTR_PROCESS_WORKING_DIRECTORY]: workspaceRoot });
    yield* Effect.forEach(
        rows,
        ({ interval, ...row }) => {
            const failure = row.outcome === 'failure' ? `${row.id} failed` : undefined;
            const attributes = Record.filter({ 'nx.run.id': id, 'nx.task.project': row.project, 'nx.task.target': row.target, 'nx.task.configuration': row.configuration, 'nx.task.outcome': row.outcome, 'nx.task.hash': row.hash, 'nx.task.code': row.code }, Predicate.isNotUndefined);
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
    const { id, taskResults, startTime, endTime } = context;
    const [files, terminal] = yield* Effect.all([FileSystem.FileSystem, Logger.CurrentLoggers]);
    const written = (variable: string, write: (path: string) => Effect.Effect<void, Error>) => Config.option(Config.String(variable)).pipe(Effect.map(Option.filter(String.hasNonWhitespace)), Effect.flatMap(Option.match({ onNone: () => Effect.void, onSome: write })));
    const deliver = written(TaskRecord.variable, (path) =>
        encodeRecord(context).pipe(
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
                measure(rows, verdict, context).pipe(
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
    yield* Effect.all([getInvocationAncestorPids().length === 0 ? deliver : Effect.void, ...report], { concurrency: 'unbounded', discard: true });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { recordTasks };
