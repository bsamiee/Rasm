import process from 'node:process';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeStdio';
import { ChildProcessTransport } from '@rasm/rpc/transport/child-process';
import { Duplex } from '@rasm/rpc/transport/duplex';
import { Console, Deferred, Effect, Layer, Schedule, Schema } from 'effect';
import { Rpc, RpcGroup, RpcSerialization } from 'effect/rpc';

// --- [TYPES] ---------------------------------------------------------------------------

const Child = RpcGroup.make(Rpc.make('pid', { success: Schema.Int }), Rpc.make('crash'));

// --- [COMPOSITION] ---------------------------------------------------------------------

const serve = Effect.gen(function* () {
    const crashed = yield* Deferred.make<never, string>();
    const handlers = Child.toLayer({ pid: () => Effect.as(Effect.log('pid asked'), process.pid), crash: () => Console.error('disk full').pipe(Effect.andThen(Deferred.fail(crashed, 'disk full')), Effect.andThen(Effect.never)) });
    const { closed } = yield* Duplex.make({ local: Child, remote: RpcGroup.make(), retryPolicy: Schedule.recurs(0) }).pipe(Effect.provide(handlers));
    yield* Effect.raceFirst(closed, Deferred.await(crashed));
}).pipe(Effect.scoped, Effect.provide([Layer.provide(ChildProcessTransport.layerStdio, layer), RpcSerialization.layerNdjson]));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

if (import.meta.main) {
    runMain(serve, { disableErrorReporting: true });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Child };
