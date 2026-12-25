import { Cause, Effect, Exit, Function, Match, Record, Schema, Sink, Stream } from 'effect';
import { CircuitBreaker } from 'effect/persistence';
import { type Rpc, type RpcClient, RpcClientError, type RpcGroup } from 'effect/rpc';
import { RpcError } from '#/errors';
import { mapCalls } from '#/map-calls';

// --- [TYPES] ---------------------------------------------------------------------------

interface BreakerOptions extends Pick<Parameters<CircuitBreaker.CircuitBreaker['execute']>[1], 'onRejection'> {
    readonly breaker: CircuitBreaker.CircuitBreaker;
    readonly key?: ((method: string) => string) | undefined;
    readonly classify?: CircuitBreaker.Classifier<unknown, unknown> | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isClientError = Schema.is(RpcClientError.RpcClientError);
const isRpcError = Schema.is(RpcError);
const isCircuitBreakerError = Schema.is(CircuitBreaker.CircuitBreakerError);
const isCircuitOpen = Schema.is(CircuitBreaker.CircuitOpen);

const classifyExit: CircuitBreaker.Classifier<unknown, unknown> = (exit, { probe }) =>
    Exit.match(exit, {
        onSuccess: () => CircuitBreaker.success,
        onFailure: (cause) =>
            Match.value(Cause.squash(cause)).pipe(
                Match.whenOr(
                    () => Cause.hasDies(cause),
                    isClientError,
                    () => CircuitBreaker.failure(),
                ),
                Match.when(isRpcError, ({ reason }) =>
                    RpcError.fields.reason.matchOrElse(
                        reason,
                        { Unavailable: ({ retryAfter }) => CircuitBreaker.failure({ retryAfter }), DeadlineExceeded: () => CircuitBreaker.failure(), RateLimited: ({ retryAfter }) => (probe ? CircuitBreaker.failure({ retryAfter }) : CircuitBreaker.ignored) },
                        () => CircuitBreaker.ignored,
                    ),
                ),
                Match.orElse(() => CircuitBreaker.ignored),
            ),
    });

function withCircuitBreaker<Rpcs extends Rpc.Any>(group: RpcGroup.RpcGroup<Rpcs>, client: NoInfer<RpcClient.RpcClient<Rpcs, RpcClientError.RpcClientError>>, options: BreakerOptions): RpcClient.RpcClient<Rpcs, RpcClientError.RpcClientError | RpcError>;
function withCircuitBreaker({ requests }: RpcGroup.RpcGroup<Rpc.Any>, client: Parameters<typeof mapCalls>[0], { breaker, key = Function.identity, classify = classifyExit, onRejection }: BreakerOptions): object {
    return mapCalls(
        Record.filter(client, (_, method) => requests.has(method)),
        (call, method) => {
            const execute = <A, E, R>(effect: Effect.Effect<A, E, R>) =>
                breaker.execute(effect, { key: key(method), classify, onRejection }).pipe(Effect.catchIf(isCircuitBreakerError, ({ reason }) => RpcError.of({ _tag: 'Unavailable', detail: reason.message, ...(isCircuitOpen(reason) && { retryAfter: reason.retryAfter }) }, method)));
            return Match.value(call).pipe(
                Match.when(Stream.isStream, <A, E, R>(stream: Stream.Stream<A, E, R>) =>
                    stream.pipe(
                        Stream.peel(Sink.take(1)),
                        Effect.map(([first, rest]) => Stream.concat(Stream.fromArray(first), rest)),
                        execute,
                        Stream.unwrap,
                    ),
                ),
                Match.orElse(execute),
            );
        },
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { withCircuitBreaker };
