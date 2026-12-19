import { assert, layer } from '@effect/vitest';
import { withCircuitBreaker } from '@rasm/rpc/circuit-breaker';
import { RpcError } from '@rasm/rpc/errors';
import { Duration, Effect, Function, Layer, Queue, Schema, Stream } from 'effect';
import { CircuitBreaker } from 'effect/persistence';
import { Rpc, RpcGroup, RpcTest } from 'effect/rpc';
import { TestClock } from 'effect/testing';

// --- [MODELS] --------------------------------------------------------------------------

const Catalog = RpcGroup.make(Rpc.make('read', { success: Schema.String, error: RpcError }), Rpc.make('write', { success: Schema.String, error: RpcError }), Rpc.make('watch', { success: Schema.Int, error: RpcError, stream: true }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const unavailable = RpcError.of({ _tag: 'Unavailable' }, 'catalog');

const answering = Effect.fnUntraced(function* ({ replies = [], streams = [], key }: { readonly replies?: readonly Effect.Effect<string, RpcError>[]; readonly streams?: readonly Stream.Stream<number, RpcError>[]; readonly key?: ((method: string) => string) | undefined }) {
    const [unary, streaming] = yield* Effect.all([Queue.unbounded<(typeof replies)[number]>(), Queue.unbounded<(typeof streams)[number]>()]);
    yield* Effect.all([Queue.offerAll(unary, replies), Queue.offerAll(streaming, streams)]);
    const reply = () => Effect.flatten(Queue.take(unary));
    const client = yield* RpcTest.makeClient(Catalog, { disableFatalDefects: true }).pipe(Effect.provide(Catalog.toLayer({ read: reply, write: reply, watch: () => Stream.unwrap(Queue.take(streaming)) })));
    return yield* withCircuitBreaker(Catalog, client, { key });
});

const outcome = Effect.match({ onFailure: ({ reason }: Effect.Error<ReturnType<Effect.Success<ReturnType<typeof answering>>['read']>>) => ({ _tag: reason._tag, ...('retryAfter' in reason && { retryAfter: reason.retryAfter }) }), onSuccess: Function.identity });

// --- [COMPOSITION] ---------------------------------------------------------------------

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
});
