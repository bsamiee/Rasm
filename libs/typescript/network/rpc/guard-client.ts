import { ATTR_RPC_METHOD, METRIC_RPC_CLIENT_CALL_DURATION } from '@opentelemetry/semantic-conventions';
import { Cause, Effect, Exit, Function, Match, Option, Predicate, Pull, Record, Schema, Stream, UndefinedOr } from 'effect';
import { CircuitBreaker } from 'effect/persistence';
import { type Rpc, type RpcClient, RpcClientError, type RpcGroup } from 'effect/rpc';
import { RpcError } from '#/errors';
import { callDuration } from '#/middleware/call-duration';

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

function guardClient<Rpcs extends Rpc.Any, Breaker extends BreakerOptions | undefined = undefined>(
    group: RpcGroup.RpcGroup<Rpcs>,
    client: NoInfer<RpcClient.RpcClient<Rpcs, RpcClientError.RpcClientError>>,
    options: { readonly metrics?: Parameters<typeof callDuration>[1]; readonly circuitBreaker?: Breaker | undefined },
): RpcClient.RpcClient<Rpcs, RpcClientError.RpcClientError | (Breaker extends undefined ? never : RpcError)>;
function guardClient({ requests }: RpcGroup.RpcGroup<Rpc.Any>, client: Record.ReadonlyRecord<string, unknown>, { metrics, circuitBreaker }: { readonly metrics?: Parameters<typeof callDuration>[1]; readonly circuitBreaker?: BreakerOptions | undefined }): object {
    const calls = callDuration(METRIC_RPC_CLIENT_CALL_DURATION, metrics);
    const measure = (call: unknown, method: string) => (metrics !== undefined && (Effect.isEffect(call) || Stream.isStream(call)) ? calls.measure(call, { [ATTR_RPC_METHOD]: method }) : call);
    const guard = UndefinedOr.match(circuitBreaker, {
        onUndefined: () => Function.identity,
        onDefined:
            ({ breaker, key = Function.identity, classify = classifyExit, onRejection }) =>
            (call: unknown, method: string) => {
                const execute = <A, E, R>(effect: Effect.Effect<A, E, R>) =>
                    breaker
                        .execute(effect, { key: key(method), classify, onRejection })
                        .pipe(Effect.catchIf(isCircuitBreakerError, ({ reason }) => calls.measure(RpcError.of({ _tag: 'Unavailable', detail: reason.message, ...(isCircuitOpen(reason) && { retryAfter: reason.retryAfter }) }, method), { [ATTR_RPC_METHOD]: method })));
                return Match.value(call).pipe(
                    Match.when(Effect.isEffect, execute),
                    Match.when(Stream.isStream, <A, E, R>(stream: Stream.Stream<A, E, R>) => stream.pipe(openStream, execute, Stream.unwrap)),
                    Match.orElse(Function.identity),
                );
            },
    });
    return Record.fromIterableWith(requests.keys(), (method) => {
        const call = client[method];
        return [method, (...args: readonly unknown[]) => guard(measure(Predicate.isFunction(call) ? Reflect.apply(call, client, args) : call, method), method)];
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { guardClient };
