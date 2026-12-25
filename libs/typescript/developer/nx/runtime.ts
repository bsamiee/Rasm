import { ChildProcess } from 'node:child_process';
import { once } from 'node:events';
import { dirname } from 'node:path';
import process from 'node:process';
import { emitPluginWorkerLog, FileLock, killChildOnHostExit } from '@nx/devkit/internal';
import { Array, Cause, ConfigProvider, Context, Effect, Fiber, FileSystem, Formatter, Inspectable, Layer, Logger, ManagedRuntime, Match, RcRef, type Scope, Stream } from 'effect';
import { ChildProcessSpawner } from 'effect/process';

// --- [VALUES] --------------------------------------------------------------------------

const SIGNALS: readonly NodeJS.Signals[] = ['SIGINT', 'SIGTERM', 'SIGHUP'];

// --- [TYPES] ---------------------------------------------------------------------------

type Runtime = { readonly Services: Layer.Success<typeof services> | Scope.Scope };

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
const provide = <A, E>(effect: Effect.Effect<A, E, Runtime['Services']>) => managed.contextEffect.pipe(Effect.flatMap((context) => effect.pipe(Effect.mapError(normalizeError), Effect.scoped, Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()), Effect.provideContext(context))));
const batch = <A, E>(stream: Stream.Stream<A, E, Layer.Success<typeof services>>): ReadableStream<A> =>
    Stream.toReadableStream(
        managed.contextEffect.pipe(
            Effect.flatMap((context) =>
                cancelled.pipe(
                    Effect.map((signal) => stream.pipe(Stream.mapError(normalizeError), Stream.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()), Stream.interruptWhen(signal), Stream.provideContext(context))),
                    Effect.provideContext(context),
                ),
            ),
            Stream.unwrap,
        ),
    );
const Runtime = Object.assign(<A, E>(effect: Effect.Effect<A, E, Runtime['Services']>) => managed.runPromise(Effect.scoped(Effect.flatMap(cancelled, (signal) => Effect.raceFirst(provide(effect), signal)))), {
    layer: services,
    provide,
    batch,
    hold: Effect.fnUntraced(function* (path: string) {
        yield* FileSystem.FileSystem.use((fs) => fs.makeDirectory(dirname(path), { recursive: true }));
        const lock = new FileLock(path);
        yield* Effect.uninterruptibleMask((restore) =>
            Effect.sync(() => lock.tryLock()).pipe(
                Effect.tap((held) => (held ? Effect.void : restore(Effect.promise(() => lock.wait())))),
                Effect.repeat({ until: (held) => held }),
                Effect.andThen(Effect.addFinalizer(() => Effect.sync(() => lock.unlock()))),
            ),
        );
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Runtime };
