import { assert, describe, it } from '@effect/vitest';
import { withCircuitBreaker } from '@rasm/rpc/circuit-breaker';
import { RpcError } from '@rasm/rpc/errors';
import { Auth } from '@rasm/rpc/middleware/auth';
import { Deadline } from '@rasm/rpc/middleware/deadline';
import { RateLimit } from '@rasm/rpc/middleware/rate-limit';
import { Telemetry } from '@rasm/rpc/middleware/telemetry';
import { Context, Duration, Effect, Fiber, Layer, Metric, Number, Option, Ref, Schema, Stream } from 'effect';
import { Headers } from 'effect/http';
import { CircuitBreaker, RateLimiter } from 'effect/persistence';
import { Rpc, RpcClient, RpcGroup, RpcMiddleware, RpcTest } from 'effect/rpc';
import { TestClock } from 'effect/testing';

// --- [SERVICES] ------------------------------------------------------------------------

class CurrentUser extends Context.Service<CurrentUser, { readonly id: string }>()('@rasm/test-rpc/middleware.test/CurrentUser') {}
class TokenStore extends Context.Service<TokenStore, { readonly lookup: (token: string) => Effect.Effect<Option.Option<string>> }>()('@rasm/test-rpc/middleware.test/TokenStore') {}

// --- [MODELS] --------------------------------------------------------------------------

const UserAuth = Auth(CurrentUser, '@rasm/test-rpc/middleware.test/UserAuth');

const SlowRpcs = RpcGroup.make(
    Rpc.make('echo', { payload: { value: Schema.String }, success: Schema.String, error: RpcError }),
    Rpc.make('slow', { payload: { delayMs: Schema.Int }, success: Schema.String, error: RpcError }),
    Rpc.make('ticks', { payload: { intervalMs: Schema.Int }, success: Schema.Int, error: RpcError, stream: true }),
    Rpc.make('failUnavailable', { success: Schema.String, error: RpcError }),
);

const AuthRpcs = RpcGroup.make(Rpc.make('whoami', { success: Schema.String }).middleware(UserAuth));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Middleware', () => {
    it.effect.each([
        { client: Duration.millis(100), server: Duration.seconds(5) },
        { client: Duration.seconds(5), server: Duration.millis(100) },
    ])(
        'enforces the tighter of client $client and server $server deadlines while preserving CurrentHeaders',
        Effect.fnUntraced(function* ({ client: timeout, server }) {
            const seenHeaders = yield* Ref.make<Option.Option<string>>(Option.none());
            const Group = SlowRpcs.middleware(Deadline);
            const handlers = Group.toLayer({
                echo: ({ value }, { headers }) => Ref.set(seenHeaders, Headers.get(headers, 'x-trace')).pipe(Effect.as(value)),
                slow: ({ delayMs }) => Effect.sleep(Duration.millis(delayMs)).pipe(Effect.as('done')),
                ticks: ({ intervalMs }) => Effect.sleep(Duration.millis(intervalMs)).pipe(Effect.as(1), Stream.fromEffectRepeat),
                failUnavailable: () => RpcError.of({ _tag: 'Unavailable', detail: 'down' }, 'failUnavailable'),
            });
            const client = yield* RpcTest.makeClient(Group).pipe(Effect.provide([handlers, Layer.succeed(Deadline, Deadline.make({ max: server })), RpcMiddleware.layerClient(Deadline, Deadline.client(timeout))]));

            const echoed = yield* RpcClient.withHeaders(client.echo({ value: 'ok' }), { 'x-trace': 'keep-me' });
            assert.strictEqual(echoed, 'ok');
            assert.deepStrictEqual(yield* Ref.get(seenHeaders), Option.some('keep-me'));

            const slowFiber = yield* client.slow({ delayMs: 500 }).pipe(Effect.flip, Effect.forkChild);
            yield* TestClock.adjust(Duration.millis(150));
            const slowError = yield* Fiber.join(slowFiber);

            const streamFiber = yield* client.ticks({ intervalMs: 30 }, { headers: { 'x-trace': 'stream-header' } }).pipe(Stream.runCollect, Effect.flip, Effect.forkChild);
            yield* TestClock.adjust(Duration.millis(150));
            const streamError = yield* Fiber.join(streamFiber);
            const expected = { _tag: 'DeadlineExceeded', duration: Duration.millis(100) };
            assert.deepStrictEqual([slowError.reason, streamError.reason], [expected, expected]);
        }, Effect.scoped),
    );

    it.effect(
        'enforces server rate limits and maps RateLimitExceeded to RpcError(RateLimited)',
        Effect.fnUntraced(function* () {
            const Group = RpcGroup.make(Rpc.make('ping', { success: Schema.String })).middleware(RateLimit);
            const handlers = Group.toLayer({ ping: () => Effect.succeed('pong') });
            const rateLimit = Layer.effect(RateLimit, RateLimit.make({ limit: 1, window: Duration.seconds(10), onExceeded: 'fail' })).pipe(Layer.provide(RateLimiter.layer), Layer.provide(RateLimiter.layerStoreMemory));
            const client = yield* RpcTest.makeClient(Group).pipe(Effect.provide([handlers, rateLimit]));
            assert.strictEqual(yield* client.ping(), 'pong');
            const second = yield* Effect.flip(client.ping());
            assert.strictEqual(second._tag, 'RpcError');
            assert.deepStrictEqual(second.reason, { _tag: 'RateLimited', retryAfter: Duration.seconds(10) });
        }, Effect.scoped),
    );

    it.effect(
        'trips withCircuitBreaker on RpcError(Unavailable) and opens circuit with retryAfter',
        Effect.fnUntraced(function* () {
            const calls = yield* Ref.make(0);
            const handlers = SlowRpcs.toLayer({
                echo: ({ value }) => Effect.succeed(value),
                slow: () => Effect.succeed('ok'),
                ticks: () => Stream.empty,
                failUnavailable: () => Ref.update(calls, Number.increment).pipe(Effect.andThen(RpcError.of({ _tag: 'Unavailable', detail: 'backend down', retryAfter: Duration.seconds(2) }, 'failUnavailable'))),
            });
            const raw = yield* RpcTest.makeClient(SlowRpcs).pipe(Effect.provide(handlers));
            const breakerLayer = CircuitBreaker.layer({ tripPolicy: CircuitBreaker.consecutive(2), openDuration: Duration.seconds(5) }).pipe(Layer.provide(CircuitBreaker.layerStoreMemory()));
            const client = yield* withCircuitBreaker(SlowRpcs, raw).pipe(Effect.provide(breakerLayer));

            yield* Effect.flip(client.failUnavailable());
            yield* Effect.flip(client.failUnavailable());
            const rejected = yield* Effect.flip(client.failUnavailable());
            assert.instanceOf(rejected, RpcError);
            assert.strictEqual(rejected.reason._tag, 'Unavailable');
            assert.deepStrictEqual(RpcError.fields.reason.guards.Unavailable(rejected.reason) && rejected.reason.retryAfter, Duration.seconds(5));
            assert.strictEqual(yield* Ref.get(calls), 2);
            yield* TestClock.adjust('2 seconds');
            const stillOpen = yield* Effect.flip(client.failUnavailable());
            assert.instanceOf(stillOpen, RpcError);
            assert.deepStrictEqual(RpcError.fields.reason.guards.Unavailable(stillOpen.reason) && stillOpen.reason.retryAfter, Duration.seconds(3));
            assert.strictEqual(yield* Ref.get(calls), 2);
            yield* TestClock.adjust('3 seconds');
            const probe = yield* Effect.flip(client.failUnavailable());
            assert.instanceOf(probe, RpcError);
            assert.deepStrictEqual(probe.reason, { _tag: 'Unavailable', detail: 'backend down', retryAfter: Duration.seconds(2) });
            assert.strictEqual(yield* Ref.get(calls), 3);
        }, Effect.scoped),
    );

    it.effect(
        'counts a streaming failure before its first element and allows a successful probe to reopen the stream',
        Effect.fnUntraced(function* () {
            const failures = yield* Ref.make(0);
            const Group = RpcGroup.make(Rpc.make('numbers', { success: Schema.Int, error: RpcError, stream: true }));
            const handlers = Group.toLayer({
                numbers: () =>
                    Ref.updateAndGet(failures, Number.increment).pipe(
                        Effect.map((attempt) => (attempt === 1 ? Stream.fail(RpcError.of({ _tag: 'Unavailable', detail: 'backend down' }, 'numbers')) : Stream.make(2, 5))),
                        Stream.unwrap,
                    ),
            });
            const raw = yield* RpcTest.makeClient(Group).pipe(Effect.provide(handlers));
            const layer = CircuitBreaker.layer({ tripPolicy: CircuitBreaker.consecutive(1), openDuration: '5 seconds' }).pipe(Layer.provide(CircuitBreaker.layerStoreMemory()));
            const client = yield* withCircuitBreaker(Group, raw).pipe(Effect.provide(layer));
            const read = client.numbers().pipe(Stream.runCollect);
            const failed = yield* Effect.flip(read);
            assert.instanceOf(failed, RpcError);
            assert.deepStrictEqual(failed.reason, { _tag: 'Unavailable', detail: 'backend down' });
            const opened = yield* Effect.flip(read);
            assert.instanceOf(opened, RpcError);
            assert.deepStrictEqual(RpcError.fields.reason.guards.Unavailable(opened.reason) && opened.reason.retryAfter, Duration.seconds(5));
            assert.strictEqual(yield* Ref.get(failures), 1);
            yield* TestClock.adjust('5 seconds');
            assert.deepStrictEqual(yield* read, [2, 5]);
            assert.deepStrictEqual(yield* read, [2, 5]);
            assert.strictEqual(yield* Ref.get(failures), 3);
        }),
    );

    it.effect.each([
        { token: 'secret', options: {}, expected: { _tag: 'Success', value: 'user-42' } },
        { token: 'wrong', options: {}, expected: { _tag: 'Unauthorized', detail: 'unknown token' } },
        { token: 'secret', options: { header: 'x-token' }, expected: { _tag: 'Unauthorized', detail: 'missing authorization header' } },
        { token: 'secret', options: { scheme: 'Basic' }, expected: { _tag: 'Unauthorized', detail: 'invalid bearer token' } },
    ] as const)(
        'authenticates bearer tokens with options $options and returns $expected._tag',
        Effect.fnUntraced(function* ({ token, options, expected }) {
            const store = Layer.succeed(TokenStore)({ lookup: (candidate) => Effect.succeed(candidate === 'secret' ? Option.some('user-42') : Option.none()) });
            const serverAuth = Layer.effect(
                UserAuth,
                UserAuth.bearer(
                    Effect.fnUntraced(function* (candidate, context) {
                        const tokens = yield* TokenStore;
                        return yield* Option.match(yield* tokens.lookup(candidate), {
                            onNone: () => RpcError.of({ _tag: 'Unauthorized', detail: 'unknown token' }, context.rpc._tag),
                            onSome: (id) => Effect.succeed({ id }),
                        });
                    }),
                ),
            ).pipe(Layer.provide(store));
            const handlers = AuthRpcs.toLayer({ whoami: () => CurrentUser.use((user) => Effect.succeed(user.id)) });
            const client = yield* RpcTest.makeClient(AuthRpcs).pipe(Effect.provide([handlers, serverAuth, RpcMiddleware.layerClient(UserAuth, UserAuth.client(token, options))]));
            const actual = yield* Effect.match(client.whoami(), {
                onSuccess: (value) => ({ _tag: 'Success', value }),
                onFailure: (error) => error.reason,
            });
            assert.deepStrictEqual(actual, expected);
        }, Effect.scoped),
    );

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
