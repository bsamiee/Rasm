import { Duration, Effect } from 'effect';
import { RateLimiter } from 'effect/persistence';
import { RpcMiddleware } from 'effect/rpc';
import { RpcError } from '#/errors';

// --- [SERVICES] ------------------------------------------------------------------------

class RateLimit extends RpcMiddleware.Service<RateLimit>()('@rasm/rpc/middleware/rate-limit/RateLimit', { error: RpcError }) {
    static readonly make = ({
        key,
        ...limiterOptions
    }: Omit<Parameters<RateLimiter.RateLimiter['consume']>[0], 'key'> & {
        readonly key?: ((context: Parameters<RateLimit['Service']>[1]) => string) | undefined;
    }): Effect.Effect<RateLimit['Service'], never, RateLimiter.RateLimiter> =>
        RateLimiter.RateLimiter.useSync((limiter) =>
            RateLimit.of(
                Effect.fnUntraced(function* (effect, context) {
                    const { _tag: subject } = context.rpc;
                    const { delay } = yield* Effect.catchReasons(limiter.consume({ ...limiterOptions, key: key?.(context) ?? subject }), 'RateLimiterError', {
                        RateLimitExceeded: ({ retryAfter }) => RpcError.of({ _tag: 'RateLimited', retryAfter }, subject),
                        RateLimitStoreError: () => RpcError.of({ _tag: 'Unavailable', detail: 'rate limiter unavailable' }, subject),
                    });
                    return yield* Duration.isZero(delay) ? effect : Effect.delay(effect, delay);
                }),
            ),
        );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { RateLimit };
