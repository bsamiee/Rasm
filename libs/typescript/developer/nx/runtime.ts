import { ChildProcess as NodeChildProcess } from 'node:child_process';
import { layer, type NodeServices } from '@effect/platform-node/NodeServices';
import { AggregateCreateNodesError, type ExecutorContext, type ProjectGraphProjectNode, type TaskGraph } from '@nx/devkit';
import { type BatchExecutorTaskResult, createTaskId, emitPluginWorkerLog, killChildOnHostExit } from '@nx/devkit/internal';
import { Array, Cause, Config, ConfigProvider, Console, Effect, Formatter, Function, Inspectable, Layer, Logger, ManagedRuntime, Option, type PlatformError, Predicate, Pull, Record, Schema, Scope, type Sink, Stream, String } from 'effect';
import { ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';
import type { GitTagAndVersion } from 'nx/src/command-line/release/utils/git';

// --- [MODELS] --------------------------------------------------------------------------

const Run = Schema.Struct({
    dryRun: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Config.Boolean('NX_DRY_RUN').pipe(Config.withDefault(false), Effect.orDie))),
    __unparsed__: Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
});

// --- [SERVICES] ------------------------------------------------------------------------

const services = Layer.provideMerge(
    Effect.gen(function* () {
        const node = yield* ChildProcessSpawner.ChildProcessSpawner;
        return ChildProcessSpawner.make(
            Effect.fnUntraced(function* (command) {
                const handle = yield* node.spawn(command);
                const tracked = Object.assign(new NodeChildProcess(), { pid: handle.pid });
                yield* Scope.addFinalizer(
                    yield* Effect.scope,
                    Effect.sync(() => tracked.emit('exit')),
                );
                yield* Effect.sync(() => killChildOnHostExit(tracked));
                return handle;
            }),
        );
    }).pipe(Layer.effect(ChildProcessSpawner.ChildProcessSpawner)),
    Layer.merge(layer, Logger.layer([Logger.make(({ logLevel, message }) => Array.ensure(message).forEach((each) => emitPluginWorkerLog(logLevel === 'Warn' ? 'warn' : 'log', Inspectable.toStringUnknown(each))))])),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const describeError = (error: unknown): Error =>
    error instanceof AggregateCreateNodesError
        ? new AggregateCreateNodesError(
              error.errors.map(([file, each]) => [file, describeError(each)]),
              error.partialResults,
          )
        : new Cause.UnknownError(
              error,
              Array.ensure(error)
                  .map((each) => (Error.isError(each) ? [each.message, ...[each.cause].filter(Error.isError).map((cause) => Formatter.format(cause))] : []).filter(Predicate.isTruthy).join(': ') || Formatter.format(each))
                  .join('\n'),
          );

const runtime = ManagedRuntime.make(services);

const run = <A, E>(effect: Effect.Effect<A, E, NodeServices | Scope.Scope>) => runtime.runPromise(effect.pipe(Effect.mapError(describeError), Effect.scoped, Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv())));

const decodeOptions = <S extends Schema.Decoder<object> & { readonly fields: object }>(options: S) =>
    Effect.fnUntraced(function* (raw: unknown) {
        const [stated, { dryRun, __unparsed__: words }] = yield* Effect.all([Schema.decodeUnknownEffect(options)(raw), Schema.decodeUnknownEffect(Run)(raw)]);
        return { ...stated, dryRun, __unparsed__: words.filter((word) => !('dryRun' in options.fields && /^--(?:no-)?dry-?run(?:=|$)/iu.test(word))) };
    });

const executor = <S extends Parameters<typeof decodeOptions>[0]>(
    options: S,
    body: (
        stated: S['Type'] & typeof Run.Type,
        context: ExecutorContext & {
            readonly project: ProjectGraphProjectNode;
            readonly files: Effect.Effect<readonly string[], Error>;
            readonly outputs: (target: string) => Effect.Effect<readonly string[], Error>;
            readonly tag: Effect.Effect<Option.Option<GitTagAndVersion>, Error | Cause.Done<string>, NodeServices>;
        },
    ) => Effect.fn.Return<unknown, Error | readonly Error[] | Cause.Done<string>, NodeServices | Scope.Scope>,
) => {
    const [decode, operate] = [decodeOptions(options), Effect.fnUntraced(body)];
    const execute = (raw: unknown, context: ExecutorContext) =>
        run(
            Effect.gen(function* () {
                const { configurationName, nxJsonConfiguration, projectGraph, root } = context;
                const [decoded, project, target] = yield* Effect.all([decode(raw), Effect.fromNullishOr(projectGraph.nodes[context.projectName ?? '']), Effect.fromNullishOr(context.targetName)]);
                const outputs = Effect.fnUntraced(function* (of: string) {
                    const { HashPlanInspector } = yield* Effect.promise(() => import('nx/src/hasher/hash-plan-inspector'));
                    const [id, inspector] = [createTaskId(project.name, of, configurationName), new HashPlanInspector(projectGraph, root)];
                    yield* Effect.promise(() => inspector.init());
                    const inspected = inspector.inspectTaskInputs({ project: project.name, target: of, ...(configurationName !== undefined && { configuration: configurationName }) });
                    const [written, dependencies] = [inspected[id]?.depOutputs ?? [], Record.keys(inspected).filter((task) => task !== id)];
                    return written.length > 0 || dependencies.length === 0 ? written.toSorted() : yield* new Cause.NoSuchElementError(`${id} depends on ${dependencies.join(' ')}, which wrote no file its dependentTasksOutputFiles inputs match`);
                });
                const files = outputs(target);
                const tag = Effect.gen(function* () {
                    const [{ createNxReleaseConfig }, { getLatestGitTagForPattern, sanitizeProjectNameForGitTag }] = yield* Effect.promise(() => Promise.all([import('nx/src/command-line/release/config/config'), import('nx/src/command-line/release/utils/git')]));
                    const { error, nxReleaseConfig } = yield* Effect.promise(() => createNxReleaseConfig(projectGraph, {}, nxJsonConfiguration.release));
                    const groups = error === null ? Record.toEntries(nxReleaseConfig.groups) : yield* new Cause.UnknownError(error, `nx.json release: ${error.code}`);
                    const tags = yield* spawn(['git', '-c', 'versionsort.suffix=-', 'tag', '--sort=-v:refname', '--points-at', 'HEAD'], { cwd: root });
                    const owners = groups.filter(([, { projects }]) => projects.includes(project.name));
                    const [projectName, listed] = [sanitizeProjectNameForGitTag(project.name), Function.constant(Promise.resolve(tags.split('\n')))];
                    const reads = owners.map(([releaseGroupName, { releaseTag }]) => Effect.tryPromise({ try: () => getLatestGitTagForPattern(releaseTag.pattern, { projectName, releaseGroupName }, listed, releaseTag), catch: (cause) => new Cause.UnknownError(cause, `tags of release group ${releaseGroupName}`) }));
                    const held = Array.findFirst(yield* Effect.all(reads, { concurrency: 'unbounded' }), Predicate.isNotNull);
                    return decoded.dryRun || Option.isSome(held) ? held : yield* Cause.done(`skipped ${project.name}: no tag at HEAD`);
                });
                return { success: (yield* Pull.catchDone(operate(decoded, { ...context, project, files, outputs, tag }), (reason: string) => Console.log(reason))) !== false };
            }),
        );
    return Object.assign(execute, { options });
};

const batchExecutor = <S extends Parameters<typeof decodeOptions>[0]>(options: S, body: (tasks: readonly { readonly id: string; readonly options: S['Type'] & typeof Run.Type; readonly project: ProjectGraphProjectNode }[], context: ExecutorContext) => Stream.Stream<BatchExecutorTaskResult, Error, NodeServices>) => {
    const decode = decodeOptions(options);
    const execute = (...call: readonly [raw: unknown, context: ExecutorContext] | readonly [graph: TaskGraph, raw: Readonly<Record<string, unknown>>, overrides: unknown, context: ExecutorContext]) => {
        const alone = call.length === 2;
        const context = alone ? call[1] : call[3];
        const { projectName = '', targetName = '', configurationName, projectGraph } = context;
        const stated = alone ? [[createTaskId(projectName, targetName, configurationName), projectName, call[0]] as const] : Record.values(call[0].tasks).map(({ id, target }) => [id, target.project, call[1][id]] as const);
        return Effect.forEach(stated, ([id, name, raw]) => Effect.map(Effect.all([decode(raw), Effect.fromNullishOr(projectGraph.nodes[name])]), ([decoded, project]) => ({ id, options: decoded, project })))
            .pipe(
                Effect.map((tasks) => body(tasks, context)),
                Stream.unwrap,
                Stream.tap(({ result }) => Effect.when(Console.log(result.terminalOutput), Effect.succeed(alone && String.isNonEmpty(result.terminalOutput)))),
                Stream.map(({ task, result }) => ({ task, result, success: result.success })),
                Stream.mapError(describeError),
                Stream.provide(services),
                Stream.toReadableStream(),
            )
            .values();
    };
    return Object.assign(execute, { options });
};

const spawn = Effect.fnUntraced(function* (argv: Array.NonEmptyReadonlyArray<string>, { tee, ...options }: ChildProcess.CommandOptions & { readonly tee?: Sink.Sink<unknown, Uint8Array, unknown, PlatformError.PlatformError> | undefined } = {}) {
    const handle = yield* ChildProcess.make(Array.headNonEmpty(argv), Array.tailNonEmpty(argv), { extendEnv: true, stdin: 'ignore', detached: false, ...options });
    const printed = tee === undefined ? handle.stdout : Stream.tapSink(handle.stdout, tee);
    const [stdout, stderr, code] = yield* Effect.all([printed.pipe(Stream.decodeText, Stream.mkString), handle.stderr.pipe(Stream.decodeText, Stream.mkString), handle.exitCode], { concurrency: 'unbounded' });
    return code === 0 ? stdout : yield* new Cause.UnknownError(code, [`${CommandLine.display(argv)} exited ${code}`, tee === undefined ? stdout.trim() : '', stderr.trim()].filter(String.isNonEmpty).join('\n'));
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { batchExecutor, executor, run, spawn };
