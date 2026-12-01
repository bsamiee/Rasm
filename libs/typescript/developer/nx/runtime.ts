import { ChildProcess as NodeChildProcess } from 'node:child_process';
import { once } from 'node:events';
import { createRequire } from 'node:module';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import type { Worker } from 'node:worker_threads';
import { layer, type NodeServices } from '@effect/platform-node/NodeServices';
import { AggregateCreateNodesError, type ExecutorContext, type TaskGraph } from '@nx/devkit';
import { killChildOnHostExit } from '@nx/devkit/internal';
import { Array, Cause, Config, ConfigProvider, Duration, Effect, Formatter, Layer, Logger, ManagedRuntime, Match, Option, type PlatformError, Predicate, References, Schema, Scope, type Sink, Stream, String, Struct, Tuple } from 'effect';
import { Toml } from 'effect/encoding';
import { ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';

// --- [TYPES] ---------------------------------------------------------------------------

type Run<R> = <A, E>(effect: Effect.Effect<A, E, R | NodeServices | Scope.Scope>) => Promise<A>;

// --- [MODELS] --------------------------------------------------------------------------

const Words = Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Words after -- of the run, appended after the configured arguments', $default: { $source: 'unparsed' }, hidden: true, 'x-priority': 'internal' });
const Folder = Schema.Struct({
    variable: Schema.String.annotate({ description: 'Environment variable naming the folder' }),
    home: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: "Path segments under the user's home folder the tool reads where the variable is unset, an unset variable without them naming no folder" }),
    segments: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Path segments under the folder' }),
});

// --- [ERRORS] --------------------------------------------------------------------------

class NxError extends Schema.TaggedError<NxError, { readonly brand: unique symbol }>()('NxError', {
    reason: Schema.TaggedUnion({
        Exited: { code: Schema.Int, stdout: Schema.String, stderr: Schema.String },
        Failed: { step: Schema.String },
        Invalid: { code: Schema.String },
        Unloaded: { tool: Schema.String },
        Unmatched: { input: Schema.Array(Schema.String), outputs: Schema.Array(Schema.String), tasks: Schema.Array(Schema.String) },
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of = (reason: NxError['reason'], subject: string) => (cause?: unknown) => NxError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message: [subject, String.noCase(reason._tag), labeled(Struct.omit(reason, ['_tag'])).join(', ')].filter(String.isNonEmpty).join(' ') });
}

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
    Match.value(error).pipe(
        Match.when(Match.instanceOf(AggregateCreateNodesError), (aggregate) => new AggregateCreateNodesError(aggregate.errors.map(Tuple.evolve([undefined, legible])), aggregate.partialResults)),
        Match.when(
            (each: unknown): each is Error => Predicate.isError(each) && Object.hasOwn(each, 'message') && Predicate.isString(each.message) && String.isNonEmpty(each.message),
            (each) => Array.match(Array.ensure(each.cause).filter(Predicate.isError), { onEmpty: () => each, onNonEmpty: (causes) => new Cause.UnknownError(each, [each.message, ...causes.map((cause) => Formatter.format(cause))].join(': ')) }),
        ),
        Match.when(Predicate.isError, (each) => new Cause.UnknownError(each, Predicate.isString(each.message) && String.isNonEmpty(each.message) ? each.message : (each.stack ?? Formatter.format(each)))),
        Match.orElse((each) => new Cause.UnknownError(each, Formatter.format(each))),
    );

const formatted = (value: unknown) => (Predicate.isString(value) ? value : Formatter.format(value));

const labeled = (fields: object): readonly string[] =>
    Object.entries(fields).flatMap(([label, value]: readonly [string, unknown]) => (value === true ? [String.noCase(label)] : Array.match(Array.ensure(value).filter(Predicate.isTruthy), { onEmpty: Array.empty, onNonEmpty: (items) => [`${String.noCase(label)}: ${items.map(formatted).join(' ')}`] })));

const reported = Logger.withConsoleLog(Logger.make(({ message, cause, fiber }) => [...Array.ensure<unknown>(message).map(formatted), labeled(fiber.getRef(References.CurrentLogAnnotations)).join(', '), ...(cause.reasons.length > 0 ? [Cause.pretty(cause)] : [])].filter(String.isNonEmpty).join(' ')));

const runner = <R>(services: Layer.Layer<R>): Run<R> => {
    const runtime = ManagedRuntime.make(Layer.mergeAll(services, hosted, Logger.layer([reported])));
    return <A, E>(effect: Effect.Effect<A, E, R | NodeServices | Scope.Scope>) => runtime.runPromise(effect.pipe(Effect.mapError(legible), Effect.scoped, Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv())));
};

const run = runner(Layer.empty);

const dried = (dryRun = false) => Effect.map(Config.Boolean('NX_DRY_RUN').pipe(Config.withDefault(false)), (stated) => dryRun || stated);

const executor = <S extends Schema.Decoder<unknown>, A>(options: S, body: (stated: S['Type'], context: ExecutorContext) => Effect.fn.Return<A, Error, NodeServices | Scope.Scope>) => {
    const stated = Effect.fnUntraced(body);
    return (raw: unknown, context: ExecutorContext) => run(Effect.flatMap(Schema.decodeUnknownEffect(options)(raw), (decoded) => stated(decoded, context)));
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

const located = ({ variable, home, segments = [] }: typeof Folder.Type) =>
    Config.map(Config.option(Config.String(variable)), (held) =>
        held.pipe(
            Option.orElse(() => Option.map(Option.fromUndefinedOr(home), (under) => join(homedir(), ...under))),
            Option.map((folder) => join(folder, ...segments)),
        ),
    );

const spawned = Effect.fnUntraced(function* (argv: Array.NonEmptyReadonlyArray<string>, { within = Duration.infinity, tee, ...options }: ChildProcess.CommandOptions & { readonly within?: Duration.Input | undefined; readonly tee?: Sink.Sink<unknown, Uint8Array, unknown, PlatformError.PlatformError> | undefined } = {}) {
    const [command, deadline] = [CommandLine.display(argv), Duration.fromInputUnsafe(within)];
    const bounded = Duration.isFinite(deadline);
    const handle = yield* ChildProcess.make(Array.headNonEmpty(argv), Array.tailNonEmpty(argv), { extendEnv: true, stdin: 'ignore', forceKillAfter: bounded ? '100 millis' : undefined, ...options, detached: bounded ? undefined : false });
    const printed = tee === undefined ? handle.stdout : Stream.tapSink(handle.stdout, tee);
    const [stdout, stderr, code] = yield* Effect.all([printed.pipe(Stream.decodeText, Stream.mkString), handle.stderr.pipe(Stream.decodeText, Stream.mkString), handle.exitCode], { concurrency: 'unbounded' }).pipe(
        Effect.timeoutOrElse({ duration: deadline, orElse: () => new Cause.TimeoutError(`${command} ran past ${Duration.format(deadline)}`) }),
    );
    return code === 0 ? stdout : yield* NxError.of({ _tag: 'Exited', code, stdout: tee === undefined ? stdout.trim() : '', stderr: stderr.trim() }, command)();
}, Effect.scoped);

const toml = (text: string, subject: string) => Effect.mapError(Effect.fromResult(Toml.parse(text)), (cause) => new Cause.UnknownError(cause, `${subject} does not read as TOML`));

const imported = <A>(specifier: string, from: string) => Effect.tryPromise({ try: (): Promise<A> => import(pathToFileURL(createRequire(from).resolve(specifier)).href), catch: (cause) => new Cause.UnknownError(cause, `${from} resolves no ${specifier}`) });

const request = <S extends Schema.Decoder<unknown>>(start: Effect.Effect<Worker | NodeChildProcess>, reply: S, failed: (cause: unknown) => NxError) =>
    Effect.acquireDisposable(start).pipe(
        Effect.flatMap((peer) => Effect.raceFirst(Effect.tryPromise({ try: (signal) => once(peer, 'message', { signal }), catch: failed }), Effect.flatMap(Effect.tryPromise({ try: (signal) => once(peer, 'exit', { signal }), catch: failed }), failed))),
        Effect.flatMap(([message]) => Schema.decodeUnknownEffect(reply)(message)),
        Effect.scoped,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { batched, dried, executor, Folder, imported, legible, located, NxError, request, type Run, run, runner, spawned, toml, Words };
