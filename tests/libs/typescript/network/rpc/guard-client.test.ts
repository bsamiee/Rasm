import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { assert, layer } from '@effect/vitest';
import { RpcError } from '@rasm/rpc/errors';
import { guardClient } from '@rasm/rpc/guard-client';
import { Duplex } from '@rasm/rpc/transport/duplex';
import { Peers } from '@rasm/rpc/transport/peers';
import { Array, Context, Deferred, Duration, Effect, Function, Layer, Metric, Queue, Schedule, Schema, Stream } from 'effect';
import { HttpRouter, HttpServer } from 'effect/http';
import { NetAddress } from 'effect/net';
import { CircuitBreaker } from 'effect/persistence';
import { Rpc, RpcGroup, RpcSerialization, RpcTest } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { TestClock } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const Catalog = RpcGroup.make(Rpc.make('read', { success: Schema.String, error: RpcError }), Rpc.make('watch', { success: Schema.Int, error: RpcError, stream: true }));

const peerClient = Effect.gen(function* () {
    const listening = yield* Deferred.make<Peers<RpcGroup.Rpcs<typeof Catalog>>>();
    const routes = Peers.make(Catalog, { path: '/peers' }).pipe(
        Effect.flatMap((peers) => Deferred.succeed(listening, peers)),
        Layer.effectDiscard,
    );
    const { address } = Context.get(yield* HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layerTest), Layer.build), HttpServer.HttpServer);
    yield* Peers.serve(Catalog, { url: new URL('/peers', NetAddress.formatUrlUnsafe(address, 'ws')) }).pipe(Effect.provide(Socket.layerWebSocketConstructorGlobal), Effect.forkScoped);
    const { client } = yield* Effect.flatMap(Deferred.await(listening), (peers) => peers.waitFor(Function.constTrue));
    return client;
}).pipe(Effect.provide(RpcSerialization.layerJson));

const duplexClient = Effect.gen(function* () {
    const sent = new TransformStream<Uint8Array, Uint8Array>();
    const received = new TransformStream<Uint8Array, Uint8Array>();
    const connect = <Local extends Rpc.Any, Remote extends Rpc.Any>(local: RpcGroup.RpcGroup<Local>, remote: RpcGroup.RpcGroup<Remote>, end: Socket.InputTransformStream) =>
        Duplex.make({ local, remote, retryPolicy: Schedule.recurs(0) }).pipe(Effect.provideServiceEffect(Socket.Socket, Socket.fromTransformStream(Effect.succeed(end))));
    yield* connect(Catalog, RpcGroup.make(), { readable: sent.readable, writable: received.writable });
    const { client } = yield* connect(RpcGroup.make(), Catalog, { readable: received.readable, writable: sent.writable });
    return client;
}).pipe(Effect.provide(RpcSerialization.layerNdjson));

const outcome = Effect.match({ onFailure: ({ reason }: { readonly reason: { readonly _tag: string; readonly retryAfter?: Duration.Duration } }) => ({ _tag: reason._tag, retryAfter: reason.retryAfter }), onSuccess: Function.identity });

// --- [TESTS] ---------------------------------------------------------------------------

layer(CircuitBreaker.layer({ tripPolicy: CircuitBreaker.consecutive(1), openDuration: '5 seconds' }).pipe(Layer.provide(CircuitBreaker.layerStoreMemory())), { buildPerTest: true })((it) => {
    it.effect.each([
        { client: 'a peer that dialed in', made: peerClient, metrics: undefined },
        { client: 'a duplex connection', made: duplexClient, metrics: undefined },
        { client: 'RpcTest', made: RpcTest.makeClient(Catalog), metrics: {} },
    ])(
        'cuts the calls and streams of $client off after a failure, and counts each with the refused ones',
        Effect.fnUntraced(
            function* ({ made, metrics }) {
                const replies = yield* Queue.unbounded<Effect.Effect<readonly number[], RpcError>>();
                const failed = RpcError.of({ _tag: 'Unavailable' }, 'catalog');
                yield* Queue.offerAll(replies, [failed, failed, ...Array.makeBy(4, () => Effect.succeed([2, 5]))]);
                const reply = Effect.flatten(Queue.take(replies));
                const handlers = Catalog.toLayer({ read: () => Effect.map(reply, (values) => values.join()), watch: () => Stream.fromIterableEffect(reply) });
                const [client, breaker] = yield* Effect.all([Effect.provide(made, handlers), CircuitBreaker.CircuitBreaker]);
                const guarded = guardClient(Catalog, client, { metrics, circuitBreaker: { breaker } });
                const calls = Effect.all([outcome(guarded.read()), guarded.watch().pipe(Stream.runCollect, outcome)]);
                const first = yield* calls;
                const second = yield* calls;
                yield* TestClock.adjust('5 seconds');
                const [unavailable, refused] = [undefined, Duration.seconds(5)].map((retryAfter) => ({ _tag: 'Unavailable', retryAfter }));
                assert.deepStrictEqual<unknown>(
                    [first, second, yield* calls],
                    [
                        [unavailable, unavailable],
                        [refused, refused],
                        ['2,5', [2, 5]],
                    ],
                );
                assert.sameDeepMembers(
                    (yield* Metric.snapshot).flatMap((entry) => (entry.type === 'Histogram' && entry.id === 'rpc.client.call.duration' ? [{ method: entry.attributes?.['rpc.method'], error: entry.attributes?.['error.type'], count: entry.state.count }] : [])),
                    ['read', 'watch'].flatMap((method) => [
                        { method, error: 'Unavailable', count: 2 },
                        { method, error: undefined, count: 1 },
                    ]),
                );
            },
            (run) => Effect.provideService(run, Metric.MetricRegistry, new Map()),
        ),
    );
});
