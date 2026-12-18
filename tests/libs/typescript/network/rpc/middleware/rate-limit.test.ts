import { assert, it } from '@effect/vitest';
import { RateLimit } from '@rasm/rpc/middleware/rate-limit';
import { Duration, Effect, Fiber, Function, Layer, Schema } from 'effect';
import { RateLimiter } from 'effect/persistence';
import { Rpc, RpcGroup, RpcTest } from 'effect/rpc';
import { TestClock } from 'effect/testing';

// --- [MODELS] --------------------------------------------------------------------------

const Catalog = RpcGroup.make(Rpc.make('read', { success: Schema.String }), Rpc.make('write', { success: Schema.String })).middleware(RateLimit);

// --- [OPERATIONS] ----------------------------------------------------------------------

const oncePerTenSeconds = (options?: Pick<Parameters<typeof RateLimit.make>[0], 'key' | 'onExceeded'>, store: Layer.Layer<RateLimiter.RateLimiterStore> = RateLimiter.layerStoreMemory) =>
    RpcTest.makeClient(Catalog).pipe(Effect.provide([Catalog.toLayer({ read: () => Effect.succeed('read'), write: () => Effect.succeed('written') }), Layer.effect(RateLimit, RateLimit.make({ limit: 1, window: Duration.seconds(10), ...options })).pipe(Layer.provide(RateLimiter.layer), Layer.provide(store))]));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'refuses a call over the limit for the rest of the window',
    Effect.fnUntraced(function* () {
        const client = yield* oncePerTenSeconds();
        yield* client.read();
        yield* TestClock.adjust('9999 millis');
        assert.deepStrictEqual((yield* Effect.flip(client.read())).reason, { _tag: 'RateLimited', retryAfter: Duration.millis(1) });
        yield* TestClock.adjust('1 millis');
        assert.strictEqual(yield* client.read(), 'read');
    }),
);

it.effect(
    'holds a call over the limit until the next window',
    Effect.fnUntraced(function* () {
        const client = yield* oncePerTenSeconds({ onExceeded: 'delay' });
        yield* client.read();
        const held = yield* Effect.forkChild(client.read());
        yield* TestClock.adjust('9999 millis');
        assert.isUndefined(held.pollUnsafe());
        yield* TestClock.adjust('1 millis');
        assert.strictEqual(yield* Fiber.join(held), 'read');
    }),
);

it.effect(
    'limits each method on its own unless a key joins them',
    Effect.fnUntraced(function* () {
        const [separate, joined] = yield* Effect.all([oncePerTenSeconds(), oncePerTenSeconds({ key: Function.constant('catalog') })]);
        yield* Effect.all([separate.read(), joined.read()]);
        assert.strictEqual(yield* separate.write(), 'written');
        assert.strictEqual((yield* Effect.flip(joined.write())).reason._tag, 'RateLimited');
    }),
);

it.effect(
    'answers Unavailable when the store fails',
    Effect.fnUntraced(function* () {
        const offline = Layer.mock(RateLimiter.RateLimiterStore)({ fixedWindow: () => RateLimiter.RateLimiterError.make({ reason: RateLimiter.RateLimitStoreError.make({ message: 'connection refused' }) }) });
        const client = yield* oncePerTenSeconds({}, offline);
        assert.strictEqual((yield* Effect.flip(client.read())).reason._tag, 'Unavailable');
    }),
);
