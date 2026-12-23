import { Cause, Effect, Exit, Function, Match, Option, Predicate, Pull, Record, Schema, Stream } from 'effect';
import { CircuitBreaker } from 'effect/persistence';
import { type RpcClient, RpcClientError, type RpcGroup } from 'effect/rpc';
import { RpcError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Options = Omit<Parameters<CircuitBreaker.CircuitBreaker['execute']>[1], 'key' | 'classify'> & { readonly key?: ((method: string) => string) | undefined; readonly classify?: CircuitBreaker.Classifier<unknown, unknown> | undefined };

// --- [OPERATIONS] ----------------------------------------------------------------------

const isClientError = Schema.is(RpcClientError.RpcClientError);
const isRpcError = Schema.is(RpcError);
const isCircuitBreakerError = Schema.is(CircuitBreaker.CircuitBreakerError);
const isCircuitOpen = Schema.is(CircuitBreaker.CircuitOpen);

const openStream = Effect.fnUntraced(function* <A, E, R>(stream: Stream.Stream<A, E, R>) {
    const pull = yield* Stream.toPull(stream);
    const first = yield* pull.pipe(Effect.asSome, Pull.catchDone(Function.constant(Effect.succeedNone)));
    return Option.match(first, { onNone: () => Stream.empty, onSome: (chunk) => Stream.concat(Stream.fromArray(chunk), pull.pipe(Effect.succeed, Stream.fromPull)) });
});

function withCircuitBreaker<Group extends RpcGroup.Any>(group: Group, client: NoInfer<RpcClient.FromGroup<Group, RpcClientError.RpcClientError>>, options?: Options): Effect.Effect<RpcClient.FromGroup<Group, RpcClientError.RpcClientError | RpcError>, never, CircuitBreaker.CircuitBreaker>;
function withCircuitBreaker(_group: unknown, client: Readonly<Record<string, unknown>>, options?: Options): Effect.Effect<object, never, CircuitBreaker.CircuitBreaker> {
    return CircuitBreaker.CircuitBreaker.useSync((breaker) =>
        Record.map(client, (call, method) => {
            const execute = <A, E, R>(effect: Effect.Effect<A, E, R>) =>
                breaker
                    .execute(effect, {
                        ...options,
                        key: options?.key?.(method) ?? method,
                        classify:
                            options?.classify ??
                            ((exit, { probe }) =>
                                Exit.match(exit, {
                                    onSuccess: () => CircuitBreaker.success,
                                    onFailure: (cause) => {
                                        const error = Cause.findErrorOption(cause).pipe(Option.getOrUndefined);
                                        return Cause.hasDies(cause) || isClientError(error)
                                            ? CircuitBreaker.failure()
                                            : Option.liftPredicate(error, isRpcError).pipe(
                                                  Option.map(({ reason }) =>
                                                      RpcError.fields.reason.matchOrElse(
                                                          reason,
                                                          { Unavailable: ({ retryAfter }) => CircuitBreaker.failure({ retryAfter }), DeadlineExceeded: () => CircuitBreaker.failure(), RateLimited: ({ retryAfter }) => (probe ? CircuitBreaker.failure({ retryAfter }) : CircuitBreaker.ignored) },
                                                          () => CircuitBreaker.ignored,
                                                      ),
                                                  ),
                                                  Option.getOrElse(() => CircuitBreaker.ignored),
                                              );
                                    },
                                })),
                    })
                    .pipe(Effect.catchIf(isCircuitBreakerError, ({ reason }) => RpcError.of({ _tag: 'Unavailable', detail: reason.message, ...(isCircuitOpen(reason) && { retryAfter: reason.retryAfter }) }, method)));
            const wrap = Match.type<unknown>().pipe(
                Match.when(Effect.isEffect, execute),
                Match.when(Stream.isStream, <A, E, R>(stream: Stream.Stream<A, E, R>) => stream.pipe(openStream, execute, Stream.unwrap)),
                Match.orElse(Function.identity),
            );
            return Predicate.isFunction(call) ? (...args: readonly unknown[]) => wrap(Reflect.apply(call, client, args)) : call;
        }),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { withCircuitBreaker };
