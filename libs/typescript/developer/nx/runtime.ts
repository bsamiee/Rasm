import { ChildProcess as NodeChildProcess } from 'node:child_process';
import { once } from 'node:events';
import { homedir } from 'node:os';
import { join } from 'node:path';
import type { Worker } from 'node:worker_threads';
import { layer, type NodeServices } from '@effect/platform-node/NodeServices';
import { AggregateCreateNodesError, type ExecutorContext, type ProjectGraphProjectNode, type TaskGraph } from '@nx/devkit';
import { createTaskId, killChildOnHostExit, quoteShellArg } from '@nx/devkit/internal';
import { Array, Boolean, Cause, Config, ConfigProvider, Effect, Formatter, Layer, Logger, ManagedRuntime, Option, type PlatformError, Predicate, References, Schema, SchemaGetter, Scope, type Sink, Stream, String, Struct } from 'effect';
import { ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';

// --- [MODELS] --------------------------------------------------------------------------

const Words = Schema.Array(Schema.String)
    .annotate({ description: 'Words after -- of the run, appended after the configured arguments', $default: { $source: 'unparsed' }, hidden: true, 'x-priority': 'internal' })
    .pipe(Schema.withDecodingDefaultKey(Effect.succeed([])));
const Dry = Schema.Struct({
    dryRun: Schema.Boolean.annotate({ description: 'Prints each change and makes none, as NX_DRY_RUN=true does' }).pipe(
        Schema.withDecodingDefaultKey(Effect.succeed(false)),
        Schema.decode({ decode: SchemaGetter.transformEffect((stated) => Config.Boolean('NX_DRY_RUN').pipe(Config.withDefault(false), Effect.orDie, Effect.map(Boolean.or(stated)))), encode: SchemaGetter.passthrough() }),
    ),
});
const Folder = Schema.Struct({
    variable: Schema.String.annotate({ description: 'Environment variable naming the folder' }),
    home: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: "Path segments under the user's home folder the tool reads where the variable is unset, an unset variable without them naming no folder" }),
    segments: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Path segments under the folder' }),
}).pipe(
    Schema.decodeTo(Schema.Option(Schema.String), {
        decode: SchemaGetter.transformEffect(({ variable, home, segments = [] }) => Config.String(variable).pipe(Config.option, Effect.orDie, Effect.map(Option.orElse(() => Option.map(Option.fromUndefinedOr(home), (under) => join(homedir(), ...under)))), Effect.map(Option.map((folder) => join(folder, ...segments))))),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);

// --- [SERVICES] ------------------------------------------------------------------------

const hosted = Layer.provideMerge(
    Layer.effect(ChildProcessSpawner.ChildProcessSpawner)(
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
        }),
    ),
    layer,
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const legible = (error: unknown): Error =>
    error instanceof AggregateCreateNodesError
        ? new AggregateCreateNodesError(
              error.errors.map(([file, each]) => [file, legible(each)]),
              error.partialResults,
          )
        : new Cause.UnknownError(error, (Error.isError(error) ? [error.message, ...[error.cause].filter(Error.isError).map((cause) => Formatter.format(cause))] : []).filter(Predicate.isTruthy).join(': ') || Formatter.format(error));

const formatted = (value: unknown) => (Predicate.isString(value) ? value : Formatter.format(value));

const labeled = (fields: object): readonly string[] =>
    Object.entries(fields).flatMap(([label, value]: readonly [string, unknown]) => (value === true ? [String.noCase(label)] : Array.match(Array.ensure(value).filter(Predicate.isTruthy), { onEmpty: Array.empty, onNonEmpty: (items) => [`${String.noCase(label)}: ${items.map(formatted).join(' ')}`] })));

const reported = Logger.withConsoleLog(Logger.make(({ message, cause, fiber }) => [...Array.ensure<unknown>(message).map(formatted), labeled(fiber.getRef(References.CurrentLogAnnotations)).join(', '), ...(cause.reasons.length > 0 ? [Cause.pretty(cause)] : [])].filter(String.isNonEmpty).join(' ')));

const runtime = ManagedRuntime.make(Layer.mergeAll(hosted, Logger.layer([reported])));

const run = <A, E>(effect: Effect.Effect<A, E, NodeServices | Scope.Scope>) => runtime.runPromise(effect.pipe(Effect.mapError(legible), Effect.scoped, Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv())));

const executor = <S extends Schema.Decoder<unknown>, A>(options: S, body: (stated: S['Type'], context: ExecutorContext & { readonly project: ProjectGraphProjectNode; readonly files: Effect.Effect<readonly string[], Cause.NoSuchElementError> }) => Effect.fn.Return<A, Error, NodeServices | Scope.Scope>) => {
    const stated = Effect.fnUntraced(body);
    const execute = (raw: unknown, context: ExecutorContext) =>
        run(
            Effect.gen(function* () {
                const [decoded, project, target] = yield* Effect.all([Schema.decodeUnknownEffect(options)(raw), Effect.fromNullishOr(context.projectGraph.nodes[context.projectName ?? '']), Effect.fromNullishOr(context.targetName)]);
                const files = Effect.gen(function* () {
                    const { HashPlanInspector } = yield* Effect.promise(() => import('nx/src/hasher/hash-plan-inspector'));
                    const [id, inspector] = [createTaskId(project.name, target, context.configurationName), new HashPlanInspector(context.projectGraph, context.root)];
                    yield* Effect.promise(() => inspector.init());
                    const written = inspector.inspectTaskInputs({ project: project.name, target, ...(context.configurationName !== undefined && { configuration: context.configurationName }) })[id]?.depOutputs ?? [];
                    const dependencies = context.taskGraph?.dependencies[id] ?? [];
                    return written.length > 0 || dependencies.length === 0 ? written.toSorted() : yield* new Cause.NoSuchElementError(`${id} depends on ${dependencies.map(Struct.get('id')).join(' ')}, which wrote no file its dependentTasksOutputFiles inputs match`);
                });
                return { success: (yield* stated(decoded, { ...context, project, files })) !== false };
            }),
        );
    return Object.assign(execute, { options });
};

const batched = <S extends Schema.Decoder<unknown>, A, E>(options: S, body: (graph: TaskGraph, inputs: Readonly<Record<string, S['Type']>>, context: ExecutorContext) => Stream.Stream<A, E, NodeServices>) => {
    const decode = Schema.decodeUnknownEffect(Schema.Record(Schema.String, options));
    return (graph: TaskGraph, raw: unknown, _: unknown, context: ExecutorContext) =>
        decode(raw)
            .pipe(
                Effect.map((inputs) => body(graph, inputs, context)),
                Stream.unwrap,
                Stream.provide(hosted),
                Stream.toReadableStream(),
            )
            .values();
};

const line = (argv: readonly string[]) => argv.map(quoteShellArg).join(' ');

const spawned = Effect.fnUntraced(function* (argv: Array.NonEmptyReadonlyArray<string>, { tee, ...options }: ChildProcess.CommandOptions & { readonly tee?: Sink.Sink<unknown, Uint8Array, unknown, PlatformError.PlatformError> | undefined } = {}) {
    const handle = yield* ChildProcess.make(Array.headNonEmpty(argv), Array.tailNonEmpty(argv), { extendEnv: true, stdin: 'ignore', detached: false, ...options });
    const printed = tee === undefined ? handle.stdout : Stream.tapSink(handle.stdout, tee);
    const [stdout, stderr, code] = yield* Effect.all([printed.pipe(Stream.decodeText, Stream.mkString), handle.stderr.pipe(Stream.decodeText, Stream.mkString), handle.exitCode], { concurrency: 'unbounded' });
    return code === 0 ? stdout : yield* new Cause.UnknownError(code, [`${CommandLine.display(argv)} exited ${code}`, tee === undefined ? stdout.trim() : '', stderr.trim()].filter(String.isNonEmpty).join('\n'));
}, Effect.scoped);

const request = <S extends Schema.Decoder<unknown>>(start: Effect.Effect<Worker | NodeChildProcess>, reply: S, subject: string) => {
    const failed = (cause: unknown) => new Cause.UnknownError(cause, `${subject}: its process ends before it answers`);
    return Effect.acquireDisposable(start).pipe(
        Effect.flatMap((peer) => Effect.raceFirst(Effect.tryPromise({ try: (signal) => once(peer, 'message', { signal }), catch: failed }), Effect.flatMap(Effect.tryPromise({ try: (signal) => once(peer, 'exit', { signal }), catch: failed }), failed))),
        Effect.flatMap(([message]) => Schema.decodeUnknownEffect(reply)(message)),
        Effect.scoped,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { batched, Dry, executor, Folder, line, request, run, spawned, Words };
