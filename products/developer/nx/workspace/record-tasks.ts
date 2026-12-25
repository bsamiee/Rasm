import { basename } from 'node:path';
import { parseArgs } from 'node:util';
import { detectPackageManager, getPackageManagerCommand, hashArray, type PostTasksExecution, readCachedProjectGraph, type TaskResult } from '@nx/devkit';
import { isCacheableTask, nxVersion } from '@nx/devkit/internal';
import { ATTR_PROCESS_COMMAND_ARGS, ATTR_PROCESS_CREATION_TIME, ATTR_PROCESS_WORKING_DIRECTORY } from '@opentelemetry/semantic-conventions/incubating';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Operation } from '@rasm/telemetry/metrics/operation';
import { OtlpTelemetry } from '@rasm/telemetry/otlp';
import { Array, Config, ConfigProvider, Console, Context, Duration, Effect, Exit, FileSystem, Layer, Logger, Metric, Number, Option, Order, Predicate, Record, Result, Schema, Struct, type Tracer, flow } from 'effect';
import { Otlp } from 'effect/observability';
import { CommandLine } from 'effect/process';

// --- [VALUES] --------------------------------------------------------------------------

const executed = ['failure', 'stopped', 'miss', 'uncacheable'] as const;
const caches = { compiler: 'sccache', lint: 'clang-tidy-cache' } as const;
const CLOCK_TICKS = 100;
const SELECTING: ReadonlySet<string> = new Set(['affected', 'run-many']);
const inputKinds = { packages: /^(?:npm|nuget):/v, environment: /^(?:env|runtime):/v, workspace: /^(?:file|json|workspace):/v };

const tasks = Metric.counter('nx.tasks', { incremental: true, attributes: { unit: '{task}' } });
const compilations = Metric.gauge('compiler.cache.requests', { attributes: { unit: '{request}' } });
const levelRequests = Metric.gauge('compiler.cache.level.requests', { attributes: { unit: '{request}' } });
const taskDuration = Operation.duration('nx.task.duration', []);
const runDuration = Operation.duration('nx.run.duration', []);

// --- [TYPES] ---------------------------------------------------------------------------

const Counts = Schema.Record(Schema.String, Schema.Finite);
const Languages = Schema.Struct({ counts: Counts });
const CompilerCache = Schema.fromJsonString(
    Schema.Struct({
        stats: Schema.Struct({
            ...Struct.Record(['cache_hits', 'cache_misses', 'cache_errors'], Languages),
            ...Struct.Record(['cache_timeouts', 'cache_read_errors', 'cache_write_errors'], Schema.Finite),
            not_cached: Counts,
            multi_level: Schema.Struct({ name: Schema.String, ...Struct.Record(['hits', 'misses', 'writes'], Schema.Finite) }).pipe(Schema.Array, Schema.NullOr),
        }),
    }),
);
const LintCache = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Struct({ hit_count: Schema.optionalKey(Schema.Finite), miss_count: Schema.optionalKey(Schema.Finite) })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeForwarded = flow(Schema.decodeUnknownSync(Schema.Struct({ __overrides_unparsed__: NxWorkspace.listOf(Schema.String) })), Struct.get('__overrides_unparsed__'));

const nanos = (millis: number) => BigInt(Math.round(millis)) * 1_000_000n;

const classify = ({ status, task }: TaskResult) => ({
    ...task.target,
    ...Struct.pick(task, ['id', 'hash']),
    inputs: Record.fromIterableWith(
        Map.groupBy(status === 'success' && isCacheableTask(task) ? Record.toEntries(task.hashDetails?.nodes ?? {}) : [], ([input]) => (input.startsWith(`${task.target.project}:`) ? 'project' : (Struct.keys(inputKinds).find((kind) => inputKinds[kind].test(input)) ?? 'dependencies'))),
        ([kind, parts]) => [`nx.task.input.${kind}`, hashArray(parts.flat())],
    ),
    outcome: ({ success: isCacheableTask(task) ? 'miss' : 'uncacheable', failure: 'failure', stopped: 'stopped', skipped: 'skipped', 'local-cache': 'local_hit', 'local-cache-kept-existing': 'local_kept', 'remote-cache': 'remote_hit' } as const)[status],
    interval: task.continuous === true || task.startTime === undefined || task.endTime === undefined ? undefined : ([task.startTime, Math.max(task.startTime, task.endTime)] as const),
});

const cpuTime = FileSystem.FileSystem.use((files) => files.readFileString('/proc/self/stat')).pipe(
    Effect.map((stat) => ({ 'process.cpu.time': Number.sumAll(stat.slice(stat.lastIndexOf(')')).split(' ').slice(12, 16).map(globalThis.Number)) / CLOCK_TICKS })),
    Effect.orElseSucceed(Record.empty<string, number>),
);

const child = Effect.promise(() => import('@rasm/process/child/run'));

const compilerRows = Config.String('RUSTC_WRAPPER').pipe(
    Effect.filterOrFail((wrapper) => basename(wrapper) === caches.compiler),
    Effect.flatMap((wrapper) => Effect.flatMap(child, ({ run }) => run([wrapper, '--show-stats', '--stats-format', 'json']))),
    Effect.flatMap(({ stdout }) => Schema.decodeEffect(CompilerCache)(stdout)),
    Effect.zip(
        Config.String('SCCACHE_SERVER_UDS').pipe(
            Effect.flatMap((socket) => FileSystem.FileSystem.use((files) => files.stat(socket))),
            Effect.map(({ mtime }) => Record.getSomes({ [ATTR_PROCESS_CREATION_TIME]: Option.map(mtime, (started) => started.toISOString()) })),
            Effect.orElseSucceed(Record.empty<string, string>),
        ),
    ),
    Effect.map(([{ stats }, server]) =>
        [
            ...Record.toEntries({ hit: stats.cache_hits.counts, miss: stats.cache_misses.counts, error: stats.cache_errors.counts, uncacheable: stats.not_cached }).flatMap(([outcome, counts]) =>
                Record.toEntries(counts).map(([subject, count]) => [compilations, { 'compiler.cache.outcome': outcome, 'compiler.cache.subject': subject }, count] as const),
            ),
            ...Record.toEntries({ timeout: stats.cache_timeouts, read_error: stats.cache_read_errors, write_error: stats.cache_write_errors }).map(([outcome, count]) => [compilations, { 'compiler.cache.outcome': outcome }, count] as const),
            ...(stats.multi_level ?? []).flatMap(({ name, hits, misses, writes }) => Record.toEntries({ hit: hits, miss: misses, write: writes }).map(([outcome, count]) => [levelRequests, { 'compiler.cache.level': name, 'compiler.cache.outcome': outcome }, count] as const)),
        ].map(([requests, attributes, count]) => [requests, { ...attributes, ...server, 'compiler.cache.tool': caches.compiler }, count] as const),
    ),
    Effect.orElseSucceed(() => []),
);

const lintRows = Effect.flatMap(child, ({ run }) => run([caches.lint, '--print-stats'])).pipe(
    Effect.flatMap(({ stdout }) => Schema.decodeEffect(LintCache)(stdout)),
    Effect.map((levels) =>
        Record.toEntries(levels).flatMap(([level, { hit_count, miss_count }]) =>
            Record.toEntries(Record.filter({ hit: hit_count, miss: miss_count }, Predicate.isNotUndefined)).map(([outcome, count]) => [levelRequests, { 'compiler.cache.tool': caches.lint, 'compiler.cache.level': level, 'compiler.cache.outcome': outcome }, count] as const),
        ),
    ),
    Effect.orElseSucceed(() => []),
);

const compilerCache = Config.URL('OTEL_EXPORTER_OTLP_METRICS_ENDPOINT').pipe(
    Config.orElse(() => Config.URL('OTEL_EXPORTER_OTLP_ENDPOINT')),
    Effect.andThen(Effect.all([compilerRows, lintRows])),
    Effect.flatMap((tools) => Effect.forEach(tools.flat(), ([requests, attributes, count]) => requests.pipe(Metric.withAttributes(attributes), Metric.update(count)), { discard: true })),
    Effect.withTracerEnabled(false),
    Effect.ignore,
);

const measure = Effect.fnUntraced(function* (rows: Array.NonEmptyReadonlyArray<ReturnType<typeof classify>>, { argv, workspaceRoot, startTime, endTime }: Parameters<PostTasksExecution>[1]) {
    const groups = Array.groupBy(rows, Struct.get('outcome'));
    const verdict = (['failure', 'stopped'] as const).find((outcome) => groups[outcome] !== undefined) ?? 'success';
    const ran = executed.flatMap((outcome) => (groups[outcome] ?? []).flatMap(({ target, interval }) => (interval === undefined ? [] : [{ target, interval }])));
    yield* Effect.forEach(rows, ({ outcome }) => tasks.pipe(Metric.withAttributes({ 'nx.task.outcome': outcome }), Metric.update(1)), { discard: true });
    yield* ran.length === 0 ? Effect.void : compilerCache;
    yield* Effect.forEach(
        Record.toEntries(Array.groupBy(ran, Struct.get('target'))),
        ([target, members]) => {
            const intervals = Array.sortWith(members.map(Struct.get('interval')), ([start]) => start, Order.Number);
            const { total } = Array.reduce(intervals, { until: 0, total: 0 }, (covered, [start, end]) => ({ until: Math.max(covered.until, end), total: covered.total + Math.max(0, end - Math.max(start, covered.until)) }));
            return taskDuration.pipe(Metric.withAttributes({ 'nx.task.target': target }), Metric.update(Duration.millis(total)));
        },
        { discard: true },
    );
    yield* runDuration.pipe(Metric.withAttributes({ 'nx.run.outcome': verdict }), Metric.update(Duration.millis(endTime - startTime)));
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
    const run = record(['nx', ...asked].join(' '), [startTime, endTime], verdict === 'failure' ? verdict : undefined, { ...(yield* cpuTime), 'nx.run.outcome': verdict, [ATTR_PROCESS_COMMAND_ARGS]: command, [ATTR_PROCESS_WORKING_DIRECTORY]: workspaceRoot });
    yield* Effect.forEach(
        rows,
        ({ interval, ...row }) => {
            const failure = row.outcome === 'failure' ? `${row.id} failed` : undefined;
            const attributes = Record.filter({ ...row.inputs, 'nx.task.project': row.project, 'nx.task.target': row.target, 'nx.task.configuration': row.configuration, 'nx.task.outcome': row.outcome, 'nx.task.hash': row.hash }, Predicate.isNotUndefined);
            const span = interval === undefined ? run : record(row.target, interval, failure, attributes, run);
            return failure === undefined ? Effect.void : Effect.logError(failure).pipe(Effect.annotateLogs(attributes), Effect.withParentSpan(span));
        },
        { discard: true },
    );
});

const handBack = Effect.fnUntraced(function* ({ argv, taskResults, workspaceRoot }: Parameters<PostTasksExecution>[1]) {
    const { nodes, dependencies } = readCachedProjectGraph();
    const caller = NxWorkspace.caller(workspaceRoot);
    const reached = Option.match(caller, { onNone: () => [], onSome: Struct.get('remote') });
    const words = argv.slice(2).flatMap((word) => word.split(/[,:=]/v));
    const rows = Record.values(taskResults).map(({ task: { id, target, overrides } }) => ({
        ...target,
        id,
        forwarded: decodeForwarded(overrides).filter((word) => word !== '--'),
        requested: words.some((word) => target.target === word || target.target.startsWith(`${word}--`)),
        ...NxWorkspace.runs(nodes[target.project]?.data.targets?.[target.target]?.metadata, target.configuration),
    }));
    const { own = [], caller: returned = [], remote = [], none = [] } = Array.groupBy(rows, Struct.get('on'));
    const [asked, listed] = Array.partition(remote, (row) => (row.requested && words.includes(row.project) ? Result.succeed(row) : Result.fail(row)));
    const reachable = (systems: readonly NodeJS.Platform[]) => systems.find((system) => reached.some((each) => each === system)) ?? '';
    const sent = asked.filter(({ project, target }) => !asked.some((other) => other.project === project && target.startsWith(`${other.target}--`)));
    yield* Effect.forEach(none, ({ id, systems }) => Console.log(`not run: ${id}, runs on ${systems.join(', ')}`), { discard: true });
    yield* Effect.forEach(listed, ({ id, systems }) => Console.log(`not run: ${id}, runs with: run-on ${reachable(systems)} nx run ${id}`), { discard: true });
    const called = Option.all({ caller, call: Option.liftPredicate(argv.slice(2), Array.isArrayNonEmpty) });
    yield* Option.match(called, {
        onNone: () => Effect.void,
        onSome: Effect.fnUntraced(function* ({ caller: { handBack: hand }, call: [verb, ...rest] }) {
            const ran = [...own, ...returned].some(Struct.get('requested'));
            yield* Effect.forEach(
                Record.values(Array.groupBy(sent, ({ target, configuration = '' }) => `${target}:${configuration}`)),
                (group) => {
                    const [{ target, configuration, forwarded, systems }] = group;
                    const selected = ['-t', target, ...(configuration === undefined ? [] : ['-c', configuration]), '-p', group.map(Struct.get('project')).join(',')];
                    return Effect.fromResult(CommandLine.join(['run-on', reachable(systems), 'nx', 'run-many', ...selected, ...(forwarded.length > 0 ? ['--', ...forwarded] : [])])).pipe(Effect.flatMap((line) => hand(ran ? `{ ${line}; s=$?; [ $s -eq 125 ] || (exit $s); }` : line)));
                },
                { discard: true },
            );
            yield* Array.match(returned, {
                onEmpty: () => Effect.void,
                onNonEmpty: (held) => {
                    const { ciInstall } = getPackageManagerCommand(detectPackageManager(workspaceRoot), workspaceRoot);
                    const names = Record.keys(nodes);
                    const edges = Record.values(dependencies).flatMap(Array.map(({ source, target }) => [source, target] as const));
                    const selected = Array.intersection(Reach(names, edges).reach(held.map(Struct.get('project')), 'incoming'), rows.map(Struct.get('project')));
                    const excluded = Array.min(
                        [Array.difference(names, selected), ['*', ...selected.map((name) => `!${name}`)]],
                        Order.mapInput(Order.Number, (patterns: readonly string[]) => patterns.join().length),
                    );
                    const { tokens } = parseArgs({ args: rest, options: { exclude: { type: 'string' } }, strict: false, tokens: true });
                    const stated = new Set(tokens.flatMap((token) => (token.kind === 'option' && token.name === 'exclude' ? Array.range(token.index, token.index + globalThis.Number(token.inlineValue === false)) : [])));
                    const call = SELECTING.has(verb) ? [...excluded.slice(0, 1).map(() => `--exclude=${excluded.join()}`), ...rest.filter((_, index) => !stated.has(index))] : rest;
                    return Effect.fromResult(CommandLine.join(['nx', verb, ...call])).pipe(Effect.flatMap((line) => hand(`${ciInstall} && ${line}`)));
                },
            });
            yield* Effect.when(hand('false'), Effect.succeed(listed.some(Struct.get('requested')) && sent.length === 0 && !ran));
        }),
    });
});

const exporter = Otlp.layerFromConfig({ resource: { serviceName: 'nx', serviceVersion: typeof nxVersion === 'string' ? nxVersion : undefined } }).pipe(
    Layer.provide(OtlpTelemetry.environment),
    Layer.provide(ConfigProvider.layerAdd(ConfigProvider.fromEnvRecord({ OTEL_EXPORTER_OTLP_TIMEOUT: '500' }))),
    Layer.provide(ConfigProvider.layerAdd(ConfigProvider.fromEnvRecord({ OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE: 'delta' }), { asPrimary: true })),
);

const recordTasks = (context: Parameters<PostTasksExecution>[1]) =>
    Array.match(Record.values(context.taskResults).map(classify), {
        onEmpty: () => Effect.void,
        onNonEmpty: (rows) =>
            Effect.flatMap(Logger.CurrentLoggers, (terminal) =>
                measure(rows, context).pipe(
                    Effect.updateService(Logger.CurrentLoggers, (all) => all.difference(terminal)),
                    Effect.provide(exporter, { local: true }),
                    Effect.provideService(Metric.MetricRegistry, new Map()),
                    Effect.catchCause((cause) => Effect.logWarning('Nx task telemetry export failed', cause)),
                    Effect.andThen(handBack(context)),
                ),
            ),
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { recordTasks };
