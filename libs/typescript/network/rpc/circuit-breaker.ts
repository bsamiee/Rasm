import { Cause, Effect, Exit, Function, Match, Option, Predicate, Pull, Record, Schema, Stream } from 'effect';
import { CircuitBreaker } from 'effect/persistence';
import { type RpcClient, RpcClientError, type RpcGroup } from 'effect/rpc';
import { RpcError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Options = Omit<Parameters<CircuitBreaker.CircuitBreaker['execute']>[1], 'key' | 'classify'> & {
    readonly key?: ((method: string) => string) | undefined;
    readonly classify?: CircuitBreaker.Classifier<unknown, unknown> | undefined;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const isClientError = Schema.is(RpcClientError.RpcClientError);
const isRpcError = Schema.is(RpcError);
const isCircuitBreakerError = Schema.is(CircuitBreaker.CircuitBreakerError);
const isCircuitOpen = Schema.is(CircuitBreaker.CircuitOpen);

function withCircuitBreaker<Group extends RpcGroup.Any>(group: Group, client: NoInfer<RpcClient.FromGroup<Group, RpcClientError.RpcClientError>>, options?: Options): Effect.Effect<RpcClient.FromGroup<Group, RpcClientError.RpcClientError | RpcError>, never, CircuitBreaker.CircuitBreaker>;
function withCircuitBreaker(_group: unknown, client: Readonly<Record<string, unknown>>, options?: Options): Effect.Effect<object, never, CircuitBreaker.CircuitBreaker> {
    return CircuitBreaker.CircuitBreaker.useSync((breaker) => {
        const execute = <A, E, R>(method: string, effect: Effect.Effect<A, E, R>) =>
            breaker
                .execute(effect, {
                    ...options,
                    key: options?.key?.(method) ?? method,
                    classify:
                        options?.classify ??
                        ((exit: Exit.Exit<unknown, unknown>, { probe }: { readonly probe: boolean }) =>
                            Exit.match(exit, {
                                onSuccess: () => CircuitBreaker.success,
                                onFailure: (cause) =>
                                    Match.value({ dies: Cause.hasDies(cause), error: cause.pipe(Cause.findErrorOption, Option.getOrUndefined) }).pipe(
                                        Match.whenOr({ dies: true }, { error: isClientError }, () => CircuitBreaker.failure()),
                                        Match.when({ error: isRpcError }, ({ error: { reason } }) =>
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
                                    ),
                            })),
                })
                .pipe(Effect.catchIf(isCircuitBreakerError, ({ reason }) => RpcError.of(RpcError.fields.reason.cases.Unavailable.make({ detail: reason.message, ...(isCircuitOpen(reason) && { retryAfter: reason.retryAfter }) }), method)));
        const opened = Effect.fnUntraced(function* <A, E>(stream: Stream.Stream<A, E>) {
            const pull = yield* Stream.toPull(stream);
            return Option.match(yield* pull.pipe(Effect.asSome, Pull.catchDone(Function.constant(Effect.succeedNone))), {
                onNone: () => Stream.empty,
                onSome: (first) => Stream.concat(Stream.fromArray(first), pull.pipe(Effect.succeed, Stream.fromPull)),
            });
        });
        return Record.map(client, (call, method) =>
            Predicate.isFunction(call)
                ? (...args: readonly unknown[]) =>
                      Match.value<unknown>(Reflect.apply(call, client, args)).pipe(
                          Match.when(
                              (result: unknown): result is Effect.Effect<unknown> => Effect.isEffect(result),
                              (effect) => execute(method, effect),
                          ),
                          Match.when(
                              (result: unknown): result is Stream.Stream<unknown> => Stream.isStream(result),
                              (stream) => Stream.unwrap(execute(method, opened(stream))),
                          ),
                          Match.orElse(Function.identity),
                      )
                : call,
        );
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { withCircuitBreaker };
