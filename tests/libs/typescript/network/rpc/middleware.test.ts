import { assert, describe, it } from '@effect/vitest';
import { RpcError } from '@rasm/rpc/errors';
import { makeAuth } from '@rasm/rpc/middleware/auth';
import { withCircuitBreaker } from '@rasm/rpc/middleware/circuit-breaker';
import { Deadline } from '@rasm/rpc/middleware/deadline';
import { RateLimit } from '@rasm/rpc/middleware/rate-limit';
import { Telemetry } from '@rasm/rpc/middleware/telemetry';
import { Context, Duration, Effect, Fiber, Layer, Metric, Option, Ref, Schema, Stream } from 'effect';
import { Headers } from 'effect/http';
import { CircuitBreaker, RateLimiter } from 'effect/persistence';
import { Rpc, RpcClient, RpcGroup, RpcTest } from 'effect/rpc';
import { TestClock } from 'effect/testing';

// --- [SERVICES] ------------------------------------------------------------------------

class CurrentUser extends Context.Service<CurrentUser, { readonly id: string }>()('@rasm/test-rpc/middleware.test/CurrentUser') {}
class TokenStore extends Context.Service<TokenStore, { readonly lookup: (token: string) => Effect.Effect<Option.Option<string>> }>()('@rasm/test-rpc/middleware.test/TokenStore') {}

// --- [MODELS] --------------------------------------------------------------------------

const UserAuth = makeAuth(CurrentUser, '@rasm/test-rpc/middleware.test/UserAuth');

const SlowRpcs = RpcGroup.make(
    Rpc.make('echo', { payload: { value: Schema.String }, success: Schema.String, error: RpcError }),
    Rpc.make('slow', { payload: { delayMs: Schema.Int }, success: Schema.String, error: RpcError }),
    Rpc.make('ticks', { payload: { intervalMs: Schema.Int }, success: Schema.Int, error: RpcError, stream: true }),
    Rpc.make('failUnavailable', { success: Schema.String, error: RpcError }),
);

const AuthRpcs = RpcGroup.make(Rpc.make('whoami', { success: Schema.String }).middleware(UserAuth));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Middleware', () => {
    it.effect(
        'enforces client and server deadlines for unary and streaming calls while preserving CurrentHeaders',
        Effect.fnUntraced(function* () {
            const seenHeaders = yield* Ref.make<Option.Option<string>>(Option.none());
            const Group = SlowRpcs.middleware(Deadline);
            const handlers = Group.toLayer({
                echo: ({ value }, { headers }) => Ref.set(seenHeaders, Headers.get(headers, 'x-trace')).pipe(Effect.as(value)),
                slow: ({ delayMs }) => Effect.sleep(Duration.millis(delayMs)).pipe(Effect.as('done')),
                ticks: ({ intervalMs }) => Effect.sleep(Duration.millis(intervalMs)).pipe(Effect.as(1), Stream.fromEffectRepeat),
                failUnavailable: () => RpcError.of({ _tag: 'Unavailable', detail: 'down' }, 'failUnavailable'),
            });
            const raw = yield* RpcTest.makeClient(Group).pipe(Effect.provide([handlers, Deadline.server({ max: Duration.seconds(5) })]));
            const client = Deadline.wrapClient(raw, Duration.millis(100));

            const echoed = yield* RpcClient.withHeaders(client.echo({ value: 'ok' }), { 'x-trace': 'keep-me' });
            assert.strictEqual(echoed, 'ok');
            assert.deepStrictEqual(yield* Ref.get(seenHeaders), Option.some('keep-me'));

            const slowFiber = yield* client.slow({ delayMs: 500 }).pipe(Effect.flip, Effect.forkChild);
            yield* TestClock.adjust(Duration.millis(150));
            const slowError = yield* Fiber.join(slowFiber);

            const streamFiber = yield* client.ticks({ intervalMs: 30 }, { headers: { 'x-trace': 'stream-header' } }).pipe(Stream.runCollect, Effect.flip, Effect.forkChild);
            yield* TestClock.adjust(Duration.millis(150));
            const streamError = yield* Fiber.join(streamFiber);
            assert.deepStrictEqual([slowError.reason._tag, streamError.reason._tag], ['DeadlineExceeded', 'DeadlineExceeded']);
        }, Effect.scoped),
    );

    it.effect(
        'enforces server rate limits and maps RateLimitExceeded to RpcError(RateLimited)',
        Effect.fnUntraced(function* () {
            const Group = RpcGroup.make(Rpc.make('ping', { success: Schema.String })).middleware(RateLimit);
            const handlers = Group.toLayer({ ping: () => Effect.succeed('pong') });
            const rateLimit = RateLimit.server({ limit: 1, window: Duration.seconds(10), onExceeded: 'fail' }).pipe(Layer.provide(RateLimiter.layer), Layer.provide(RateLimiter.layerStoreMemory));
            const client = yield* RpcTest.makeClient(Group).pipe(Effect.provide([handlers, rateLimit]));
            assert.strictEqual(yield* client.ping(), 'pong');
            const second = yield* Effect.flip(client.ping());
            assert.strictEqual(second._tag, 'RpcError');
            assert.strictEqual(second.reason._tag, 'RateLimited');
        }, Effect.scoped),
    );

    it.effect(
        'trips CircuitBreaker.wrapClient on RpcError(Unavailable) and opens circuit with retryAfter',
        Effect.fnUntraced(function* () {
            const calls = yield* Ref.make(0);
            const handlers = SlowRpcs.toLayer({
                echo: ({ value }) => Effect.succeed(value),
                slow: () => Effect.succeed('ok'),
                ticks: () => Stream.empty,
                failUnavailable: () => Ref.update(calls, (count) => count + 1).pipe(Effect.andThen(RpcError.of({ _tag: 'Unavailable', detail: 'backend down', retryAfter: Duration.seconds(2) }, 'failUnavailable'))),
            });
            const raw = yield* RpcTest.makeClient(SlowRpcs).pipe(Effect.provide(handlers));
            const breakerLayer = CircuitBreaker.layer({ tripPolicy: CircuitBreaker.consecutive(2), openDuration: Duration.seconds(5) }).pipe(Layer.provide(CircuitBreaker.layerStoreMemory()));
            const client = yield* withCircuitBreaker(raw).pipe(Effect.provide(breakerLayer));

            yield* Effect.flip(client.failUnavailable());
            yield* Effect.flip(client.failUnavailable());
            const rejected = yield* Effect.flip(client.failUnavailable());
            assert.strictEqual(rejected._tag, 'RpcError');
            assert.strictEqual(rejected.reason._tag, 'Unavailable');
            assert.strictEqual(yield* Ref.get(calls), 2);
        }, Effect.scoped),
    );

    it.effect(
        'authenticates bearer tokens via Middleware.auth capturing server service dependencies',
        Effect.fnUntraced(function* () {
            const store = Layer.succeed(TokenStore)({ lookup: (token) => Effect.succeed(token === 'secret' ? Option.some('user-42') : Option.none()) });
            const serverAuth = UserAuth.bearer(
                Effect.fnUntraced(function* (token, context) {
                    const tokens = yield* TokenStore;
                    return yield* Option.match(yield* tokens.lookup(token), {
                        onNone: () => RpcError.of({ _tag: 'Unauthorized', detail: 'unknown token' }, context.rpc._tag),
                        onSome: (id) => Effect.succeed({ id }),
                    });
                }),
            ).pipe(Layer.provide(store));
            const handlers = AuthRpcs.toLayer({ whoami: () => CurrentUser.use((user) => Effect.succeed(user.id)) });
            const authed = yield* RpcTest.makeClient(AuthRpcs).pipe(Effect.provide([handlers, serverAuth, UserAuth.client('secret')]));
            const rejected = yield* RpcTest.makeClient(AuthRpcs).pipe(Effect.provide([handlers, serverAuth, UserAuth.client('wrong')]));

            assert.strictEqual(yield* authed.whoami(), 'user-42');
            const err = yield* Effect.flip(rejected.whoami());
            assert.strictEqual(err._tag, 'RpcError');
            assert.strictEqual(err.reason._tag, 'Unauthorized');
        }, Effect.scoped),
    );

    it.effect(
        'records OTel server and client RPC call duration histograms',
        Effect.fnUntraced(function* () {
            const Group = RpcGroup.make(Rpc.make('hello', { success: Schema.String })).middleware(Telemetry);
            const handlers = Group.toLayer({ hello: () => Effect.succeed('world') });
            const raw = yield* RpcTest.makeClient(Group).pipe(Effect.provide([handlers, Telemetry.server]));
            const client = Telemetry.wrapClient(raw);
            assert.strictEqual(yield* client.hello(), 'world');
            const snapshot = yield* Metric.snapshot;
            const names = new Set(snapshot.map((entry) => entry.id));
            assert.isTrue(names.has('rpc.server.call.duration'));
            assert.isTrue(names.has('rpc.client.call.duration'));
        }, Effect.scoped),
    );
});
