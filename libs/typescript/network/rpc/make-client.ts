import { ATTR_RPC_METHOD, METRIC_RPC_CLIENT_CALL_DURATION } from '@opentelemetry/semantic-conventions';
import { Cause, Effect, Exit, Function, Match, Option, Predicate, Pull, Record, Schema, type Scope, Stream, UndefinedOr } from 'effect';
import { CircuitBreaker } from 'effect/persistence';
import { type Rpc, RpcClient, RpcClientError, type RpcGroup } from 'effect/rpc';
import { RpcError } from '#/errors';
import { callDuration } from '#/middleware/call-duration';

// --- [TYPES] ---------------------------------------------------------------------------

interface BreakerOptions extends Pick<Parameters<CircuitBreaker.CircuitBreaker['execute']>[1], 'onRejection'> {
    readonly breaker: CircuitBreaker.CircuitBreaker;
    readonly key?: ((method: string) => string) | undefined;
    readonly classify?: CircuitBreaker.Classifier<unknown, unknown> | undefined;
}
interface ClientOptions extends Omit<NonNullable<Parameters<typeof RpcClient.make>[1]>, 'flatten'> {
    readonly metrics?: Parameters<typeof callDuration>[1];
}
type ClientServices<Rpcs extends Rpc.Any> = RpcClient.Protocol | Rpc.MiddlewareClient<Rpcs> | Scope.Scope;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isClientError = Schema.is(RpcClientError.RpcClientError);
const isRpcError = Schema.is(RpcError);
const isCircuitBreakerError = Schema.is(CircuitBreaker.CircuitBreakerError);
const isCircuitOpen = Schema.is(CircuitBreaker.CircuitOpen);

const classifyExit: CircuitBreaker.Classifier<unknown, unknown> = (exit, { probe }) =>
    Exit.match(exit, {
        onSuccess: () => CircuitBreaker.success,
        onFailure: (cause) =>
            Match.value(cause.pipe(Cause.findErrorOption, Option.getOrUndefined)).pipe(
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

const openStream = Effect.fnUntraced(function* <A, E, R>(stream: Stream.Stream<A, E, R>) {
    const pull = yield* Stream.toPull(stream);
    const first = yield* pull.pipe(Effect.asSome, Pull.catchDone(Function.constant(Effect.succeedNone)));
    return Option.match(first, { onNone: () => Stream.empty, onSome: (chunk) => Stream.concat(Stream.fromArray(chunk), pull.pipe(Effect.succeed, Stream.fromPull)) });
});

const breakCalls =
    ({ breaker, key = Function.identity, classify = classifyExit, onRejection }: BreakerOptions) =>
    (call: unknown, method: string) => {
        const execute = <A, E, R>(effect: Effect.Effect<A, E, R>) =>
            breaker.execute(effect, { key: key(method), classify, onRejection }).pipe(Effect.catchIf(isCircuitBreakerError, ({ reason }) => RpcError.of({ _tag: 'Unavailable', detail: reason.message, ...(isCircuitOpen(reason) && { retryAfter: reason.retryAfter }) }, method)));
        return Match.value(call).pipe(
            Match.when(Effect.isEffect, execute),
            Match.when(Stream.isStream, <A, E, R>(stream: Stream.Stream<A, E, R>) => stream.pipe(openStream, execute, Stream.unwrap)),
            Match.orElse(Function.identity),
        );
    };

function makeClient<Rpcs extends Rpc.Any>(group: RpcGroup.RpcGroup<Rpcs>, options: ClientOptions & { readonly circuitBreaker: BreakerOptions }): Effect.Effect<RpcClient.RpcClient<Rpcs, RpcClientError.RpcClientError | RpcError>, never, ClientServices<Rpcs>>;
function makeClient<Rpcs extends Rpc.Any>(group: RpcGroup.RpcGroup<Rpcs>, options?: ClientOptions): Effect.Effect<RpcClient.RpcClient<Rpcs, RpcClientError.RpcClientError>, never, ClientServices<Rpcs>>;
function makeClient<Rpcs extends Rpc.Any>(group: RpcGroup.RpcGroup<Rpcs>, { metrics, circuitBreaker, ...options }: ClientOptions & { readonly circuitBreaker?: BreakerOptions | undefined } = {}): Effect.Effect<object, never, ClientServices<Rpcs>> {
    const calls = callDuration(METRIC_RPC_CLIENT_CALL_DURATION, metrics);
    const guard = UndefinedOr.match(circuitBreaker, { onUndefined: () => Function.identity, onDefined: breakCalls });
    return Effect.map(RpcClient.make(group, options), (client) =>
        Record.map<string, unknown, unknown>({ ...client }, (call, method) => (...args: readonly unknown[]) => {
            const guarded: unknown = Predicate.isFunction(call) ? guard(Reflect.apply(call, client, args), method) : call;
            return Effect.isEffect(guarded) || Stream.isStream(guarded) ? calls.measure(guarded, { [ATTR_RPC_METHOD]: method }) : guarded;
        }),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeClient };
