import { ChildProcess } from 'node:child_process';
import { once } from 'node:events';
import { dirname } from 'node:path';
import process from 'node:process';
import { emitPluginWorkerLog, FileLock, killChildOnHostExit } from '@nx/devkit/internal';
import { fiberWaits } from '@rasm/telemetry/fiber-waits';
import { Array, Cause, ConfigProvider, Context, Effect, Fiber, FiberDiagnostics, FileSystem, Formatter, Inspectable, Layer, Logger, LogLevel, ManagedRuntime, Match, Option, RcRef, References, type Scope, Stream, String, Supervisor } from 'effect';
import { ChildProcessSpawner } from 'effect/process';

// --- [VALUES] --------------------------------------------------------------------------

const QUIET = '5 seconds';
const SIGNALS: readonly NodeJS.Signals[] = ['SIGINT', 'SIGTERM', 'SIGHUP'];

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
                fiberWaits(blockedOn, (id) => `#${id}`),
                { onEmpty: () => 'waits inside the program', onNonEmpty: (targets) => `waits for ${targets.join(', ')}` },
            ),
    });
    return `#${state.fiber.id} ${state.fiber.getRef(References.CurrentStackFrame)?.name ?? 'unnamed'}: ${waits}`;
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
    Logger.make(({ logLevel, message, cause }) => {
        const channel = logLevel === 'Warn' ? 'warn' : 'log';
        const lines = Array.ensure(message).map((each) => Inspectable.toStringUnknown(each));
        emitPluginWorkerLog(LogLevel.isGreaterThanOrEqualTo(logLevel, 'Error') ? 'error' : channel, [...lines, Cause.pretty(cause)].filter(String.isNonEmpty).join('\n'));
    }),
]);

const baseServices = Effect.promise(() => Promise.all([import('@effect/platform-node/NodeServices'), import('effect/http'), import('effect/crypto')])).pipe(
    Effect.map(([{ layer }, { FetchHttpClient }, { SecureRandom }]) => Layer.mergeAll(layer, logger, FetchHttpClient.layer, SecureRandom.layerWebCrypto)),
    Layer.unwrap,
);

const services = trackedSpawner.pipe(Layer.provideMerge(baseServices));

const managed = ManagedRuntime.make(Layer.merge(services, Layer.effect(Cancellation, Cancellation.make)));

const execution = Effect.gen(function* () {
    const signal = yield* Cancellation.use(RcRef.get);
    const cancelled = Effect.flatMap(Fiber.join(signal), (name) => new Cause.UnknownError(name, `task cancelled by ${name}`));
    return { cancelled, watching: yield* diagnostics };
});

const task = <A, E>(effect: Effect.Effect<A, E, NxRuntime['Services']>) => effect.pipe(Effect.mapError(normalizeError), Effect.scoped, Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()));

const batch = <A, E>(stream: Stream.Stream<A, E, Layer.Success<typeof services>>): ReadableStream<A> =>
    Stream.toReadableStream(
        Effect.gen(function* () {
            const context = Context.add(yield* managed.contextEffect, ConfigProvider.ConfigProvider, ConfigProvider.fromEnv());
            const { cancelled, watching } = yield* Effect.provideContext(execution, context);
            const tasks = stream.pipe(Stream.mapError(normalizeError), Stream.interruptWhen(cancelled));
            return Stream.provideContext(Option.match(watching, { onNone: () => tasks, onSome: (supervisor) => Stream.provide(tasks, Supervisor.layer(supervisor)) }), context);
        }).pipe(Stream.unwrap),
    );

const run = <A, E>(effect: Effect.Effect<A, E, NxRuntime['Services']>) =>
    Effect.gen(function* () {
        const { cancelled, watching } = yield* execution;
        const work = task(effect);
        return yield* Effect.raceFirst(Option.match(watching, { onNone: () => work, onSome: (supervisor) => Effect.withSupervisor(work, supervisor) }), cancelled);
    }).pipe(Effect.scoped, managed.runPromise);

const NxRuntime = Object.assign(run, {
    layer: services,
    provide: <A, E>(effect: Effect.Effect<A, E, NxRuntime['Services']>) => Effect.flatMap(managed.contextEffect, (context) => Effect.provideContext(task(effect), context)),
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
