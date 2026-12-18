import { assert, describe, it } from '@effect/vitest';
import { RpcError } from '@rasm/rpc/errors';
import { Telemetry } from '@rasm/rpc/middleware/telemetry';
import { Effect, Layer, Metric, Schema } from 'effect';
import { Rpc, RpcGroup, RpcMiddleware, RpcTest } from 'effect/rpc';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Telemetry, () => {
    it.effect(
        'records client request and server execution histograms, tagging server application failures',
        Effect.fnUntraced(
            function* () {
                const Group = RpcGroup.make(Rpc.make('hello', { success: Schema.String }), Rpc.make('missing', { error: RpcError })).middleware(Telemetry);
                const handlers = Group.toLayer({ hello: () => Effect.succeed('world'), missing: () => RpcError.of({ _tag: 'NotFound', resource: 'doc/1' }, 'missing') });
                const client = yield* RpcTest.makeClient(Group).pipe(Effect.provide([handlers, Layer.succeed(Telemetry, Telemetry.server), RpcMiddleware.layerClient(Telemetry, Telemetry.client)]));
                assert.strictEqual(yield* client.hello(), 'world');
                yield* Effect.flip(client.missing());
                const snapshot = yield* Metric.snapshot;
                assert.sameDeepMembers(
                    snapshot.flatMap((entry) => (entry.type === 'Histogram' && entry.id.startsWith('rpc.') ? [{ id: entry.id, attributes: entry.attributes, count: entry.state.count }] : [])),
                    [
                        { id: 'rpc.server.call.duration', attributes: { 'rpc.system.name': 'effect_rpc', 'rpc.method': 'hello' }, count: 1 },
                        { id: 'rpc.client.call.duration', attributes: { 'rpc.system.name': 'effect_rpc', 'rpc.method': 'hello' }, count: 1 },
                        { id: 'rpc.server.call.duration', attributes: { 'rpc.system.name': 'effect_rpc', 'rpc.method': 'missing', 'error.type': 'NotFound', 'rpc.status_code': '-32004' }, count: 1 },
                        { id: 'rpc.client.call.duration', attributes: { 'rpc.system.name': 'effect_rpc', 'rpc.method': 'missing' }, count: 1 },
                    ],
                );
            },
            Effect.scoped,
            Effect.provideService(Metric.MetricRegistry, new Map()),
        ),
    );
});
