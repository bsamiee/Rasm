import { assert, it } from '@effect/vitest';
import { RpcError } from '@rasm/rpc/errors';
import { Telemetry } from '@rasm/rpc/middleware/telemetry';
import { Effect, Fiber, Layer, Metric, Schema, Stream } from 'effect';
import { Rpc, RpcGroup, RpcTest } from 'effect/rpc';
import { TestClock } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const Jobs = RpcGroup.make(Rpc.make('run'), Rpc.make('find', { error: RpcError }), Rpc.make('watch', { success: Schema.Int, stream: true })).middleware(Telemetry);

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'records each call until its response on the server and on the client, with the error of a failed call',
    Effect.fnUntraced(
        function* () {
            const handlers = Jobs.toLayer({ run: () => Effect.sleep('250 millis'), find: () => Effect.delay(RpcError.of({ _tag: 'NotFound' }, 'find'), '500 millis'), watch: () => Stream.make(1, 2).pipe(Stream.mapEffect((tick) => Effect.delay(Effect.succeed(tick), '1 second'))) });
            const client = Telemetry.client(yield* RpcTest.makeClient(Jobs).pipe(Effect.provide([handlers, Layer.succeed(Telemetry, Telemetry.server)])));
            const calls = yield* Effect.all([client.run(), Effect.exit(client.find()), Stream.runDrain(client.watch())], { concurrency: 'unbounded' }).pipe(Effect.forkChild);
            yield* TestClock.adjust('2 seconds');
            yield* Fiber.join(calls);
            assert.sameDeepMembers(
                (yield* Metric.snapshot).flatMap((entry) => (entry.type === 'Histogram' ? [{ id: entry.id, attributes: entry.attributes, count: entry.state.count, seconds: entry.state.sum }] : [])),
                ['rpc.server.call.duration', 'rpc.client.call.duration'].flatMap((id) => [
                    { id, attributes: { unit: 's', 'rpc.system.name': 'effect_rpc', 'rpc.method': 'run' }, count: 1, seconds: 0.25 },
                    { id, attributes: { unit: 's', 'rpc.system.name': 'effect_rpc', 'rpc.method': 'find', 'error.type': 'NotFound', 'rpc.status_code': '-32004' }, count: 1, seconds: 0.5 },
                    { id, attributes: { unit: 's', 'rpc.system.name': 'effect_rpc', 'rpc.method': 'watch' }, count: 1, seconds: 2 },
                ]),
            );
        },
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);
