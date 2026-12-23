import process from 'node:process';
import type { PostTasksExecution } from '@nx/devkit';
import { nxVersion } from '@nx/devkit/internal';
import { ATTR_PROCESS_COMMAND_LINE } from '@opentelemetry/semantic-conventions/incubating';
import { Operation } from '@rasm/metrics/operation';
import { TaskRecord } from '@rasm/nx/executors/remote/record';
import { ExitError } from '@rasm/process/errors';
import { OtlpTelemetry } from '@rasm/telemetry/otlp';
import { Array, Cause, Config, ConfigProvider, Context, Duration, Effect, Exit, FileSystem, Layer, Logger, Match, Metric, Option, Order, Predicate, Record, Scope, String, Struct, Tracer } from 'effect';
import { Headers, HttpTraceContext } from 'effect/http';
import { OtlpLogger, OtlpMetrics, OtlpTracer } from 'effect/observability';

// --- [VALUES] --------------------------------------------------------------------------

const outcomes = ['failure', 'stopped', 'miss', 'uncacheable', 'remote_hit', 'local_hit', 'local_kept', 'skipped'] as const;

const range = { min: '50 millis', max: '1 hour', precision: 0.35 } as const;
const runDuration = Operation.duration('nx.run.duration', range);
const taskOperation = Operation.make({ duration: Operation.duration('nx.task.duration', range), count: Metric.counter('nx.tasks', { incremental: true, attributes: { unit: '{task}' } }) }, { counted: ['nx.task.project'] });

const producer = { resource: { serviceName: 'nx', serviceVersion: typeof nxVersion === 'string' ? nxVersion : undefined } };

const runs = new Map<string, Effect.Success<ReturnType<typeof start>>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const elapsed = (start: number, end: number) => Duration.millis(Math.max(0, end - start));
const worst = Array.min(Order.mapInput(Order.Number, (outcome: (typeof outcomes)[number]) => outcomes.indexOf(outcome)));

const classify = (record: TaskRecord) => {
    const batchOf = new Map(record.batches.flatMap((batch) => batch.tasks.map((task) => [task, batch] as const)));
    return Record.toEntries(record.tasks).map(([id, task]) => {
        const batch = batchOf.get(id);
        const { startTime = batch?.startTime, endTime = batch?.endTime } = task;
        const outcome = ({ success: task.cacheable ? 'miss' : 'uncacheable', failure: 'failure', stopped: 'stopped', skipped: 'skipped', 'local-cache': 'local_hit', 'local-cache-kept-existing': 'local_kept', 'remote-cache': 'remote_hit' } as const)[task.status];
        return { ...task, id, batch, startTime, endTime, outcome, duration: task.continuous || startTime === undefined || endTime === undefined ? undefined : elapsed(startTime, endTime) };
    });
};

const order = Order.combineAll<ReturnType<typeof classify>[number]>([Order.mapInput(Order.flip(Order.Number), ({ duration }) => (duration === undefined ? -1 : Duration.toMillis(duration))), Order.mapInput(Order.String, ({ project }) => project), Order.mapInput(Order.String, ({ target }) => target)]);

// --- [TELEMETRY]

const nanos = (millis: number) => BigInt(Math.round(millis)) * 1_000_000n;
const end = (span: Tracer.Span, millis: number, cause: Cause.Cause<unknown> | undefined) => span.end(nanos(millis), cause === undefined ? Exit.void : Exit.failCause(cause));
const settled = (outcome: string, subject: string) =>
    Match.value(outcome).pipe(
        Match.withReturnType<Cause.Cause<unknown> | undefined>(),
        Match.when('failure', () => Cause.fail(new Cause.UnknownError(undefined, `${subject} failed`))),
        Match.when('stopped', () => Cause.interrupt()),
        Match.orElse(() => undefined),
    );

const identity = ({ invocation, attempt }: TaskRecord) => ({
    'nx.run.id': invocation,
    ...(attempt !== undefined && {
        'nx.request.id': attempt.request,
        'nx.attempt.id': attempt.id,
        'nx.source.head': attempt.source.head,
        'nx.source.working': attempt.source.working,
        'nx.execution.worker': attempt.execution.worker,
        'nx.execution.system': attempt.execution.system,
        'nx.execution.toolchain': attempt.execution.toolchain,
    }),
});

const annotate = (span: Tracer.Span, attributes: Record.ReadonlyRecord<string, unknown>) => {
    const known = Record.filter(attributes, Predicate.isNotUndefined);
    return Effect.logInfo(span.name).pipe(Effect.annotateLogs(known), Effect.withParentSpan(span), Effect.andThen(Effect.sync(() => Record.toEntries(known).forEach(([key, value]) => span.attribute(key, value)))));
};

const emit = Effect.fnUntraced(function* (name: string, parent: Tracer.AnySpan, { startTime, endTime, cause, attributes }: { readonly startTime: number; readonly endTime: number; readonly cause: Cause.Cause<unknown> | undefined; readonly attributes: Record.ReadonlyRecord<string, unknown> }) {
    const tracer = yield* Tracer.Tracer;
    const span = tracer.span({ name, parent: Option.some(parent), annotations: Context.empty(), links: [], startTime: nanos(startTime), kind: 'internal', root: false, sampled: parent.sampled });
    yield* annotate(span, attributes);
    end(span, endTime, cause);
    return span;
});

const observe = Effect.fnUntraced(
    function* (record: TaskRecord, rows: ReturnType<typeof classify>, outcome: string, run: Tracer.Span) {
        const duration = elapsed(record.startTime, record.endTime);
        yield* Effect.forEach(rows, (row) => taskOperation.record(row.batch === undefined ? row.duration : undefined, { 'nx.task.project': row.project, 'nx.task.target': row.target, 'nx.task.outcome': row.outcome }), { discard: true });
        yield* runDuration.pipe(Metric.withAttributes({ 'nx.run.outcome': outcome }), Metric.update(duration));

        const grouped = Array.groupBy(
            rows.flatMap((row) => Array.fromNullishOr(row.batch).map((batch) => ({ ...row, batch }))),
            ({ batch }) => batch.id,
        );
        const batches = yield* Effect.all(
            Record.map(
                grouped,
                Effect.fnUntraced(function* (members, id) {
                    const { batch } = Array.headNonEmpty(members);
                    const { startTime, endTime = members.reduce((latest, member) => Math.max(latest, member.endTime ?? latest), startTime) } = batch;
                    const reached = worst(Array.map(members, Struct.get('outcome')));
                    const labels = {
                        'nx.task.target': Array.dedupe(members.map(Struct.get('target')))
                            .toSorted(Order.String)
                            .join(','),
                        'nx.task.outcome': reached,
                    };
                    const lasted = elapsed(startTime, endTime);
                    yield* taskOperation.duration.pipe(Metric.withAttributes(labels), Metric.update(lasted));
                    return yield* emit('nx.batch', run, { startTime, endTime, cause: settled(reached, id), attributes: { ...labels, 'nx.batch.id': id, 'nx.batch.tasks': members.length, 'nx.batch.duration': Duration.toSeconds(lasted) } });
                }),
            ),
        );
        const spans = Record.fromEntries(
            yield* Effect.forEach(rows, (row) => {
                const { id, startTime = record.endTime, endTime = record.endTime } = row;
                const parent = row.batch && batches[row.batch.id];
                const attributes = {
                    'nx.task.id': id,
                    'nx.task.project': row.project,
                    'nx.task.target': row.target,
                    'nx.task.configuration': row.configuration,
                    'nx.task.hash': row.hash,
                    'nx.task.status': row.status,
                    'nx.task.outcome': row.outcome,
                    'nx.task.code': row.code,
                    'nx.task.duration': row.duration && Duration.toSeconds(row.duration),
                    'nx.batch.id': row.batch?.id,
                };
                return Effect.map(emit('nx.task', parent ?? run, { startTime, endTime, cause: settled(row.outcome, id), attributes }), (span) => [id, parent ?? span] as const);
            }),
        );
        yield* Effect.forEach(
            record.processes,
            ({ task, command, startTime, endTime, exit }) =>
                emit('nx.process', spans[task] ?? run, {
                    startTime,
                    endTime,
                    cause: Match.value(exit).pipe(
                        Match.withReturnType<Cause.Cause<unknown> | undefined>(),
                        Match.when(undefined, () => Cause.interrupt()),
                        Match.when({ _tag: 'Exited', code: 0 }, () => undefined),
                        Match.orElse((reason) => Cause.fail(ExitError.of({ subject: command, reason, stdout: '', stderr: '' }))),
                    ),
                    attributes: { 'nx.task.id': task, [ATTR_PROCESS_COMMAND_LINE]: command, ...(exit !== undefined && ExitError.attributes(exit)) },
                }),
            { discard: true },
        );
        const missing = TaskRecord.missing(record);
        yield* annotate(run, { ...identity(record), 'nx.run.outcome': outcome, 'nx.run.tasks': rows.length, 'nx.run.missing': missing.length === 0 ? undefined : missing, 'nx.run.duration': Duration.toSeconds(duration) });
        end(run, record.endTime, settled(outcome, record.invocation));
    },
    (observed, record) => Effect.annotateLogs(observed, identity(record)),
);

// --- [SUMMARY]

const formatDuration = (duration: Duration.Duration) => (Duration.toSeconds(duration) < 1 ? `${Duration.toSeconds(duration)}s` : Duration.format(duration));
const cell = (text: string) => `\`${text.replaceAll('|', globalThis.String.raw`\|`).replaceAll(/[\n\r]/gv, ' ')}\``;

// --- [COMPOSITION] ---------------------------------------------------------------------

const exporting = Layer.mergeAll(
    OtlpTelemetry.serialization,
    ConfigProvider.layerAdd(ConfigProvider.fromEnvRecord({ OTEL_LOGS_EXPORTER: 'otlp', OTEL_TRACES_EXPORTER: 'otlp' })).pipe(Layer.provide(ConfigProvider.layerAdd(ConfigProvider.fromEnvRecord({ OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE: 'delta' }), { asPrimary: true }))),
);

const start = Effect.fnUntraced(function* (invocation: string) {
    const scope = yield* Scope.make('parallel');
    const run = yield* TaskRecord.open(invocation).pipe(Scope.provide(scope));
    const tracing = yield* OtlpTracer.layerFromConfig(producer).pipe(
        Layer.provide(exporting),
        Layer.buildWithScope(scope),
        Effect.catchCause((cause) => Effect.as(Effect.logWarning('Nx trace export failed', cause), Context.empty())),
    );
    const caller = yield* Config.option(Config.String('TRACEPARENT')).pipe(Effect.map(Option.flatMap((traceparent) => HttpTraceContext.w3c(Headers.fromInput({ traceparent })))));
    const span = yield* Effect.makeSpan('nx.run', { parent: Option.getOrUndefined(caller) }).pipe(Effect.provideContext(tracing));
    const { traceparent } = HttpTraceContext.toHeaders(span);
    yield* Effect.sync(() => Object.assign(process.env, run.env, Context.get(tracing, Tracer.Tracer) !== Tracer.nativeTracer && { TRACEPARENT: traceparent }));
    const opened = { scope, run, tracing, span };
    runs.set(invocation, opened);
    return opened;
});

const finish = Effect.fnUntraced(function* (context: Parameters<PostTasksExecution>[1]) {
    const { scope, run, tracing, span } = runs.get(context.id) ?? (yield* start(context.id));
    runs.delete(context.id);
    yield* Effect.addFinalizer((exit) => Scope.close(scope, exit));
    const record = yield* TaskRecord.collect(run, context);
    const rows = classify(record);
    const loggers = yield* Logger.CurrentLoggers;
    const projections = Array.match(rows, {
        onEmpty: () => Effect.void,
        onNonEmpty: (settledRows) => {
            const reached = worst(Array.map(settledRows, Struct.get('outcome')));
            const telemetry = Layer.mergeAll(OtlpLogger.layerFromConfig(producer), OtlpMetrics.layerFromConfig(producer)).pipe(
                Layer.provide(exporting),
                Layer.buildWithScope(scope),
                Effect.flatMap((exporters) =>
                    observe(record, rows, reached === 'failure' || reached === 'stopped' ? reached : 'success', span).pipe(
                        Effect.updateService(Logger.CurrentLoggers, (all) => all.difference(loggers)),
                        Effect.provideContext(exporters),
                    ),
                ),
                Effect.provideContext(tracing),
                Effect.provideService(Metric.MetricRegistry, new Map()),
                Effect.catchCause((cause) => Effect.logWarning('Nx task telemetry export failed', cause)),
            );
            const append = Effect.fnUntraced(function* (path: string) {
                const sections = outcomes.flatMap((key) => {
                    const entries = rows.filter(({ outcome }) => outcome === key);
                    return entries.length === 0 ? [] : [{ key, label: key.replaceAll('_', ' '), entries }];
                });
                const count = (...keys: readonly (typeof outcomes)[number][]) => sections.reduce((total, { key, entries }) => total + (keys.includes(key) ? entries.length : 0), 0);
                const hits = count('remote_hit', 'local_hit', 'local_kept');
                const reusable = hits + count('miss');
                const missing = TaskRecord.missing(record).length;
                const headline = `### Nx · ${rows.length} ${rows.length === 1 ? 'task' : 'tasks'} · ${formatDuration(elapsed(record.startTime, record.endTime))}${reusable === 0 ? '' : ` · ${Math.round((100 * hits) / reusable)}% cache hit`}`;
                const breakdown = [...sections.map(({ label, entries }) => `${entries.length} ${label}`), ...(missing === 0 ? [] : [`${missing} missing`])].join(' · ');
                const table = sections.flatMap(({ label, entries }) =>
                    Array.sort(entries, order).map(({ project, target, configuration, duration }) => `| ${cell(project)} | ${cell(configuration === undefined ? target : `${target}:${configuration}`)} | ${String.capitalize(label)} | ${duration === undefined ? '—' : formatDuration(duration)} |`),
                );
                const markdown = [headline, '', `<details${rows.length <= 10 || missing + count('failure') > 0 ? ' open' : ''}>`, `<summary><b>Tasks</b> &nbsp; ${breakdown}</summary>`, '', '| Project | Target | Outcome | Duration |', '|:--|:--|:--|--:|', ...table, '', '</details>', ''].join('\n');
                yield* FileSystem.FileSystem.use((files) => files.writeFileString(path, markdown, { flag: 'a' }));
            });
            const summary = Config.option(Config.String('GITHUB_STEP_SUMMARY')).pipe(
                Effect.map(Option.filter(String.hasNonWhitespace)),
                Effect.flatMap(Option.match({ onNone: () => Effect.void, onSome: append })),
                Effect.catchCause((cause) => Effect.logWarning('Nx step summary write failed', cause)),
            );
            return Effect.all([telemetry, summary], { concurrency: 'unbounded', discard: true });
        },
    });
    yield* Effect.ensuring(record.attempt === undefined ? Effect.void : TaskRecord.publish(run, record, context.taskResults), projections);
});

const recordTasks = { start, finish };

// --- [EXPORTS] -------------------------------------------------------------------------

export { recordTasks };
