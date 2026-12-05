import { Effect, Layer } from 'effect';
import { RateLimiter } from 'effect/persistence';
import { RpcMiddleware } from 'effect/rpc';
import { RpcError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type ServerContext = Parameters<RpcMiddleware.RpcMiddleware<never, RpcError, never>>[1];

// --- [SERVICES] ------------------------------------------------------------------------

class RateLimit extends RpcMiddleware.Service<RateLimit>()('@rasm/rpc/middleware/rate-limit/RateLimit', { error: RpcError }) {
    static readonly server = (
        options: Omit<Parameters<Effect.Success<typeof RateLimiter.makeWithRateLimiter>>[0], 'key'> & {
            readonly key?: ((context: ServerContext) => string) | undefined;
        },
    ) => {
        const { key, ...limiterOptions } = options;
        return Layer.effect(
            RateLimit,
            Effect.map(
                RateLimiter.makeWithRateLimiter,
                (withLimiter) => (effect, context) =>
                    withLimiter({ ...limiterOptions, key: key === undefined ? context.rpc._tag : key(context) })(effect).pipe(
                        Effect.catchReasons('RateLimiterError', {
                            RateLimitExceeded: ({ retryAfter }) => RpcError.of({ _tag: 'RateLimited', retryAfter }, context.rpc._tag),
                            RateLimitStoreError: () => RpcError.of({ _tag: 'Unavailable', detail: 'rate limiter unavailable' }, context.rpc._tag),
                        }),
                    ),
            ),
        );
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { RateLimit };
