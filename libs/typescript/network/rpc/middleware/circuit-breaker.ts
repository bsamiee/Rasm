import { Cause, Effect, Exit, Option, Schema } from 'effect';
import { CircuitBreaker } from 'effect/persistence';
import { RpcClientError } from 'effect/rpc';
import { RpcError } from '#/error';
import { wrapRpcClient } from '#/middleware/client-proxy';

// --- [MODELS] --------------------------------------------------------------------------

const isRpcError = Schema.is(RpcError);
const isRpcClientError = Schema.is(RpcClientError.RpcClientError);

// --- [OPERATIONS] ----------------------------------------------------------------------

const classifyFailure = (cause: Cause.Cause<unknown>, probe: boolean): CircuitBreaker.Outcome => {
    if (Cause.hasInterruptsOnly(cause)) {
        return CircuitBreaker.ignored;
    }
    const failure = Option.getOrUndefined(Cause.findErrorOption(cause));
    if (failure === undefined) {
        return Cause.hasDies(cause) ? CircuitBreaker.failure() : CircuitBreaker.ignored;
    }
    if (isRpcClientError(failure)) {
        return CircuitBreaker.failure();
    }
    if (!isRpcError(failure)) {
        return CircuitBreaker.ignored;
    }
    return RpcError.fields.reason.matchOrElse(
        failure.reason,
        {
            Unavailable: ({ retryAfter }) => CircuitBreaker.failure({ retryAfter }),
            DeadlineExceeded: () => CircuitBreaker.failure(),
            RateLimited: ({ retryAfter }) => (probe ? CircuitBreaker.failure({ retryAfter }) : CircuitBreaker.ignored),
        },
        () => CircuitBreaker.ignored,
    );
};

const classifyClientExit: CircuitBreaker.Classifier<unknown, unknown> = (exit, { probe }) =>
    Exit.match(exit, {
        onSuccess: () => CircuitBreaker.success,
        onFailure: (cause) => classifyFailure(cause, probe),
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const circuitBreaker = Effect.fnUntraced(function* <C extends object>(
    client: C,
    options?: Omit<Parameters<CircuitBreaker.CircuitBreaker['execute']>[1], 'key' | 'classify'> & {
        readonly key?: ((method: string) => string) | undefined;
        readonly classify?: CircuitBreaker.Classifier<unknown, unknown> | undefined;
    },
): Effect.fn.Return<wrapRpcClient.Wrapped<C, RpcError>, never, CircuitBreaker.CircuitBreaker> {
    const breaker = yield* CircuitBreaker.CircuitBreaker;
    const classify = options?.classify ?? classifyClientExit;
    return wrapRpcClient<C, RpcError>(client, {
        onEffect: (method, effect) =>
            breaker.execute(effect, { key: options?.key === undefined ? method : options.key(method), onRejection: options?.onRejection, classify }).pipe(
                Effect.catchReasons('CircuitBreakerError', {
                    CircuitOpen: ({ retryAfter }) => RpcError.of({ _tag: 'Unavailable', detail: 'circuit open', retryAfter }, method),
                    CircuitHalfOpen: () => RpcError.of({ _tag: 'Unavailable', detail: 'circuit half-open' }, method),
                    CircuitBreakerStoreError: () => RpcError.of({ _tag: 'Unavailable', detail: 'circuit breaker unavailable' }, method),
                }),
            ),
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { circuitBreaker };
