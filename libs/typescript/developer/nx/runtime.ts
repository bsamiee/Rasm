import { ChildProcess } from 'node:child_process';
import { once } from 'node:events';
import process from 'node:process';
import { emitPluginWorkerLog, killChildOnHostExit } from '@nx/devkit/internal';
import { spawn } from '@rasm/process/child/spawn';
import { Array, Cause, ConfigProvider, Effect, Formatter, Inspectable, Layer, Logger, ManagedRuntime, Match, Scope, Stream } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { FetchHttpClient } from 'effect/http';
import { ChildProcessSpawner } from 'effect/process';
import { NxError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIGNALS: readonly NodeJS.Signals[] = ['SIGINT', 'SIGTERM', 'SIGHUP'];

// --- [SERVICES] ------------------------------------------------------------------------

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

// Effect aborts each pending Node subscription when the run or another signal wins.
const cancellation = Effect.raceAllFirst(
    SIGNALS.map((name) => Effect.promise((signal) => once(process, name, { signal })).pipe(Effect.andThen(Effect.fail(NxError.of({ _tag: 'Refused', detail: 'task cancelled' }, name))))),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const managed = ManagedRuntime.make(services);
type Runtime = { readonly Services: Layer.Success<typeof services> | Scope.Scope };
const provide = <A, E>(effect: Effect.Effect<A, E, Runtime['Services']>) => managed.contextEffect.pipe(Effect.flatMap((context) => effect.pipe(Effect.mapError(normalizeError), Effect.scoped, Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()), Effect.provideContext(context))));
const batch = <A, E>(stream: Stream.Stream<A, E, Layer.Success<typeof services>>): ReadableStream<A> =>
    Stream.toReadableStream(
        managed.contextEffect.pipe(
            Effect.map((context) => stream.pipe(Stream.mapError(normalizeError), Stream.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()), Stream.provideContext(context))),
            Stream.unwrap,
            Stream.interruptWhen(cancellation),
        ),
    );
const Runtime = Object.assign(
    <A, E>(effect: Effect.Effect<A, E, Runtime['Services']>) => provide(effect).pipe(Effect.raceFirst(cancellation), Effect.runPromise),
    { layer: services, provide, batch, normalizeError },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Runtime };
