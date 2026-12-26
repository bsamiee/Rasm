import { basename } from 'node:path';
import { cpuUsage } from 'node:process';
import { parseArgs } from 'node:util';
import { detectPackageManager, getPackageManagerCommand, hashArray, type PostTasksExecution, type ProjectGraphProjectNode, readCachedProjectGraph, type TaskResult } from '@nx/devkit';
import { isCacheableTask, nxVersion } from '@nx/devkit/internal';
import { ATTR_PROCESS_COMMAND_ARGS, ATTR_PROCESS_CREATION_TIME, ATTR_PROCESS_WORKING_DIRECTORY } from '@opentelemetry/semantic-conventions/incubating';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Telemetry } from '@rasm/telemetry/telemetry';
import { Array, Cause, Config, ConfigProvider, Console, Context, Effect, Exit, FileSystem, Layer, Logger, Metric, Number, Option, Order, Predicate, Record, Result, Schema, Struct, type Tracer, flow } from 'effect';
import { CommandLine } from 'effect/process';

// --- [VALUES] --------------------------------------------------------------------------

const EXECUTED_OUTCOMES = ['failure', 'stopped', 'miss', 'uncacheable'] as const;
const caches = { compiler: 'sccache', lint: 'clang-tidy-cache' } as const;
const COMPILER_TECHNOLOGIES: ReadonlySet<string> = new Set(['cpp', 'rust', 'clippy', 'dylint', 'rustdoc', 'nextest', 'libtest']);
const LINT_TECHNOLOGIES: ReadonlySet<string> = new Set(['cpp', 'swift']);
const COMPILER_TARGET = /^(?:bench|build|check--(?:clippy|cpp|dylint|rustdoc)|test)$/v;
const LINT_TARGET = /^(?:check|fix)(?:--(?:clang-tidy|cpp|swift)|:(?:xcode-)?lint)$/v;
const SELECTING: ReadonlySet<string> = new Set(['affected', 'run-many']);
const inputKinds = { packages: /^(?:npm|nuget):/v, environment: /^(?:env|runtime):/v, workspace: /^(?:file|json|workspace):/v };

const tasks = Metric.counter('nx.tasks', { incremental: true, attributes: { unit: '{task}' } });
const compilations = Metric.gauge('compiler.cache.requests', { attributes: { unit: '{request}' } });
const levelRequests = Metric.gauge('compiler.cache.level.requests', { attributes: { unit: '{request}' } });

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

const cpuTime = Effect.sync(() => {
    const { user, system } = cpuUsage();
    return { 'process.cpu.time': (user + system) / 1e6 };
});

const modifiedDuring = (variable: string, startTime: number, endTime: number) =>
    Config.String(variable).pipe(
        Effect.flatMap((path) => FileSystem.FileSystem.use((files) => files.stat(path))),
        Effect.map(({ mtime }) => Option.exists(mtime, (at) => Number.between(at.getTime(), { minimum: startTime, maximum: endTime }))),
        Effect.orElseSucceed(() => false),
    );

const processModule = Effect.promise(() => import('@rasm/process/run'));

const compilerRows = Config.String('RUSTC_WRAPPER').pipe(
    Effect.filterOrFail((wrapper) => basename(wrapper) === caches.compiler),
    Effect.flatMap((wrapper) => Effect.flatMap(processModule, ({ runProcess }) => runProcess([wrapper, '--show-stats', '--stats-format', 'json']))),
    Effect.flatMap(({ stdout }) => Schema.decodeEffect(CompilerCache)(stdout)),
    Effect.zip(
        Config.String('SCCACHE_SERVER_UDS').pipe(
            Effect.flatMap((socket) => FileSystem.FileSystem.use((files) => files.stat(socket))),
            Effect.map(({ mtime }) => Record.getSomes({ [ATTR_PROCESS_CREATION_TIME]: Option.map(mtime, (startTime) => startTime.toISOString()) })),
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

const lintRows = Effect.flatMap(processModule, ({ runProcess }) => runProcess([caches.lint, '--print-stats'])).pipe(
    Effect.flatMap(({ stdout }) => Schema.decodeEffect(LintCache)(stdout)),
    Effect.map((levels) =>
        Record.toEntries(levels).flatMap(([level, { hit_count, miss_count }]) =>
            Record.toEntries(Record.filter({ hit: hit_count, miss: miss_count }, Predicate.isNotUndefined)).map(([outcome, count]) => [levelRequests, { 'compiler.cache.tool': caches.lint, 'compiler.cache.level': level, 'compiler.cache.outcome': outcome }, count] as const),
        ),
    ),
    Effect.orElseSucceed(() => []),
);

const recordCacheRequests = (executed: readonly Pick<ReturnType<typeof classify>, 'project' | 'target'>[], startTime: number, endTime: number) =>
    Config.URL('OTEL_EXPORTER_OTLP_METRICS_ENDPOINT').pipe(
        Config.orElse(() => Config.URL('OTEL_EXPORTER_OTLP_ENDPOINT')),
        Effect.andThen(
            Effect.gen(function* () {
                const nodes = yield* Effect.try({ try: () => readCachedProjectGraph().nodes, catch: () => new Cause.NoSuchElementError() }).pipe(Effect.orElseSucceed(Record.empty<string, ProjectGraphProjectNode>));
                const technologiesOf = ({ project, target }: Pick<ReturnType<typeof classify>, 'project' | 'target'>) => nodes[project]?.data.targets?.[target]?.metadata?.technologies ?? [];
                const touchedCompiler = executed.some((task) => {
                    const technologies = technologiesOf(task);
                    return technologies.length > 0 ? technologies.some((technology) => COMPILER_TECHNOLOGIES.has(technology)) : COMPILER_TARGET.test(task.target);
                });
                const touchedLint = executed.some((task) => {
                    const technologies = technologiesOf(task);
                    return /^(?:check|fix)/v.test(task.target) && (technologies.length > 0 ? technologies.some((technology) => LINT_TECHNOLOGIES.has(technology)) : LINT_TARGET.test(task.target));
                });
                const [readCompiler, readLint] = yield* Effect.all([touchedCompiler ? Effect.succeed(true) : modifiedDuring('SCCACHE_SERVER_UDS', startTime, endTime), touchedLint ? Effect.succeed(true) : modifiedDuring('CTCACHE_DIR', startTime, endTime)]);
                const tools = yield* Effect.all([...(readCompiler ? [compilerRows] : []), ...(readLint ? [lintRows] : [])]);
                yield* Effect.forEach(tools.flat(), ([requests, attributes, count]) => requests.pipe(Metric.withAttributes(attributes), Metric.update(count)), { discard: true });
            }),
        ),
        Effect.withTracerEnabled(false),
        Effect.ignore,
    );

const measure = Effect.fnUntraced(function* (rows: Array.NonEmptyReadonlyArray<ReturnType<typeof classify>>, { argv, selection, workspaceRoot, startTime, endTime }: Parameters<PostTasksExecution>[1]) {
    const groups = Array.groupBy(rows, Struct.get('outcome'));
    const runOutcome = (['failure', 'stopped'] as const).find((outcome) => groups[outcome] !== undefined) ?? 'success';
    const executedTasks = EXECUTED_OUTCOMES.flatMap((outcome) => (groups[outcome] ?? []).filter(({ interval }) => interval !== undefined));
    yield* Effect.forEach(rows, ({ outcome }) => tasks.pipe(Metric.withAttributes({ 'nx.task.outcome': outcome }), Metric.update(1)), { discard: true });
    yield* executedTasks.length === 0 ? Effect.void : recordCacheRequests(executedTasks, startTime, endTime);
    const tracer = yield* Effect.tracer;
    const record = (name: string, [start, end]: readonly [number, number], failure: string | undefined, attributes: Record.ReadonlyRecord<string, unknown>, parent?: Tracer.Span) => {
        const span = tracer.span({ name, parent: Option.fromUndefinedOr(parent), annotations: Context.empty(), links: [], startTime: nanos(start), kind: 'internal', root: parent === undefined, sampled: true });
        Record.toEntries(attributes).forEach(([key, value]) => span.attribute(key, value));
        span.end(nanos(end), failure === undefined ? Exit.void : Exit.fail(failure));
        return span;
    };
    const command = argv.slice(2);
    const targets = new Set(rows.map(Struct.get('target')));
    const requestedTargets = Array.dedupe(selection?.map(({ target }) => target.target) ?? command.flatMap((word) => word.split(/[,:=]/v)).filter((word) => targets.has(word)));
    const run = record(['nx', ...requestedTargets].join(' '), [startTime, endTime], runOutcome === 'failure' ? runOutcome : undefined, { ...(yield* cpuTime), 'nx.run.outcome': runOutcome, [ATTR_PROCESS_COMMAND_ARGS]: command, [ATTR_PROCESS_WORKING_DIRECTORY]: workspaceRoot });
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

const handBack = Effect.fnUntraced(function* ({ argv, selection, taskResults, workspaceRoot }: Parameters<PostTasksExecution>[1]) {
    const graph = readCachedProjectGraph();
    const caller = NxWorkspace.caller(workspaceRoot);
    const remotePlatforms = Option.match(caller, { onNone: () => [], onSome: Struct.get('remote') });
    const requests = new Map(
        (selection ?? []).flatMap(({ id, target, named, dependencies }) => [
            [id, named] as const,
            ...dependencies
                .filter((dependency) => {
                    const part = taskResults[dependency]?.task.target;
                    return part?.project === target.project && part.target.startsWith(`${target.target}--`);
                })
                .map((dependency) => [dependency, named] as const),
        ]),
    );
    const rows = Array.sortWith(Record.values(taskResults), ({ task }) => task.id, Order.String).map(({ status, task: { id, target, overrides } }) => ({
        ...target,
        id,
        status,
        forwarded: decodeForwarded(overrides).filter((word) => word !== '--'),
        isRequested: requests.has(id),
        isNamed: requests.get(id) === true,
        ...NxWorkspace.placement(graph.nodes[target.project]?.data.targets?.[target.target]?.metadata, target.configuration),
    }));
    const { own = [], caller: callerRows = [], remote = [], none = [] } = Array.groupBy(rows, Struct.get('runsOn'));
    const [remoteRequests, unreachedRemotes] = Array.partition(remote, (row) => (row.isNamed ? Result.succeed(row) : Result.fail(row)));
    const outermost = (candidates: typeof rows) => candidates.filter(({ project, target }) => !candidates.some((other) => other.project === project && target.startsWith(`${other.target}--`)));
    const describeUnchecked = (candidates: typeof rows) => outermost(candidates.filter(Struct.get('isNamed'))).map(({ id, platforms }) => `${id} (${platforms.join(', ')})`);
    const reachable = (platforms: readonly NodeJS.Platform[]) => platforms.find((system) => remotePlatforms.some((each) => each === system)) ?? '';
    const outermostRequests = outermost(remoteRequests);
    const uncheckedElsewhere = describeUnchecked(none);
    const allUnchecked = describeUnchecked([...none, ...callerRows, ...remoteRequests]);
    yield* Effect.forEach(none, ({ id, platforms }) => Console.log(`not run: ${id}, runs on ${platforms.join(', ')}`), { discard: true });
    yield* Effect.forEach(unreachedRemotes, ({ id, platforms }) => Console.log(`not run: ${id}, runs with: run-on ${reachable(platforms)} nx run ${id}`), { discard: true });
    yield* Effect.when(Console.log(['unchecked:', ...allUnchecked].join(' ')), Effect.succeed(allUnchecked.length > 0));
    const callerCall = Option.all({ caller, call: Option.liftPredicate(argv.slice(2), Array.isArrayNonEmpty) });
    yield* Option.match(callerCall, {
        onNone: () => Effect.void,
        onSome: Effect.fnUntraced(function* ({ caller: { handBack: hand }, call: [verb, ...rest] }) {
            const hasLocalRequest = [...own, ...callerRows].some(({ isRequested, status, project, target }) => isRequested && status !== 'skipped' && graph.nodes[project]?.data.targets?.[target]?.executor !== 'nx:noop');
            const batches = Record.values(
                Array.groupBy(Record.values(Array.groupBy(outermostRequests, ({ project, configuration = '' }) => `${project}:${configuration}`)), (projectRequests) => [reachable(projectRequests[0].platforms), projectRequests[0].configuration ?? '', ...projectRequests.map(Struct.get('target'))].join()),
            );
            yield* Effect.forEach(
                batches,
                (batch) => {
                    const [[{ configuration, forwarded, platforms }]] = batch;
                    const taskArguments = ['-t', batch[0].map(Struct.get('target')).join(','), ...(configuration === undefined ? [] : ['-c', configuration]), '-p', batch.map(([{ project }]) => project).join(',')];
                    return Effect.fromResult(Result.all([CommandLine.join(['run-on', reachable(platforms), 'nx', 'run-many', ...taskArguments, ...(forwarded.length > 0 ? ['--', ...forwarded] : [])]), CommandLine.join(describeUnchecked(batch.flat()))])).pipe(
                        Effect.flatMap(([line, missed]) => hand(`{ ${line}; s=$?; case $s in 0) ;; ${hasLocalRequest ? `125) set -- "$@" ${missed} ;; ` : ''}*) failed=$s ;; esac; }`)),
                    );
                },
                { discard: true },
            );
            yield* Array.match(callerRows, {
                onEmpty: () => Effect.void,
                onNonEmpty: (returnedRows) => {
                    const manager = detectPackageManager(workspaceRoot);
                    const { ciInstall } = getPackageManagerCommand(manager, workspaceRoot);
                    const preparation = manager === 'pnpm' ? `{ pnpm --config.verify-deps-before-run=error exec true >/dev/null 2>&1 || ${ciInstall}; }` : ciInstall;
                    const names = Record.keys(graph.nodes);
                    const edges = Record.values(graph.dependencies).flatMap(Array.map(({ source, target }) => [source, target] as const));
                    const selectedProjects = Array.intersection(Traversal(names, edges).reachable(returnedRows.map(Struct.get('project')), 'incoming'), rows.map(Struct.get('project')));
                    const chosen = (selection ?? []).map(Struct.get('target')).filter(({ project }) => selectedProjects.includes(project));
                    const groups = Array.groupBy(Record.values(Array.groupBy(chosen, Struct.get('project'))), (targets) => targets.map(Struct.get('target')).toSorted().join());
                    const options = { exclude: { type: 'string' }, shard: { type: 'string' }, targets: { type: 'string', short: 't' }, target: { type: 'string' } } as const;
                    const { tokens } = parseArgs({ args: rest, options, strict: false, tokens: true });
                    const selectionIndexes = new Set(tokens.flatMap((token) => (token.kind === 'option' && Object.hasOwn(options, token.name) ? Array.range(token.index, token.index + globalThis.Number(token.inlineValue === false)) : [])));
                    const retained = rest.filter((_, index) => !selectionIndexes.has(index));
                    const calls = SELECTING.has(verb)
                        ? Record.values(
                              Record.map(groups, (projects, targets) => {
                                  const included = projects.map(([{ project }]) => project);
                                  const excluded = Array.min(
                                      [Array.difference(names, included), ['*', ...included.map((name) => `!${name}`)]],
                                      Order.mapInput(Order.Number, (patterns: readonly string[]) => patterns.join().length),
                                  );
                                  return ['nx', verb, '-t', targets, ...excluded.slice(0, 1).map(() => `--exclude=${excluded.join()}`), ...retained];
                              }),
                          )
                        : [['nx', verb, ...rest]];
                    return Effect.fromResult(Result.all(calls.map((call) => CommandLine.join(call)))).pipe(
                        Effect.flatMap((lines) => hand(`${preparation} && (status=0; ${lines.map((line) => `${line} || status=$?`).join('; ')}; exit "$status")`)),
                    );
                },
            });
            yield* Effect.fromResult(CommandLine.join(uncheckedElsewhere)).pipe(
                Effect.flatMap((missed) => hand(`{ set -- "$@" ${missed}; [ $# -eq 0 ] || echo "unchecked: $*"; }`)),
                Effect.when(Effect.succeed(outermostRequests.length > 0 || (uncheckedElsewhere.length > 0 && callerRows.length > 0))),
            );
            yield* Effect.when(hand('(exit $failed)'), Effect.succeed(outermostRequests.length > 0));
            yield* Effect.when(hand('false'), Effect.succeed(unreachedRemotes.some(Struct.get('isRequested')) && outermostRequests.length === 0 && !hasLocalRequest));
        }),
    });
});

const exporter = Telemetry.layer({ resource: { serviceName: 'nx', serviceVersion: typeof nxVersion === 'string' ? nxVersion : undefined }, loggers: [] }).pipe(
    Layer.provide(Layer.succeed(Logger.CurrentLoggers, new Set())),
    Layer.provide(ConfigProvider.layerAdd(ConfigProvider.fromEnvRecord({ OTEL_EXPORTER_OTLP_TIMEOUT: '500' }))),
    Layer.provide(ConfigProvider.layerAdd(ConfigProvider.fromEnvRecord({ OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE: 'delta' }), { asPrimary: true })),
);

const recordTasks = (context: Parameters<PostTasksExecution>[1]) =>
    Array.match(Record.values(context.taskResults).map(classify), {
        onEmpty: () => Effect.void,
        onNonEmpty: (rows) =>
            measure(rows, context).pipe(
                Effect.provide(exporter, { local: true }),
                Effect.provideService(Metric.MetricRegistry, new Map()),
                Effect.catchCause((cause) => Effect.logWarning('Nx task telemetry export failed', cause)),
                Effect.andThen(handBack(context)),
            ),
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { recordTasks };
