import { assert, it } from '@effect/vitest';
import { RpcError } from '@rasm/rpc/errors';
import { Deadline } from '@rasm/rpc/middleware/deadline';
import { Deferred, Duration, Effect, Fiber, Function, Layer, Option, Schema, Stream } from 'effect';
import { Headers } from 'effect/http';
import { Rpc, RpcGroup, RpcMiddleware, RpcTest } from 'effect/rpc';
import { TestClock } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HEADER = 'rpc-deadline-ms';

// --- [MODELS] --------------------------------------------------------------------------

const Jobs = RpcGroup.make(Rpc.make('wait', { error: RpcError }), Rpc.make('watch', { success: Schema.Never, error: RpcError, stream: true }), Rpc.make('received', { success: Schema.Option(Schema.String), error: RpcError })).middleware(Deadline);

// --- [OPERATIONS] ----------------------------------------------------------------------

const connect = (server: Deadline['Service'], wait: Effect.Effect<never> = Effect.never) => RpcTest.makeClient(Jobs).pipe(Effect.provide([Jobs.toLayer({ wait: () => wait, watch: () => Stream.never, received: (_, { headers }) => Effect.succeed(Headers.get(headers, HEADER)) }), Layer.succeed(Deadline, server)]));

const expiresAt = Effect.fnUntraced(function* <A>(call: Effect.Effect<A, RpcError>, deadline: Duration.Duration) {
    const failed = yield* call.pipe(Effect.flip, Effect.forkChild);
    yield* deadline.pipe(Duration.subtract(Duration.millis(1)), TestClock.adjust);
    assert.isUndefined(failed.pollUnsafe());
    yield* TestClock.adjust(Duration.millis(1));
    assert.deepStrictEqual((yield* Fiber.join(failed)).reason, { _tag: 'DeadlineExceeded', duration: deadline });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { limit: 'the deadline of the caller', headers: { [HEADER]: '2000' }, deadline: Duration.seconds(2) },
    { limit: 'a padded deadline of the caller', headers: { [HEADER]: ' 250 ' }, deadline: Duration.millis(250) },
    { limit: 'its maximum', headers: { [HEADER]: '60000' }, deadline: Duration.seconds(5) },
    { limit: 'its default without a deadline of the caller', headers: {}, deadline: Duration.seconds(3) },
])(
    'server stops a call at $limit',
    Effect.fnUntraced(function* ({ headers, deadline }) {
        const client = yield* connect(Deadline.make({ default: '3 seconds', max: '5 seconds' }));
        yield* expiresAt(client.wait(undefined, { headers }), deadline);
    }),
);

it.effect.each([
    { header: '0', reason: 'DeadlineExceeded' },
    { header: '-1', reason: 'DeadlineExceeded' },
    { header: '', reason: 'InvalidArgument' },
    { header: 'soon', reason: 'InvalidArgument' },
    { header: '1.5', reason: 'InvalidArgument' },
    { header: '1e3', reason: 'InvalidArgument' },
    { header: '99999999999999999999', reason: 'InvalidArgument' },
] as const)(
    'server refuses deadline "$header" at once with $reason',
    Effect.fnUntraced(function* ({ header, reason }) {
        const client = yield* connect(Deadline.make());
        const refused = yield* Effect.flip(client.wait(undefined, { headers: { [HEADER]: header } }));
        assert.deepStrictEqual(refused.reason, reason === 'DeadlineExceeded' ? { _tag: reason, duration: Duration.zero } : { _tag: reason, detail: 'invalid rpc-deadline-ms header' });
    }),
);

it.effect.each([
    { timeout: Duration.micros(1500n), headers: {}, sent: Option.some('2') },
    { timeout: Duration.millis(100), headers: { [HEADER]: '50' }, sent: Option.some('50') },
    { timeout: Duration.millis(100), headers: { [HEADER]: '500' }, sent: Option.some('100') },
    { timeout: Duration.infinity, headers: {}, sent: Option.none() },
])(
    'client limited to $timeout sends $sent over $headers',
    Effect.fnUntraced(function* ({ timeout, headers, sent }) {
        const client = yield* connect(Function.identity).pipe(Effect.provide(RpcMiddleware.layerClient(Deadline, Deadline.client(timeout))));
        assert.deepStrictEqual(yield* client.received(undefined, { headers }), sent);
    }),
);

it.effect(
    'client stops a call and a stream at its timeout when the server enforces no deadline',
    Effect.fnUntraced(function* () {
        const timeout = Duration.millis(100);
        const client = yield* connect(Function.identity).pipe(Effect.provide(RpcMiddleware.layerClient(Deadline, Deadline.client(timeout))));
        yield* expiresAt(client.wait(), timeout);
        yield* expiresAt(Stream.runDrain(client.watch()), timeout);
    }),
);

it.effect(
    'client completes a discarded call while its handler is still waiting',
    Effect.fnUntraced(function* () {
        const started = yield* Deferred.make<void>();
        const client = yield* connect(Function.identity, Deferred.succeed(started, undefined).pipe(Effect.andThen(Effect.never))).pipe(Effect.provide(RpcMiddleware.layerClient(Deadline, Deadline.client('100 millis'))));
        assert.isUndefined(yield* client.wait(undefined, { discard: true }));
        yield* Deferred.await(started);
    }),
);
