import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { layerNet } from '@effect/platform-node/NodeSocket';
import { make } from '@effect/platform-node/NodeSocketServer';
import { assert, layer } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { RpcError } from '@rasm/rpc/errors';
import { RpcMetrics } from '@rasm/rpc/middleware/metrics';
import { Duplex } from '@rasm/rpc/transport/duplex';
import { PeerRegistry } from '@rasm/rpc/transport/peer-registry';
import { withCircuitBreaker } from '@rasm/rpc/with-circuit-breaker';
import { Array, Context, Deferred, Duration, Effect, Function, Layer, Metric, Queue, Schedule, Schema, Stream } from 'effect';
import { HttpRouter, HttpServer } from 'effect/http';
import { NetAddress } from 'effect/net';
import { CircuitBreaker } from 'effect/persistence';
import { Rpc, RpcClient, type RpcClientError, RpcGroup, RpcSerialization, RpcServer, RpcTest } from 'effect/rpc';
import { Socket, SocketServer } from 'effect/socket';
import { TestClock } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const Catalog = RpcGroup.make(Rpc.make('read', { success: Schema.String, error: RpcError }), Rpc.make('write', { success: Schema.String, error: RpcError }), Rpc.make('watch', { success: Schema.Int, error: RpcError, stream: true }));

const connect = Effect.fnUntraced(function* <Rpcs extends Rpc.Any>(group: RpcGroup.RpcGroup<Rpcs>) {
    const server = yield* make({ port: 0, host: '127.0.0.1' });
    assertTrue(NetAddress.isInetAddress(server.address));
    yield* RpcServer.layer(group, { disableFatalDefects: true }).pipe(Layer.provide(RpcServer.layerProtocolSocketServer), Layer.provide(Layer.succeed(SocketServer.SocketServer, server)), Layer.build);
    return yield* RpcClient.layerProtocolSocket({ pingInterval: Duration.infinity }).pipe(Layer.provide(layerNet({ host: '127.0.0.1', port: server.address.port })), Layer.build);
}, Effect.provide(RpcSerialization.layerNdjson));

const peerClient = Effect.gen(function* () {
    const listening = yield* Deferred.make<PeerRegistry<RpcGroup.Rpcs<typeof Catalog>>>();
    const routes = PeerRegistry.make(Catalog, { path: '/peers' }).pipe(
        Effect.flatMap((peers) => Deferred.succeed(listening, peers)),
        Layer.effectDiscard,
    );
    const { address } = Context.get(yield* HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layerTest), Layer.build), HttpServer.HttpServer);
    yield* PeerRegistry.dial(Catalog, { url: new URL('/peers', NetAddress.formatUrlUnsafe(address, 'ws')) }).pipe(Effect.provide(Socket.layerWebSocketConstructorGlobal), Effect.forkScoped);
    const { client } = yield* Effect.flatMap(Deferred.await(listening), (peers) => peers.waitFor(Function.constTrue));
    return client;
}).pipe(Effect.provide(RpcSerialization.layerJson));

const duplexClient = Effect.gen(function* () {
    const sent = new TransformStream<Uint8Array, Uint8Array>();
    const received = new TransformStream<Uint8Array, Uint8Array>();
    const join = <Local extends Rpc.Any, Remote extends Rpc.Any>(local: RpcGroup.RpcGroup<Local>, remote: RpcGroup.RpcGroup<Remote>, end: Socket.InputTransformStream) =>
        Duplex.make({ local, remote, retryPolicy: Schedule.recurs(0) }).pipe(Effect.provideServiceEffect(Socket.Socket, Socket.fromTransformStream(Effect.succeed(end))));
    yield* join(Catalog, RpcGroup.make(), { readable: sent.readable, writable: received.writable });
    const { client } = yield* join(RpcGroup.make(), Catalog, { readable: received.readable, writable: sent.writable });
    return client;
}).pipe(Effect.provide(RpcSerialization.layerNdjson));

const unavailable = RpcError.of({ _tag: 'Unavailable' }, 'catalog');

const answering = Effect.fnUntraced(function* ({ replies = [], streams = [], key }: { readonly replies?: readonly Effect.Effect<string, RpcError>[]; readonly streams?: readonly Stream.Stream<number, RpcError>[]; readonly key?: ((method: string) => string) | undefined }) {
    const [unary, streaming] = yield* Effect.all([Queue.unbounded<(typeof replies)[number]>(), Queue.unbounded<(typeof streams)[number]>()]);
    yield* Effect.all([Queue.offerAll(unary, replies), Queue.offerAll(streaming, streams)]);
    const reply = () => Effect.flatten(Queue.take(unary));
    const handlers = Catalog.toLayer({ read: reply, write: reply, watch: () => Stream.unwrap(Queue.take(streaming)) });
    const [breaker, protocol] = yield* Effect.all([CircuitBreaker.CircuitBreaker, Catalog.pipe(connect, Effect.provide(handlers))]);
    const client = yield* Catalog.pipe(RpcClient.make, Effect.provide(protocol));
    return RpcMetrics.measure(withCircuitBreaker(Catalog, client, { breaker, key }));
});

const outcome = Effect.match({ onFailure: ({ reason }: RpcError | RpcClientError.RpcClientError) => ({ _tag: reason._tag, ...('retryAfter' in reason && { retryAfter: reason.retryAfter }) }), onSuccess: Function.identity });

// --- [TESTS] ---------------------------------------------------------------------------

layer(CircuitBreaker.layer({ tripPolicy: CircuitBreaker.consecutive(1), openDuration: '5 seconds' }).pipe(Layer.provide(CircuitBreaker.layerStoreMemory())), { buildPerTest: true })((it) => {
    it.effect.each([
        { failure: 'Unavailable', reply: unavailable, refusedFor: Duration.seconds(5) },
        { failure: 'Unavailable with a longer retry delay', reply: RpcError.of({ _tag: 'Unavailable', retryAfter: Duration.seconds(8) }, 'catalog'), refusedFor: Duration.seconds(8) },
        { failure: 'DeadlineExceeded', reply: RpcError.of({ _tag: 'DeadlineExceeded', duration: Duration.seconds(1) }, 'catalog'), refusedFor: Duration.seconds(5) },
        { failure: 'a defect', reply: Effect.die('handler died'), refusedFor: Duration.seconds(5) },
        { failure: 'NotFound', reply: RpcError.of({ _tag: 'NotFound' }, 'catalog'), refusedFor: undefined },
        { failure: 'Unauthorized', reply: RpcError.of({ _tag: 'Unauthorized' }, 'catalog'), refusedFor: undefined },
        { failure: 'RateLimited', reply: RpcError.of({ _tag: 'RateLimited', retryAfter: Duration.seconds(1) }, 'catalog'), refusedFor: undefined },
    ])(
        'refuses the call after $failure for $refusedFor',
        Effect.fnUntraced(function* ({ reply, refusedFor }) {
            const client = yield* answering({ replies: [reply, Effect.succeed('served')] });
            yield* Effect.exit(client.read());
            assert.deepStrictEqual(yield* outcome(client.read()), refusedFor === undefined ? 'served' : { _tag: 'Unavailable', retryAfter: refusedFor });
        }),
    );

    it.effect(
        'refuses calls for the rest of the open time, then lets one through',
        Effect.fnUntraced(function* () {
            const client = yield* answering({ replies: [unavailable, Effect.succeed('served')] });
            yield* Effect.flip(client.read());
            yield* TestClock.adjust('4999 millis');
            assert.deepStrictEqual(yield* outcome(client.read()), { _tag: 'Unavailable', retryAfter: Duration.millis(1) });
            yield* TestClock.adjust('1 millis');
            assert.strictEqual(yield* client.read(), 'served');
        }),
    );

    it.effect(
        'opens again for the delay a rate-limited probe asks for',
        Effect.fnUntraced(function* () {
            const client = yield* answering({ replies: [unavailable, RpcError.of({ _tag: 'RateLimited', retryAfter: Duration.seconds(20) }, 'catalog')] });
            yield* Effect.flip(client.read());
            yield* TestClock.adjust('5 seconds');
            yield* Effect.flip(client.read());
            assert.deepStrictEqual(yield* outcome(client.read()), { _tag: 'Unavailable', retryAfter: Duration.seconds(20) });
        }),
    );

    it.effect.each([
        { circuits: 'its own circuit', key: undefined, refusedFor: undefined },
        { circuits: 'one shared circuit', key: Function.constant('catalog'), refusedFor: Duration.seconds(5) },
    ])(
        'gives each method $circuits',
        Effect.fnUntraced(function* ({ key, refusedFor }) {
            const client = yield* answering({ replies: [unavailable, Effect.succeed('served')], key });
            yield* Effect.flip(client.read());
            assert.deepStrictEqual(yield* outcome(client.write()), refusedFor === undefined ? 'served' : { _tag: 'Unavailable', retryAfter: refusedFor });
        }),
    );

    it.effect.each([
        { stream: 'fails before its first element', first: Stream.fail(unavailable), refusedFor: Duration.seconds(5) },
        { stream: 'fails after its first element', first: Stream.concat(Stream.make(1), Stream.fail(unavailable)), refusedFor: undefined },
        { stream: 'ends without an element', first: Stream.empty, refusedFor: undefined },
    ])(
        'refuses the next stream for $refusedFor once a stream $stream',
        Effect.fnUntraced(function* ({ first, refusedFor }) {
            const client = yield* answering({ streams: [first, Stream.make(2, 5)] });
            yield* client.watch().pipe(Stream.runDrain, Effect.exit);
            assert.deepStrictEqual(yield* client.watch().pipe(Stream.runCollect, outcome), refusedFor === undefined ? [2, 5] : { _tag: 'Unavailable', retryAfter: refusedFor });
        }),
    );

    it.effect(
        'passes on every element of a stream',
        Effect.fnUntraced(function* () {
            const client = yield* answering({ streams: [Stream.concat(Stream.make(2, 5), Stream.make(7))] });
            assert.deepStrictEqual(yield* Stream.runCollect(client.watch()), [2, 5, 7]);
        }),
    );

    it.effect.each([
        { client: 'a peer that dialed in', made: peerClient },
        { client: 'a duplex connection', made: duplexClient },
        { client: 'RpcTest', made: RpcTest.makeClient(Catalog) },
    ])(
        'cuts the calls and streams of $client off after a failure, and counts each with the refused ones',
        Effect.fnUntraced(
            function* ({ made }) {
                const replies = yield* Queue.unbounded<Effect.Effect<readonly number[], RpcError>>();
                yield* Queue.offerAll(replies, [unavailable, unavailable, ...Array.makeBy(4, () => Effect.succeed([2, 5]))]);
                const reply = Effect.flatten(Queue.take(replies));
                const read = () => Effect.map(reply, (values) => values.join());
                const handlers = Catalog.toLayer({ read, write: read, watch: () => Stream.fromIterableEffect(reply) });
                const [client, breaker] = yield* Effect.all([Effect.provide(made, handlers), CircuitBreaker.CircuitBreaker]);
                const guarded = RpcMetrics.measure(withCircuitBreaker(Catalog, client, { breaker }));
                const calls = Effect.all([outcome(guarded.read()), guarded.watch().pipe(Stream.runCollect, outcome)]);
                const first = yield* calls;
                const second = yield* calls;
                yield* TestClock.adjust('5 seconds');
                const refused = { _tag: 'Unavailable', retryAfter: Duration.seconds(5) };
                assert.deepStrictEqual<unknown>(
                    [first, second, yield* calls],
                    [
                        [{ _tag: 'Unavailable' }, { _tag: 'Unavailable' }],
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

    it.effect(
        'cuts off and measures a stream read as a queue by how the stream ends',
        Effect.fnUntraced(
            function* () {
                const client = yield* answering({ streams: [Stream.concat(Stream.make(2, 5), Stream.make(7)), Stream.fail(unavailable)] });
                const read = Effect.flatMap(client.watch(undefined, { asQueue: true }), (queue) => outcome(Stream.runCollect(Stream.fromQueue(queue)))).pipe(Effect.scoped);
                assert.deepStrictEqual(yield* read, [2, 5, 7]);
                assert.propertyVal(yield* read, '_tag', 'Unavailable');
                assert.deepStrictEqual(yield* read, { _tag: 'Unavailable', retryAfter: Duration.seconds(5) });
                assert.sameDeepMembers(
                    (yield* Metric.snapshot).flatMap((entry) => (entry.type === 'Histogram' && entry.id === 'rpc.client.call.duration' ? [{ error: entry.attributes?.['error.type'], count: entry.state.count }] : [])),
                    [
                        { error: undefined, count: 1 },
                        { error: 'Unavailable', count: 2 },
                    ],
                );
            },
            Effect.provideService(Metric.MetricRegistry, new Map()),
        ),
    );
});
