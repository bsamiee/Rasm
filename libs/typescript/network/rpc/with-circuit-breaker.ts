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

function withCircuitBreaker<Rpcs extends Rpc.Any>(group: RpcGroup.RpcGroup<Rpcs>, client: NoInfer<RpcClient.RpcClient<Rpcs, RpcClientError.RpcClientError>>, options: BreakerOptions): RpcClient.RpcClient<Rpcs, RpcClientError.RpcClientError | RpcError>;
function withCircuitBreaker<Failure, Services>({ requests }: RpcGroup.RpcGroup<Rpc.Any>, client: Parameters<typeof mapCalls<Failure, Services>>[0], { breaker, key = Function.identity, classify = classifyExit, onRejection }: BreakerOptions): object {
    return mapCalls(
        Record.filter(client, (_, method) => requests.has(method)),
        (call, method) => {
            const execute = <A, E, R>(effect: Effect.Effect<A, E, R>) =>
                breaker.execute(effect, { key: key(method), classify, onRejection }).pipe(Effect.catchIf(isCircuitBreakerError, ({ reason }) => RpcError.of({ _tag: 'Unavailable', detail: reason.message, ...('retryAfter' in reason && { retryAfter: reason.retryAfter }) }, method)));
            return Stream.isStream(call)
                ? call.pipe(
                      Stream.peel(Sink.take(1)),
                      Effect.map(([first, rest]) => Stream.concat(Stream.fromArray(first), rest)),
                      execute,
                      Stream.unwrap,
                  )
                : execute(call);
        },
    );
}

const classifyExit: CircuitBreaker.Classifier<unknown, unknown> = (exit, { probe }) => Exit.match(exit, { onSuccess: () => CircuitBreaker.success, onFailure: (cause) => (Cause.hasDies(cause) ? CircuitBreaker.failure() : classifyFailure(probe, cause)) });

const classifyFailure = Match.fn((_: boolean, cause: Cause.Cause<unknown>) => Cause.squash(cause)).pipe(
    Match.when(Schema.is(RpcClientError.RpcClientError), () => CircuitBreaker.failure()),
    Match.when(Schema.is(RpcError), ({ reason }, probe: boolean) =>
        RpcError.fields.reason.matchOrElse(reason, { Unavailable: ({ retryAfter }) => CircuitBreaker.failure({ retryAfter }), DeadlineExceeded: () => CircuitBreaker.failure(), RateLimited: ({ retryAfter }) => (probe ? CircuitBreaker.failure({ retryAfter }) : CircuitBreaker.ignored) }, () => CircuitBreaker.ignored),
    ),
    Match.orElse(() => CircuitBreaker.ignored),
);

const isCircuitBreakerError = Schema.is(CircuitBreaker.CircuitBreakerError);

// --- [EXPORTS] -------------------------------------------------------------------------

export { withCircuitBreaker };
