import type { TaskResult } from '@nx/devkit';
import { isCI, nxVersion } from '@nx/devkit/internal';
import { ATTR_DEPLOYMENT_ENVIRONMENT_NAME, DEPLOYMENT_ENVIRONMENT_NAME_VALUE_DEVELOPMENT } from '@opentelemetry/semantic-conventions';
import { hostResource } from '@rasm/metrics/host-resource.node';
import { Boundaries } from '@rasm/metrics/measurement/boundaries';
import { Instrument } from '@rasm/metrics/measurement/instrument';
import { Unit } from '@rasm/metrics/measurement/unit';
import { OtlpExport } from '@rasm/metrics/otlp';
import { Array, Config, Duration, Effect, FileSystem, Match, Number, Option, Order, Predicate, Record, Schema, String, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface ExecutionContext {
    readonly taskResults: Record.ReadonlyRecord<string, TaskResult>;
    readonly startTime: number;
    readonly endTime: number;
}

interface TaskTelemetryOptions {
    readonly maxProjects?: number | undefined;
    readonly maxTargets?: number | undefined;
    readonly autoOpenMaxRows?: number | undefined;
    readonly durationBoundaries?: Boundaries | undefined;
}

interface ClassifiedTask {
    readonly project: string;
    readonly target: string;
    readonly configuration: Option.Option<string>;
    readonly outcome: typeof TaskOutcome.Type;
    readonly duration: Option.Option<Duration.Duration>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_MAX_PROJECTS = 512;
const DEFAULT_MAX_TARGETS = 64;
const DEFAULT_AUTO_OPEN_MAX_ROWS = 10;
const BUILD_DURATION_BOUNDARIES = Boundaries.logarithmic({ min: 0.05, max: 3600, precision: 0.35 });
const OUTCOMES = {
    failure: { priority: 0, label: 'Failure' },
    miss: { priority: 1, label: 'Miss' },
    uncacheable: { priority: 2, label: 'Uncacheable' },
    stopped: { priority: 3, label: 'Stopped' },
    remote_hit: { priority: 4, label: 'Remote hit' },
    local_hit: { priority: 5, label: 'Local hit' },
    skipped: { priority: 6, label: 'Skipped' },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const TaskOutcome = Schema.Literals(Struct.keys(OUTCOMES));
const RunOutcome = Schema.Literals(['success', 'failure', 'stopped']);
const RunAttributes = Schema.Struct({ 'nx.run.outcome': RunOutcome });

// --- [OPERATIONS] ----------------------------------------------------------------------

const ClassifiedTaskOrder = Order.combineAll<ClassifiedTask>([
    Order.mapInput(Order.Number, ({ outcome }) => OUTCOMES[outcome].priority),
    Order.mapInput(Order.flip(Order.Number), ({ duration }) =>
        duration.pipe(
            Option.map(Duration.toMillis),
            Option.getOrElse(() => -1),
        ),
    ),
    Order.mapInput(Order.String, ({ project }) => project),
    Order.mapInput(Order.String, ({ target }) => target),
]);

const makeInstruments = ({ maxProjects = DEFAULT_MAX_PROJECTS, maxTargets = DEFAULT_MAX_TARGETS, durationBoundaries = BUILD_DURATION_BOUNDARIES }: TaskTelemetryOptions = {}) => {
    const TaskAttributes = Schema.Struct({
        'nx.task.project': Instrument.capped(Schema.NonEmptyString, { max: maxProjects }),
        'nx.task.target': Instrument.capped(Schema.NonEmptyString, { max: maxTargets }),
        'nx.task.outcome': TaskOutcome,
    });
    return {
        tasks: Instrument.counter({ name: 'nx.tasks', description: 'Completed Nx tasks by project, target, and cache outcome', unit: Unit.count('task'), attributes: TaskAttributes }),
        taskDuration: Instrument.histogram({ name: 'nx.task.duration', description: 'Duration of completed non-continuous Nx tasks in seconds', unit: 's', boundaries: durationBoundaries, attributes: TaskAttributes }),
        runDuration: Instrument.histogram({ name: 'nx.run.duration', description: 'Wall-clock duration of an Nx task run in seconds', unit: 's', boundaries: durationBoundaries, attributes: RunAttributes }),
    };
};

const defaultInstruments = makeInstruments();

const classifyRun = (results: Array.NonEmptyReadonlyArray<TaskResult>, startTime: number, endTime: number) => {
    const rows = Array.map(
        results,
        ({ status, task }): ClassifiedTask => ({
            project: task.target.project,
            target: task.target.target,
            configuration: Option.fromUndefinedOr(task.target.configuration),
            outcome: Match.value(status).pipe(
                Match.withReturnType<typeof TaskOutcome.Type>(),
                Match.literalsExhaustive({
                    'local-cache': () => 'local_hit',
                    'local-cache-kept-existing': () => 'local_hit',
                    'remote-cache': () => 'remote_hit',
                    success: () => (task.cache ? 'miss' : 'uncacheable'),
                    failure: () => 'failure',
                    skipped: () => 'skipped',
                    stopped: () => 'stopped',
                }),
            ),
            duration: task.continuous === true || task.startTime === undefined || task.endTime === undefined ? Option.none() : Option.some(Duration.millis(Number.max(0, task.endTime - task.startTime))),
        }),
    );
    const runOutcome: typeof RunOutcome.Type = (rows.some(({ outcome }) => outcome === 'failure') ? 'failure' : undefined) ?? (rows.some(({ outcome }) => outcome === 'stopped') ? 'stopped' : 'success');
    return { rows, runOutcome, runDuration: Duration.millis(Number.max(0, endTime - startTime)) };
};

const formatDuration = (duration: Duration.Duration): string => {
    const seconds = Duration.toSeconds(duration);
    const total = Math.round(seconds);
    const hours = Math.floor(total / 3600);
    const minutes = Math.floor((total % 3600) / 60);
    const secs = total % 60;
    const parts = [hours > 0 ? `${hours}h` : undefined, minutes > 0 ? `${minutes}m` : undefined, secs > 0 ? `${secs}s` : undefined].filter(Predicate.isNotUndefined).slice(0, 2).join(' ');
    const formatted = parts === '' ? '0s' : parts;
    return (seconds <= 0 ? '0s' : undefined) ?? (seconds < 1 ? `${Math.ceil(seconds * 10) / 10}s` : formatted);
};

const escapeCell = (text: string): string => text.replaceAll('|', '\\|').replaceAll('\n', ' ');

const formatSummary = (rows: readonly ClassifiedTask[], runOutcome: typeof RunOutcome.Type, runDuration: Duration.Duration, autoOpenMaxRows: number): string => {
    const grouped = Array.groupBy(rows, ({ outcome }) => outcome);
    const counts = Record.map(OUTCOMES, (_, outcome) => grouped[outcome]?.length ?? 0);
    const cacheable = counts.local_hit + counts.remote_hit + counts.miss;
    const hitRate = cacheable > 0 ? ` · ${Math.round(((counts.local_hit + counts.remote_hit) / cacheable) * 100)}% cache hit` : '';
    const headline = `### Nx · ${rows.length} ${rows.length === 1 ? 'task' : 'tasks'} · ${formatDuration(runDuration)}${hitRate}`;
    const breakdown = TaskOutcome.literals.flatMap((outcome) => (counts[outcome] > 0 ? [`${counts[outcome]} ${OUTCOMES[outcome].label.toLowerCase()}`] : [])).join(' · ');
    const open = rows.length <= autoOpenMaxRows || runOutcome === 'failure';
    const tableRows = Array.sort(rows, ClassifiedTaskOrder).map(({ project, target, configuration, outcome, duration }) => {
        const targetCell = Option.match(configuration, { onNone: () => target, onSome: (config) => `${target}:${config}` });
        const durationCell = Option.match(duration, { onNone: () => '—', onSome: formatDuration });
        return `| \`${escapeCell(project)}\` | \`${escapeCell(targetCell)}\` | ${OUTCOMES[outcome].label} | ${durationCell} |`;
    });
    return [headline, '', `<details${open ? ' open' : ''}>`, `<summary><b>Tasks</b> &nbsp; ${breakdown}</summary>`, '', '| Project | Target | Outcome | Duration |', '|:--|:--|:--|--:|', ...tableRows, '', '</details>', ''].join('\n');
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const TaskTelemetry = {
    renderSummary: (context: ExecutionContext, options?: Pick<TaskTelemetryOptions, 'autoOpenMaxRows'>): string =>
        Array.match(Record.values(context.taskResults), {
            onEmpty: () => '',
            onNonEmpty: (results) => {
                const { rows, runOutcome, runDuration } = classifyRun(results, context.startTime, context.endTime);
                return formatSummary(rows, runOutcome, runDuration, options?.autoOpenMaxRows ?? DEFAULT_AUTO_OPEN_MAX_ROWS);
            },
        }),
    record: (context: ExecutionContext, options?: TaskTelemetryOptions) =>
        Array.match(Record.values(context.taskResults), {
            onEmpty: () => Effect.void,
            onNonEmpty: (results) => {
                const { rows, runOutcome, runDuration } = classifyRun(results, context.startTime, context.endTime);
                const instruments = options?.maxProjects !== undefined || options?.maxTargets !== undefined || options?.durationBoundaries !== undefined ? makeInstruments(options) : defaultInstruments;
                const metrics = Effect.gen(function* () {
                    yield* Effect.forEach(
                        rows,
                        ({ project, target, outcome, duration }) => {
                            const attributes = { 'nx.task.project': project, 'nx.task.target': target, 'nx.task.outcome': outcome };
                            return Effect.all(
                                [
                                    instruments.tasks.add(1, attributes),
                                    ...duration.pipe(
                                        Option.map((elapsed) => instruments.taskDuration.record(elapsed, attributes)),
                                        Option.toArray,
                                    ),
                                ],
                                { discard: true },
                            );
                        },
                        { discard: true },
                    );
                    yield* instruments.runDuration.record(runDuration, { 'nx.run.outcome': runOutcome });
                }).pipe(
                    Effect.provide(
                        OtlpExport.layer({
                            lifetime: 'ephemeral',
                            defaults: { attributes: { ...hostResource(), [ATTR_DEPLOYMENT_ENVIRONMENT_NAME]: isCI() === false ? DEPLOYMENT_ENVIRONMENT_NAME_VALUE_DEVELOPMENT : 'ci' } },
                            resource: { serviceName: 'nx', serviceVersion: typeof nxVersion === 'string' ? nxVersion : undefined },
                        }),
                        { local: true },
                    ),
                    Effect.catchCause((cause) => Effect.logWarning('Nx task metrics export failed', cause)),
                );
                const summary = Config.option(Config.String('GITHUB_STEP_SUMMARY')).pipe(
                    Effect.map(Option.filter(String.hasNonWhitespace)),
                    Effect.flatMap(
                        Option.match({
                            onNone: () => Effect.void,
                            onSome: (path) => FileSystem.FileSystem.use((fs) => fs.writeFileString(path, formatSummary(rows, runOutcome, runDuration, options?.autoOpenMaxRows ?? DEFAULT_AUTO_OPEN_MAX_ROWS), { flag: 'a' })),
                        }),
                    ),
                    Effect.catchCause((cause) => Effect.logWarning('Nx step summary write failed', cause)),
                );
                return Effect.all([metrics, summary], { concurrency: 'unbounded', discard: true });
            },
        }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { TaskTelemetry };
