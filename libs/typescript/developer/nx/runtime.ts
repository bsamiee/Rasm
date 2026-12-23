import { ChildProcess } from 'node:child_process';
import { once } from 'node:events';
import { dirname } from 'node:path';
import process from 'node:process';
import { emitPluginWorkerLog, FileLock, killChildOnHostExit } from '@nx/devkit/internal';
import { spawn } from '@rasm/process/child/spawn';
import { Array, Cause, ConfigProvider, Effect, FileSystem, Formatter, Inspectable, Layer, Logger, ManagedRuntime, Match, Scope, Stream } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { FetchHttpClient } from 'effect/http';
import { ChildProcessSpawner } from 'effect/process';

// --- [VALUES] --------------------------------------------------------------------------

const SIGNALS: readonly NodeJS.Signals[] = ['SIGINT', 'SIGTERM', 'SIGHUP'];

// --- [TYPES] ---------------------------------------------------------------------------

type Runtime = { readonly Services: Layer.Success<typeof services> | Scope.Scope };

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

const cancellation = Effect.raceAllFirst(SIGNALS.map((name) => Effect.promise((signal) => once(process, name, { signal })).pipe(Effect.andThen(new Cause.UnknownError(name, `task cancelled by ${name}`)))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const trackedSpawner = ChildProcessSpawner.ChildProcessSpawner.pipe(
    Effect.map((node) =>
        ChildProcessSpawner.make(
            Effect.fnUntraced(function* (command) {
                const handle = yield* node.spawn(command);
                const tracked = Object.assign(new ChildProcess(), { pid: handle.pid });
                yield* Scope.addFinalizer(
                    yield* Effect.scope,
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
const nodeServices = Effect.promise(() => import('@effect/platform-node/NodeServices')).pipe(
    Effect.map(({ layer }) => layer),
    Layer.unwrap,
);
const services = spawn.layer.pipe(Layer.provideMerge(trackedSpawner), Layer.provideMerge(Layer.mergeAll(nodeServices, logger, FetchHttpClient.layer, SecureRandom.layerWebCrypto)));

const managed = ManagedRuntime.make(services);
const provide = <A, E>(effect: Effect.Effect<A, E, Runtime['Services']>) => managed.contextEffect.pipe(Effect.flatMap((context) => effect.pipe(Effect.mapError(normalizeError), Effect.scoped, Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()), Effect.provideContext(context))));
const batch = <A, E>(stream: Stream.Stream<A, E, Layer.Success<typeof services>>): ReadableStream<A> =>
    Stream.toReadableStream(
        managed.contextEffect.pipe(
            Effect.map((context) => stream.pipe(Stream.mapError(normalizeError), Stream.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()), Stream.provideContext(context))),
            Stream.unwrap,
            Stream.interruptWhen(cancellation),
        ),
    );
const Runtime = Object.assign(<A, E>(effect: Effect.Effect<A, E, Runtime['Services']>) => provide(effect).pipe(Effect.raceFirst(cancellation), Effect.runPromise), {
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
