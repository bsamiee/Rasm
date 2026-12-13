import { ChildProcess } from 'node:child_process';
import { emitPluginWorkerLog, killChildOnHostExit } from '@nx/devkit/internal';
import { spawn } from '@rasm/process/child/spawn';
import { Array, Cause, ConfigProvider, Effect, Formatter, Inspectable, Layer, Logger, ManagedRuntime, Match, Scope } from 'effect';
import { FetchHttpClient } from 'effect/http';
import { ChildProcessSpawner } from 'effect/process';

// --- [SERVICES] ------------------------------------------------------------------------

const trackedSpawner = Layer.effect(
    ChildProcessSpawner.ChildProcessSpawner,
    Effect.gen(function* () {
        const node = yield* ChildProcessSpawner.ChildProcessSpawner;
        return ChildProcessSpawner.make(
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
        );
    }),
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
const services = spawn.layer.pipe(Layer.provideMerge(trackedSpawner), Layer.provideMerge(Layer.mergeAll(nodeServices, logger, FetchHttpClient.layer)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const normalizeError = (error: unknown): Error =>
    Match.value(error).pipe(
        Match.when(
            (value: unknown) => Array.isArray(value),
            (errors) => new AggregateError(errors, errors.map((each) => (Error.isError(each) ? each.message : Formatter.format(each))).join('\n')),
        ),
        Match.when(Error.isError, (caught) => caught),
        Match.orElse((other) => new Cause.UnknownError(other, Formatter.format(other))),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const managed = ManagedRuntime.make(services);

type Runtime = { readonly Services: Layer.Success<typeof services> | Scope.Scope };

const provide = <A, E>(effect: Effect.Effect<A, E, Runtime['Services']>) => managed.contextEffect.pipe(Effect.flatMap((context) => effect.pipe(Effect.mapError(normalizeError), Effect.scoped, Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()), Effect.provideContext(context))));

const Runtime = Object.assign(<A, E>(effect: Effect.Effect<A, E, Runtime['Services']>) => effect.pipe(provide, Effect.runPromise), { layer: services, provide, normalizeError });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Runtime };
