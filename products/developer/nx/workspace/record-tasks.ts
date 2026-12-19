import type { PostTasksExecution, TaskResult } from '@nx/devkit';
import { isCacheableTask, nxVersion } from '@nx/devkit/internal';
import { Operation } from '@rasm/metrics/operation';
import { Array, Config, ConfigProvider, Duration, Effect, FileSystem, Layer, Match, Metric, Option, Order, Record, String } from 'effect';
import { OtlpMetrics, OtlpSerialization } from 'effect/observability';

// --- [MODELS] --------------------------------------------------------------------------

const outcomes = ['failure', 'miss', 'uncacheable', 'stopped', 'remote_hit', 'local_hit', 'skipped'] as const;
const elapsed = (start: number, end: number) => Duration.millis(Math.max(0, end - start));
const classify = ({ status, task }: TaskResult) => ({
    ...task.target,
    outcome: Match.value(status).pipe(
        Match.withReturnType<(typeof outcomes)[number]>(),
        Match.literalsExhaustive({ 'local-cache': () => 'local_hit', 'local-cache-kept-existing': () => 'local_hit', 'remote-cache': () => 'remote_hit', success: () => (isCacheableTask(task) ? 'miss' : 'uncacheable'), failure: (value) => value, skipped: (value) => value, stopped: (value) => value }),
    ),
    duration: task.continuous === true || task.startTime === undefined || task.endTime === undefined ? undefined : elapsed(task.startTime, task.endTime),
});

const order = Order.combineAll<ReturnType<typeof classify>>([Order.mapInput(Order.flip(Order.Number), ({ duration }) => (duration === undefined ? -1 : Duration.toMillis(duration))), Order.mapInput(Order.String, ({ project }) => project), Order.mapInput(Order.String, ({ target }) => target)]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const range = { min: '50 millis', max: '1 hour', precision: 0.35 } as const;
const runDuration = Operation.duration('nx.run.duration', range);
const task = Operation.make({ duration: Operation.duration('nx.task.duration', range), count: Metric.counter('nx.tasks', { incremental: true, attributes: { unit: '{task}' } }) });
const exportMetrics = OtlpMetrics.layerFromConfig({ resource: { serviceName: 'nx', serviceVersion: typeof nxVersion === 'string' ? nxVersion : undefined } }).pipe(
    Layer.provide([OtlpSerialization.layerProtobuf, ConfigProvider.layerAdd(ConfigProvider.fromEnvRecord({ OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE: 'delta' }), { asPrimary: true })]),
    Layer.build,
    Effect.scoped,
);

const formatDuration = (duration: Duration.Duration) => (Duration.toSeconds(duration) < 1 ? `${Duration.toSeconds(duration)}s` : Duration.format(duration));
const cell = (text: string) => `\`${text.replaceAll('|', globalThis.String.raw`\|`).replaceAll(/[\n\r]/gv, ' ')}\``;

// --- [COMPOSITION] ---------------------------------------------------------------------

const recordTasks = ({ taskResults, startTime, endTime }: Parameters<PostTasksExecution>[1]) =>
    Array.match(Record.values(taskResults).map(classify), {
        onEmpty: () => Effect.void,
        onNonEmpty: (rows) => {
            const wallTime = elapsed(startTime, endTime);
            const groups = Array.groupBy(rows, (row) => row.outcome);
            const runOutcome = groups['failure']?.[0].outcome ?? groups['stopped']?.[0].outcome ?? 'success';
            const metrics = Effect.forEach(rows, ({ duration, project, target, outcome }) => task.record(duration, { 'nx.task.project': project, 'nx.task.target': target, 'nx.task.outcome': outcome }), { discard: true }).pipe(
                Effect.andThen(runDuration.pipe(Metric.withAttributes({ 'nx.run.outcome': runOutcome }), Metric.update(wallTime))),
                Effect.andThen(exportMetrics),
                Effect.provideService(Metric.MetricRegistry, new Map()),
                Effect.catchCause((cause) => Effect.logWarning('Nx task metrics export failed', cause)),
            );
            const append = Effect.fnUntraced(function* (path: string) {
                const files = yield* FileSystem.FileSystem;
                const hits = (groups['local_hit']?.length ?? 0) + (groups['remote_hit']?.length ?? 0);
                const cacheable = hits + (groups['miss']?.length ?? 0);
                const rate = cacheable === 0 ? '' : ` · ${Math.round((100 * hits) / cacheable)}% cache hit`;
                const headline = `### Nx · ${rows.length} ${rows.length === 1 ? 'task' : 'tasks'} · ${formatDuration(wallTime)}${rate}`;
                const sections = outcomes.flatMap((key) => Array.fromNullishOr(groups[key]).map((entries) => ({ label: key.replaceAll('_', ' '), entries })));
                const breakdown = sections.map(({ label, entries }) => `${entries.length} ${label}`).join(' · ');
                const table = sections.flatMap(({ label, entries }) =>
                    Array.sort(entries, order).map(({ project, target, configuration, duration }) => `| ${cell(project)} | ${cell(configuration === undefined ? target : `${target}:${configuration}`)} | ${String.capitalize(label)} | ${duration === undefined ? '—' : formatDuration(duration)} |`),
                );
                const markdown = [headline, '', `<details${rows.length <= 10 || runOutcome === 'failure' ? ' open' : ''}>`, `<summary><b>Tasks</b> &nbsp; ${breakdown}</summary>`, '', '| Project | Target | Outcome | Duration |', '|:--|:--|:--|--:|', ...table, '', '</details>', ''].join('\n');
                yield* files.writeFileString(path, markdown, { flag: 'a' });
            });
            const write = Config.option(Config.String('GITHUB_STEP_SUMMARY')).pipe(
                Effect.map(Option.filter(String.hasNonWhitespace)),
                Effect.flatMap(Option.match({ onNone: () => Effect.void, onSome: append })),
                Effect.catchCause((cause) => Effect.logWarning('Nx step summary write failed', cause)),
            );
            return Effect.all([metrics, write], { concurrency: 'unbounded', discard: true });
        },
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { recordTasks };
