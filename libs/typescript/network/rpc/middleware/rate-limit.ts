import { Duration, Effect, Layer } from 'effect';
import { RateLimiter } from 'effect/persistence';
import { RpcMiddleware } from 'effect/rpc';
import { RpcError } from '#/error';

// --- [SERVICES] ------------------------------------------------------------------------

class RateLimit extends RpcMiddleware.Service<RateLimit>()('@rasm/rpc/middleware/rate-limit/RateLimit', { error: RpcError }) {
    static readonly server = (
        options: Omit<Parameters<RateLimiter.RateLimiter['consume']>[0], 'key'> & {
            readonly key?: ((context: Parameters<RpcMiddleware.RpcMiddleware<never, RpcError, never>>[1]) => string) | undefined;
        },
    ) => {
        const { key, ...limiterOptions } = options;
        return Layer.effect(
            RateLimit,
            Effect.map(RateLimiter.RateLimiter, (limiter) =>
                Effect.fnUntraced(function* (effect, context) {
                    const { delay } = yield* Effect.catchReasons(limiter.consume({ ...limiterOptions, key: key?.(context) ?? context.rpc._tag }), 'RateLimiterError', {
                        RateLimitExceeded: ({ retryAfter }) => RpcError.of({ _tag: 'RateLimited', retryAfter }, context.rpc._tag),
                        RateLimitStoreError: () => RpcError.of({ _tag: 'Unavailable', detail: 'rate limiter unavailable' }, context.rpc._tag),
                    });
                    return yield* Duration.isZero(delay) ? effect : Effect.delay(effect, delay);
                }),
            ),
        );
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { RateLimit };
