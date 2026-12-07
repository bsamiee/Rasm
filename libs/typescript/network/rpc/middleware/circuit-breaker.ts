import { Cause, Effect, Exit, Function, Match, Option, Pull, Schema, Stream } from 'effect';
import { CircuitBreaker } from 'effect/persistence';
import { RpcClientError } from 'effect/rpc';
import { RpcError } from '#/errors';
import { ClientProxy } from '#/middleware/client-proxy';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isRpcError = Schema.is(RpcError);
const isRpcClientError = Schema.is(RpcClientError.RpcClientError);
const isCircuitBreakerError = Schema.is(CircuitBreaker.CircuitBreakerError);

const classifyFailure = (failure: unknown, probe: boolean) =>
    Match.value(failure).pipe(
        Match.when(isRpcClientError, () => CircuitBreaker.failure()),
        Match.when(isRpcError, ({ reason }) =>
            RpcError.fields.reason.matchOrElse(
                reason,
                {
                    Unavailable: ({ retryAfter }) => CircuitBreaker.failure({ retryAfter }),
                    DeadlineExceeded: () => CircuitBreaker.failure(),
                    RateLimited: ({ retryAfter }) => (probe ? CircuitBreaker.failure({ retryAfter }) : CircuitBreaker.ignored),
                },
                () => CircuitBreaker.ignored,
            ),
        ),
        Match.orElse(() => CircuitBreaker.ignored),
    );

const classifyClientExit: CircuitBreaker.Classifier<unknown, unknown> = (exit, { probe }) =>
    Exit.match(exit, {
        onSuccess: () => CircuitBreaker.success,
        onFailure: (cause) => (Cause.hasDies(cause) ? CircuitBreaker.failure() : classifyFailure(cause.pipe(Cause.findErrorOption, Option.getOrUndefined), probe)),
    });

const openStream = Effect.fnUntraced(function* <A, E, R>(stream: Stream.Stream<A, E, R>) {
    const pull = yield* Stream.toPull(stream);
    const first = yield* Pull.catchDone(pull, Function.constant(Effect.undefined));
    return first === undefined ? Stream.empty : Stream.concat(Stream.fromArray(first), pull.pipe(Effect.succeed, Stream.fromPull));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const withCircuitBreaker = <C extends object>(
    client: C,
    options?: Omit<Parameters<CircuitBreaker.CircuitBreaker['execute']>[1], 'key' | 'classify'> & {
        readonly key?: ((method: string) => string) | undefined;
        readonly classify?: CircuitBreaker.Classifier<unknown, unknown> | undefined;
    },
): Effect.Effect<ClientProxy<C, RpcError>, never, CircuitBreaker.CircuitBreaker> =>
    CircuitBreaker.CircuitBreaker.useSync((breaker) => {
        const classify = options?.classify ?? classifyClientExit;
        const execute = <A, E, R>(method: string, effect: Effect.Effect<A, E, R>) =>
            breaker.execute(effect, { key: options?.key?.(method) ?? method, onRejection: options?.onRejection, classify }).pipe(
                Effect.catchIf(isCircuitBreakerError, ({ reason }) =>
                    RpcError.of(
                        {
                            _tag: 'Unavailable',
                            detail: reason.message,
                            ...(reason._tag === 'CircuitOpen' ? { retryAfter: reason.retryAfter } : {}),
                        },
                        method,
                    ),
                ),
            );
        return ClientProxy<C, RpcError>(client, {
            onEffect: execute,
            onStream: (method, stream) => Stream.unwrap(execute(method, openStream(stream))),
        });
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { withCircuitBreaker };
