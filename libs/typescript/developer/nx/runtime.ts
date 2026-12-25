import { ChildProcess } from 'node:child_process';
import { once } from 'node:events';
import { dirname } from 'node:path';
import process from 'node:process';
import { emitPluginWorkerLog, FileLock, killChildOnHostExit } from '@nx/devkit/internal';
import {
    Array,
    Cause,
    ConfigProvider,
    Context,
    Deferred,
    Effect,
    Fiber,
    FiberDiagnostics,
    FileSystem,
    Formatter,
    Inspectable,
    Latch,
    Layer,
    Logger,
    ManagedRuntime,
    Match,
    Option,
    PartitionedSemaphore,
    Pool,
    type Predicate,
    PubSub,
    Queue,
    RcRef,
    Record,
    References,
    type Scope,
    Semaphore,
    Stream,
    Supervisor,
    TxRef,
} from 'effect';
import { ChildProcessSpawner } from 'effect/process';

// --- [VALUES] --------------------------------------------------------------------------

const SIGNALS: readonly NodeJS.Signals[] = ['SIGINT', 'SIGTERM', 'SIGHUP'];
const QUIET = '5 seconds';
const PRIMITIVES: Record.ReadonlyRecord<string, Predicate.Predicate<unknown>> = {
    Deferred: Deferred.isDeferred,
    Latch: Latch.isLatch,
    PartitionedSemaphore: PartitionedSemaphore.isPartitionedSemaphore,
    Pool: Pool.isPool,
    PubSub: PubSub.isPubSub,
    Queue: Queue.isQueue,
    Semaphore: Semaphore.isSemaphore,
    Subscription: PubSub.isSubscription,
    TxRef: TxRef.isTxRef,
};

// --- [TYPES] ---------------------------------------------------------------------------

type NxRuntime = { readonly Services: Layer.Success<typeof services> | Scope.Scope };

class Cancellation extends Context.Service<Cancellation>()('@rasm/nx/runtime/Cancellation', { make: RcRef.make({ acquire: Effect.raceAllFirst(SIGNALS.map((name) => Effect.promise((signal) => once(process, name, { signal })).pipe(Effect.as(name)))).pipe(Effect.forkScoped({ startImmediately: true })) }) }) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const normalizeError = (error: unknown): Error =>
    Match.value(error).pipe(
        Match.when(
            (u: unknown): u is readonly unknown[] => Array.isArray(u),
            (errors) => new AggregateError(errors, errors.map((each) => (Error.isError(each) ? each.message : Formatter.format(each))).join('\n')),
        ),
        Match.when(Error.isError, (err) => err),
        Match.orElse((other) => new Cause.UnknownError(other, Formatter.format(other))),
    );

const describe = (state: FiberDiagnostics.FiberState): string => {
    const waits = Match.valueTags(state, {
        Running: () => 'runs',
        Pending: () => 'waits outside the program',
        Blocked: ({ blockedOn }) =>
            Array.match(
                (blockedOn instanceof Set ? [...blockedOn] : Array.ensure<unknown>(blockedOn)).flatMap((each) => (Fiber.isFiber(each) ? [`#${each.id}`] : Record.keys(Record.filter(PRIMITIVES, (isPrimitive) => isPrimitive(each))))),
                { onEmpty: () => 'waits inside the program', onNonEmpty: (awaited) => `waits for ${awaited.join(', ')}` },
            ),
    });
    return `#${state.fiber.id} ${Context.get(state.fiber.context, References.CurrentStackFrame)?.name ?? 'unnamed'}: ${waits}`;
};
const diagnostics = Effect.tap(FiberDiagnostics.make(), FiberDiagnostics.watch({ quietFor: QUIET, onStall: (states) => emitPluginWorkerLog('warn', states.map(describe).join('\n')) })).pipe(Effect.when(Effect.sync(() => process.env['NX_VERBOSE_LOGGING'] === 'true')));

// --- [COMPOSITION] ---------------------------------------------------------------------

const trackedSpawner = ChildProcessSpawner.ChildProcessSpawner.pipe(
    Effect.map((node) =>
        ChildProcessSpawner.make(
            Effect.fnUntraced(function* (command) {
                const handle = yield* node.spawn(command);
                const tracked = Object.assign(new ChildProcess(), { pid: handle.pid });
                yield* Effect.addFinalizer(() =>
                    Effect.sync(() => {
                        tracked.emit('exit');
                    }),
                );
                yield* Effect.sync(() => killChildOnHostExit(tracked));
                return handle;
            }),
        ),
    ),
    Layer.effect(ChildProcessSpawner.ChildProcessSpawner),
);

const logger = Logger.layer([
    Logger.make(({ logLevel, message }) => {
        Array.ensure(message).forEach((each) => emitPluginWorkerLog(logLevel === 'Warn' ? 'warn' : 'log', Inspectable.toStringUnknown(each)));
    }),
]);
const baseServices = Effect.promise(() => Promise.all([import('@effect/platform-node/NodeServices'), import('effect/http'), import('effect/crypto')])).pipe(
    Effect.map(([{ layer }, { FetchHttpClient }, { SecureRandom }]) => Layer.mergeAll(layer, logger, FetchHttpClient.layer, SecureRandom.layerWebCrypto)),
    Layer.unwrap,
);
const services = trackedSpawner.pipe(Layer.provideMerge(baseServices));

const managed = ManagedRuntime.make(Layer.merge(services, Layer.effect(Cancellation, Cancellation.make)));
const cancelled = Cancellation.use(RcRef.get).pipe(Effect.map((signal) => Effect.flatMap(Fiber.join(signal), (name) => new Cause.UnknownError(name, `task cancelled by ${name}`))));
const provide = <A, E>(effect: Effect.Effect<A, E, NxRuntime['Services']>) => managed.contextEffect.pipe(Effect.flatMap((context) => effect.pipe(Effect.mapError(normalizeError), Effect.scoped, Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()), Effect.provideContext(context))));
const batch = <A, E>(stream: Stream.Stream<A, E, Layer.Success<typeof services>>): ReadableStream<A> =>
    Stream.toReadableStream(
        managed.contextEffect.pipe(
            Effect.flatMap((context) =>
                Effect.all([cancelled, diagnostics]).pipe(
                    Effect.map(([signal, watching]) =>
                        stream.pipe(Stream.mapError(normalizeError), Stream.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()), Stream.provideService(Supervisor.Supervisor, Option.getOrUndefined(watching)), Stream.interruptWhen(signal), Stream.provideContext(context)),
                    ),
                    Effect.provideContext(context),
                ),
            ),
            Stream.unwrap,
        ),
    );
const run = <A, E>(effect: Effect.Effect<A, E, NxRuntime['Services']>) =>
    Effect.all([cancelled, diagnostics]).pipe(
        Effect.flatMap(([signal, watching]) => Effect.raceFirst(Option.match(watching, { onNone: () => provide(effect), onSome: (supervisor) => Effect.withSupervisor(provide(effect), supervisor) }), signal)),
        Effect.scoped,
        managed.runPromise,
    );
const NxRuntime = Object.assign(run, {
    layer: services,
    provide,
    batch,
    lock: Effect.fnUntraced(function* (path: string) {
        yield* FileSystem.FileSystem.use((fs) => fs.makeDirectory(dirname(path), { recursive: true }));
        const lock = new FileLock(path);
        const reported = Effect.logWarning(`waits for ${path}, which another task holds`).pipe(Effect.delay(QUIET), Effect.andThen(Effect.never));
        yield* Effect.uninterruptibleMask((restore) =>
            Effect.sync(() => lock.tryLock()).pipe(
                Effect.tap((isAcquired) => (isAcquired ? Effect.void : restore(Effect.promise(() => lock.wait())))),
                Effect.repeat({ until: (isAcquired) => isAcquired }),
                Effect.andThen(Effect.addFinalizer(() => Effect.sync(() => lock.unlock()))),
            ),
        ).pipe(Effect.raceFirst(reported));
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { NxRuntime };
