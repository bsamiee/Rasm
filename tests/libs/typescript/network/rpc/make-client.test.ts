import { layerNet } from '@effect/platform-node/NodeSocket';
import { make } from '@effect/platform-node/NodeSocketServer';
import { assert, layer } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { RpcError } from '@rasm/rpc/errors';
import { makeClient } from '@rasm/rpc/make-client';
import { Duration, Effect, Function, Layer, Metric, Queue, Schema, Stream } from 'effect';
import { NetAddress } from 'effect/net';
import { CircuitBreaker } from 'effect/persistence';
import { Rpc, RpcClient, RpcGroup, RpcSerialization, RpcServer } from 'effect/rpc';
import { SocketServer } from 'effect/socket';
import { TestClock } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const Catalog = RpcGroup.make(Rpc.make('read', { success: Schema.String, error: RpcError }), Rpc.make('write', { success: Schema.String, error: RpcError }), Rpc.make('watch', { success: Schema.Int, error: RpcError, stream: true }));

const connect = Effect.fnUntraced(function* <Rpcs extends Rpc.Any>(group: RpcGroup.RpcGroup<Rpcs>) {
    const server = yield* make({ port: 0, host: '127.0.0.1' });
    assertTrue(NetAddress.isInetAddress(server.address));
    yield* RpcServer.layer(group, { disableFatalDefects: true }).pipe(Layer.provide(RpcServer.layerProtocolSocketServer), Layer.provide(Layer.succeed(SocketServer.SocketServer, server)), Layer.build);
    return yield* RpcClient.layerProtocolSocket({ pingInterval: Duration.infinity }).pipe(Layer.provide(layerNet({ host: '127.0.0.1', port: server.address.port })), Layer.build);
}, Effect.provide(RpcSerialization.layerNdjson));

const unavailable = RpcError.of({ _tag: 'Unavailable' }, 'catalog');

const answering = Effect.fnUntraced(function* ({ replies = [], streams = [], key }: { readonly replies?: readonly Effect.Effect<string, RpcError>[]; readonly streams?: readonly Stream.Stream<number, RpcError>[]; readonly key?: ((method: string) => string) | undefined }) {
    const [unary, streaming] = yield* Effect.all([Queue.unbounded<(typeof replies)[number]>(), Queue.unbounded<(typeof streams)[number]>()]);
    yield* Effect.all([Queue.offerAll(unary, replies), Queue.offerAll(streaming, streams)]);
    const reply = () => Effect.flatten(Queue.take(unary));
    const handlers = Catalog.toLayer({ read: reply, write: reply, watch: () => Stream.unwrap(Queue.take(streaming)) });
    const [breaker, protocol] = yield* Effect.all([CircuitBreaker.CircuitBreaker, Catalog.pipe(connect, Effect.provide(handlers))]);
    return yield* makeClient(Catalog, { circuitBreaker: { breaker, key } }).pipe(Effect.provide(protocol));
});

const outcome = Effect.match({ onFailure: ({ reason }: Effect.Error<ReturnType<Effect.Success<ReturnType<typeof answering>>['read']>>) => ({ _tag: reason._tag, ...('retryAfter' in reason && { retryAfter: reason.retryAfter }) }), onSuccess: Function.identity });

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

    it.effect(
        'records each call until its response, with the error of a failed call',
        Effect.fnUntraced(
            function* () {
                const Jobs = RpcGroup.make(Rpc.make('run'), Rpc.make('find', { error: RpcError }), Rpc.make('watch', { success: Schema.Int, stream: true }));
                const sleeping = yield* Queue.unbounded<Duration.Input>();
                const pause = (duration: Duration.Input) => Effect.andThen(Queue.offer(sleeping, duration), Effect.sleep(duration));
                const wake = Effect.flatMap(Queue.take(sleeping), TestClock.adjust);
                const handlers = Jobs.toLayer({ run: () => pause('250 millis'), find: () => Effect.andThen(pause('500 millis'), RpcError.of({ _tag: 'NotFound' }, 'find')), watch: () => Stream.make(1, 2).pipe(Stream.tap(() => pause('1 second'))) });
                const client = yield* connect(Jobs).pipe(
                    Effect.provide(handlers),
                    Effect.flatMap((protocol) => Effect.provide(makeClient(Jobs), protocol)),
                );
                yield* Effect.all([client.run(), wake], { concurrency: 2 });
                yield* Effect.all([Effect.flip(client.find()), wake], { concurrency: 2 });
                yield* Effect.all([Stream.runDrain(client.watch()), Effect.andThen(wake, wake)], { concurrency: 2 });
                const id = 'rpc.client.call.duration';
                assert.sameDeepMembers(
                    (yield* Metric.snapshot).flatMap((entry) => (entry.type === 'Histogram' && entry.id === id ? [{ attributes: entry.attributes, count: entry.state.count, seconds: entry.state.sum }] : [])),
                    [
                        { attributes: { unit: 's', 'rpc.system.name': 'effect_rpc', 'rpc.method': 'run' }, count: 1, seconds: 0.25 },
                        { attributes: { unit: 's', 'rpc.system.name': 'effect_rpc', 'rpc.method': 'find', 'error.type': 'NotFound', 'rpc.status_code': '-32004' }, count: 1, seconds: 0.5 },
                        { attributes: { unit: 's', 'rpc.system.name': 'effect_rpc', 'rpc.method': 'watch' }, count: 1, seconds: 2 },
                    ],
                );
            },
            Effect.provideService(Metric.MetricRegistry, new Map()),
        ),
    );
});
