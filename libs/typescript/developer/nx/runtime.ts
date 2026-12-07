import * as NodeChildProcess from 'node:child_process';
import * as NodeServices from '@effect/platform-node/NodeServices';
import { emitPluginWorkerLog, killChildOnHostExit } from '@nx/devkit/internal';
import { spawn } from '@rasm/process/spawn';
import { Array, Cause, ConfigProvider, Effect, Formatter, Inspectable, Layer, Logger, ManagedRuntime, Match, Scope } from 'effect';
import { ChildProcessSpawner } from 'effect/process';

// --- [SERVICES] ------------------------------------------------------------------------

const trackedSpawner = Layer.effect(
    ChildProcessSpawner.ChildProcessSpawner,
    Effect.gen(function* () {
        const node = yield* ChildProcessSpawner.ChildProcessSpawner;
        return ChildProcessSpawner.make(
            Effect.fnUntraced(function* (command) {
                const handle = yield* node.spawn(command);
                const tracked = Object.assign(new NodeChildProcess.ChildProcess(), { pid: handle.pid });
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

const services = spawn.layer.pipe(Layer.provideMerge(trackedSpawner), Layer.provideMerge(Layer.merge(NodeServices.layer, logger)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const isList = (value: unknown): value is readonly unknown[] => Array.isArray(value);

const normalizeError = (error: unknown): Error =>
    Match.value(error).pipe(
        Match.when(isList, (errors) => new AggregateError(errors, errors.map((each) => (Error.isError(each) ? each.message : Formatter.format(each))).join('\n'))),
        Match.when(Error.isError, (caught) => caught),
        Match.orElse((other) => new Cause.UnknownError(other, Formatter.format(other))),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const managed = ManagedRuntime.make(services);

const runtime = Object.assign(<A, E>(effect: Effect.Effect<A, E, NodeServices.NodeServices | Scope.Scope>) => managed.runPromise(effect.pipe(Effect.mapError(normalizeError), Effect.scoped, Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()))), {
    layer: services,
    managed,
    normalizeError,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { runtime };
