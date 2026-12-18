import { assert, describe, it } from '@effect/vitest';
import { RateLimit } from '@rasm/rpc/middleware/rate-limit';
import { Duration, Effect, Layer, Schema } from 'effect';
import { RateLimiter } from 'effect/persistence';
import { Rpc, RpcGroup, RpcTest } from 'effect/rpc';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(RateLimit, () => {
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
});
