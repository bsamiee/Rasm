import { ATTR_ERROR_TYPE, ATTR_RPC_METHOD, ATTR_RPC_STATUS_CODE, ATTR_RPC_SYSTEM_NAME, ERROR_TYPE_VALUE_OTHER, METRIC_RPC_CLIENT_CALL_DURATION, METRIC_RPC_SERVER_CALL_DURATION } from '@opentelemetry/semantic-conventions';
import { Cause, Clock, Context, Duration, Effect, Exit, Function, Layer, Match, Metric, Option, Predicate, Result, Schema, SchemaTransformation, type Scope, Stream, String, UndefinedOr } from 'effect';
import { Headers } from 'effect/http';
import { CircuitBreaker as Breaker, RateLimiter } from 'effect/persistence';
import { RpcClient, RpcClientError, RpcMiddleware } from 'effect/rpc';
import { RpcError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type StreamBranch<Out, EAdd> = Out extends Stream.Stream<infer A, infer E, infer R> ? Stream.Stream<A, E | EAdd, R> : never;
type EffectBranch<Out, EAdd> = Out extends Effect.Effect<infer A, infer E, infer R> ? Effect.Effect<A, E | EAdd, R> : never;
type VoidEffectBranch<Out, EAdd> = Out extends Effect.Effect<infer _A, infer E, infer R> ? Effect.Effect<void, E | EAdd, R> : never;
interface StreamCallOptions<AsQueue extends boolean> {
    readonly asQueue?: AsQueue | undefined;
    readonly streamBufferSize?: number | undefined;
    readonly headers?: Headers.Input | undefined;
    readonly context?: Context.Context<never> | undefined;
}
interface UnaryCallOptions<Discard> {
    readonly headers?: Headers.Input | undefined;
    readonly context?: Context.Context<never> | undefined;
    readonly discard?: Discard | undefined;
}
type WithMethodError<F, EAdd> = F extends (input: infer Input, options?: infer _Options) => infer Out
    ? [StreamBranch<Out, EAdd>] extends [never]
        ? [Input, void] extends [void, Input]
            ? <const Discard = false>(input?: void, options?: UnaryCallOptions<Discard>) => Discard extends true ? VoidEffectBranch<Out, EAdd> : EffectBranch<Out, EAdd>
            : <const Discard = false>(input: Input, options?: UnaryCallOptions<Discard>) => Discard extends true ? VoidEffectBranch<Out, EAdd> : EffectBranch<Out, EAdd>
        : [Input, void] extends [void, Input]
          ? <const AsQueue extends boolean = false>(input?: void, options?: StreamCallOptions<AsQueue>) => AsQueue extends true ? EffectBranch<Out, EAdd> : StreamBranch<Out, EAdd>
          : <const AsQueue extends boolean = false>(input: Input, options?: StreamCallOptions<AsQueue>) => AsQueue extends true ? EffectBranch<Out, EAdd> : StreamBranch<Out, EAdd>
    : F;
type WrappedClient<C, EAdd> = C extends RpcClient.RpcClient<infer Rpcs, infer E> ? RpcClient.RpcClient<Rpcs, E | EAdd> : { readonly [K in keyof C]: WithMethodError<C[K], EAdd> };
type ServerContext = Parameters<RpcMiddleware.RpcMiddleware<never, RpcError, never>>[1];
interface ClientInterceptor {
    readonly stripHeader?: string | undefined;
    readonly onEffect: <A, E, R>(method: string, effect: Effect.Effect<A, E, R>, headers: Headers.Headers | undefined) => Effect.Effect<A, E | RpcError, R>;
    readonly onStream?: <A, E, R>(method: string, stream: Stream.Stream<A, E, R>, headers: Headers.Headers | undefined) => Stream.Stream<A, E | RpcError, R>;
}
interface AuthId<I, Name extends string> extends Context.ServiceClass.Shape<Name, RpcMiddleware.RpcMiddleware<I, RpcError, never>> {
    readonly [RpcMiddleware.TypeId]: {
        readonly error: typeof RpcError;
        readonly provides: I;
        readonly requires: never;
        readonly clientError: never;
    };
}
interface AuthMiddleware<I, S, Name extends string> extends RpcMiddleware.ServiceClass<AuthId<I, Name>, Name, I, typeof RpcError, never, never, false> {
    readonly server: <R = never>(verify: (context: ServerContext) => Effect.Effect<S, RpcError, R | Scope.Scope>) => Layer.Layer<AuthId<I, Name>, never, R>;
    readonly bearer: <R = never>(verify: (token: string, context: ServerContext) => Effect.Effect<S, RpcError, R | Scope.Scope>) => Layer.Layer<AuthId<I, Name>, never, R>;
    readonly client: <R = never>(token: string | Effect.Effect<string, RpcError, R>, header?: string) => Layer.Layer<RpcMiddleware.ForClient<AuthId<I, Name>>, never, R>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const RPC_SYSTEM = 'effect_rpc';
const DEADLINE_HEADER = 'rpc-deadline-ms';
const DURATION_BUCKETS = [0.0001, 0.00025, 0.0005, 0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 7.5, 10, 30, 60] as const;

const isRpcError = Schema.is(RpcError);
const isRpcClientError = Schema.is(RpcClientError.RpcClientError);
const isCircuitBreakerError = Schema.is(Breaker.CircuitBreakerError);
const minDuration = UndefinedOr.makeReducer(Duration.CombinerMin);
const decodeDeadlineMillis = Schema.decodeOption(Schema.String.check(Schema.isPattern(/^-?\d+$/u)).pipe(Schema.decodeTo(Schema.Int, SchemaTransformation.numberFromString)));
const decodeHeaderRecord = Schema.decodeUnknownOption(Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Array(Schema.String), Schema.Undefined])));
const decodeHeaderEntries = Schema.decodeUnknownOption(Schema.Array(Schema.Tuple([Schema.String, Schema.String])));
const serverDuration = Metric.mapInput(Metric.histogram(METRIC_RPC_SERVER_CALL_DURATION, { description: 'Duration of inbound RPC calls in seconds', boundaries: DURATION_BUCKETS }), Duration.toSeconds);
const clientDuration = Metric.mapInput(Metric.histogram(METRIC_RPC_CLIENT_CALL_DURATION, { description: 'Duration of outbound RPC calls in seconds', boundaries: DURATION_BUCKETS }), Duration.toSeconds);

// --- [SERVICES] ------------------------------------------------------------------------

class Telemetry extends RpcMiddleware.Service<Telemetry>()('@rasm/rpc/middleware/Telemetry') {
    static readonly server = Layer.succeed(Telemetry, (effect, { rpc }) => measureEffect(serverDuration, rpc._tag, effect));

    static readonly onRequest = <X, E, R>(effect: Effect.Effect<X, E, R>, request: { readonly tag: string }): Effect.Effect<X, E, R> => measureEffect(serverDuration, request.tag, effect);

    static readonly wrapClient = <C extends object>(client: C): C =>
        wrapRpcClient(client, {
            onEffect: (method, effect) => measureEffect(clientDuration, method, effect),
            onStream: (method, stream) => measureStream(clientDuration, method, stream),
        });
}

class Deadline extends RpcMiddleware.Service<Deadline>()('@rasm/rpc/middleware/Deadline', { error: RpcError }) {
    static readonly server = (options?: { readonly default?: Duration.Input | undefined; readonly max?: Duration.Input | undefined }) => {
        const fallback = UndefinedOr.map(options?.default, Duration.fromInputUnsafe);
        const cap = UndefinedOr.map(options?.max, Duration.fromInputUnsafe);
        return Layer.succeed(
            Deadline,
            Effect.fnUntraced(function* (effect, { headers, rpc }) {
                const incoming = yield* Effect.fromResult(parseDeadlineHeader(headers, rpc._tag));
                const duration = minDuration.combine(incoming ?? fallback, cap);
                return duration !== undefined && Duration.isFinite(duration) ? yield* enforceTimeout(effect, duration, rpc._tag) : yield* effect;
            }),
        );
    };

    static readonly wrapClient = <C extends object>(client: C, timeout: Duration.Input): WrappedClient<C, RpcError> => {
        const configured = Duration.fromInputUnsafe(timeout);
        return wrapRpcClient<C, RpcError>(client, {
            stripHeader: DEADLINE_HEADER,
            onEffect: Effect.fnUntraced(function* (method, effect, headers) {
                const active = yield* effectiveClientDeadline(headers, configured, method);
                return active === null ? yield* effect : yield* enforceTimeout(RpcClient.withHeaders(effect, stampHeader(active.duration)), active.duration, method);
            }),
            onStream: (method, stream, headers) =>
                Stream.unwrap(
                    Effect.map(effectiveClientDeadline(headers, configured, method), (active) =>
                        active === null
                            ? stream
                            : stream.pipe(
                                  Stream.provideService(RpcClient.CurrentHeaders, Headers.merge(active.current, active.duration.pipe(stampHeader, Headers.fromInput))),
                                  Stream.interruptWhen(Effect.sleep(active.duration).pipe(Effect.andThen(RpcError.of({ _tag: 'DeadlineExceeded', duration: active.duration }, method)))),
                              ),
                    ),
                ),
        });
    };
}

class RateLimit extends RpcMiddleware.Service<RateLimit>()('@rasm/rpc/middleware/RateLimit', { error: RpcError }) {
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
                        Effect.catchTag('RateLimiterError', ({ reason }) =>
                            Match.valueTags(reason, {
                                RateLimitExceeded: ({ retryAfter }) => RpcError.of({ _tag: 'RateLimited', retryAfter }, context.rpc._tag)(),
                                RateLimitStoreError: RpcError.of({ _tag: 'Unavailable', detail: 'rate limiter unavailable' }, context.rpc._tag),
                            }),
                        ),
                    ),
            ),
        );
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const errorAttributes = (cause: Cause.Cause<unknown>): Readonly<Record<string, string>> => {
    if (Cause.hasInterruptsOnly(cause)) {
        return { [ATTR_ERROR_TYPE]: 'cancelled' };
    }
    const value = cause.pipe(
        Cause.findErrorOption,
        Option.orElse(() => cause.pipe(Cause.findDefect, Option.getSuccess)),
        Option.getOrUndefined,
    );
    if (value === undefined) {
        return { [ATTR_ERROR_TYPE]: ERROR_TYPE_VALUE_OTHER };
    }
    if (isRpcError(value)) {
        return { [ATTR_ERROR_TYPE]: value.reason._tag, [ATTR_RPC_STATUS_CODE]: `${value.code}` };
    }
    if (Predicate.hasProperty(value, 'reason') && Predicate.hasProperty(value.reason, '_tag') && Predicate.isString(value.reason._tag)) {
        return { [ATTR_ERROR_TYPE]: value.reason._tag };
    }
    if (Predicate.hasProperty(value, '_tag') && Predicate.isString(value._tag)) {
        return { [ATTR_ERROR_TYPE]: value._tag };
    }
    return { [ATTR_ERROR_TYPE]: Error.isError(value) && String.isNonEmpty(value.name) ? value.name : ERROR_TYPE_VALUE_OTHER };
};

const recordDuration = (histogram: Metric.Histogram<Duration.Duration>, method: string, elapsed: Duration.Duration, exit: Exit.Exit<unknown, unknown>) => {
    const base = { [ATTR_RPC_SYSTEM_NAME]: RPC_SYSTEM, [ATTR_RPC_METHOD]: method };
    const attributes = Exit.isFailure(exit) ? { ...base, ...errorAttributes(exit.cause) } : base;
    return Metric.update(Metric.withAttributes(histogram, attributes), elapsed);
};

const measureEffect = <A, E, R>(histogram: Metric.Histogram<Duration.Duration>, method: string, effect: Effect.Effect<A, E, R>) =>
    Effect.uninterruptibleMask(
        Effect.fnUntraced(function* (restore) {
            const [elapsed, exit] = yield* restore(effect).pipe(Effect.exit, Effect.timed);
            yield* recordDuration(histogram, method, elapsed, exit);
            return yield* exit;
        }),
    );

const measureStream = <A, E, R>(histogram: Metric.Histogram<Duration.Duration>, method: string, stream: Stream.Stream<A, E, R>) =>
    Stream.unwrap(
        Clock.Clock.useSync((clock) => {
            const started = clock.monotonicTimeNanosUnsafe();
            return Stream.onExit(stream, (exit) => recordDuration(histogram, method, Duration.nanos(clock.monotonicTimeNanosUnsafe() - started), exit));
        }),
    );

const parseDeadlineHeader = (headers: Headers.Headers, subject: string): Result.Result<Duration.Duration | undefined, RpcError> => {
    const raw = Option.getOrUndefined(Headers.get(headers, DEADLINE_HEADER));
    if (raw === undefined) {
        return Result.succeed(undefined);
    }
    const millis = Option.getOrUndefined(decodeDeadlineMillis(raw.trim()));
    if (millis === undefined) {
        return Result.fail(RpcError.of({ _tag: 'InvalidArgument', detail: `invalid ${DEADLINE_HEADER} header` }, subject)());
    }
    return millis <= 0 ? Result.fail(RpcError.of({ _tag: 'DeadlineExceeded', duration: Duration.zero }, subject)()) : Result.succeed(Duration.millis(millis));
};

const enforceTimeout = <A, E, R>(effect: Effect.Effect<A, E, R>, duration: Duration.Duration, subject: string): Effect.Effect<A, E | RpcError, R> =>
    Duration.isLessThanOrEqualTo(duration, Duration.zero) ? RpcError.of({ _tag: 'DeadlineExceeded', duration }, subject)() : Effect.timeoutOrElse(effect, { duration, orElse: RpcError.of({ _tag: 'DeadlineExceeded', duration }, subject) });

const effectiveClientDeadline = Effect.fnUntraced(function* (callHeaders: Headers.Headers | undefined, configured: Duration.Duration, subject: string) {
    const current = yield* RpcClient.CurrentHeaders;
    const currentDeadline = yield* Effect.fromResult(parseDeadlineHeader(current, subject));
    const callDeadline = callHeaders === undefined ? undefined : yield* Effect.fromResult(parseDeadlineHeader(callHeaders, subject));
    const incoming = minDuration.combine(currentDeadline, callDeadline);
    const duration = incoming === undefined ? configured : Duration.min(incoming, configured);
    if (!Duration.isFinite(duration)) {
        return null;
    }
    if (Duration.isLessThanOrEqualTo(duration, Duration.zero)) {
        return yield* RpcError.of({ _tag: 'DeadlineExceeded', duration }, subject)();
    }
    return { current, duration };
});

const stampHeader = (duration: Duration.Duration) => ({ [DEADLINE_HEADER]: `${Math.max(1, Math.ceil(Duration.toMillis(duration)))}` });

const classifyClientExit: Breaker.Classifier<unknown, unknown> = (exit, { probe }) => {
    if (Exit.isSuccess(exit)) {
        return Breaker.success;
    }
    if (Cause.hasInterruptsOnly(exit.cause)) {
        return Breaker.ignored;
    }
    const failure = exit.cause.pipe(Cause.findErrorOption, Option.getOrUndefined);
    if (failure === undefined) {
        return Cause.hasDies(exit.cause) ? Breaker.failure() : Breaker.ignored;
    }
    if (isRpcClientError(failure)) {
        return Breaker.failure();
    }
    if (!isRpcError(failure)) {
        return Breaker.ignored;
    }
    return RpcError.fields.reason.matchOrElse(
        failure.reason,
        {
            Unavailable: ({ retryAfter }) => Breaker.failure({ retryAfter }),
            DeadlineExceeded: () => Breaker.failure(),
            RateLimited: ({ retryAfter }) => (probe ? Breaker.failure({ retryAfter }) : Breaker.ignored),
        },
        () => Breaker.ignored,
    );
};

const readHeaders = (options: unknown): Headers.Headers | undefined => {
    if (!Predicate.hasProperty(options, 'headers')) {
        return undefined;
    }
    if (Headers.isHeaders(options.headers)) {
        return options.headers;
    }
    if (Predicate.isIterable(options.headers)) {
        return Option.getOrUndefined(Option.map(decodeHeaderEntries([...options.headers]), Headers.fromInput));
    }
    return Option.getOrUndefined(Option.map(decodeHeaderRecord(options.headers), Headers.fromInput));
};

const isClientEffect = (value: unknown): value is Effect.Effect<unknown, never> => Effect.isEffect(value);
const isClientStream = (value: unknown): value is Stream.Stream<unknown, never> => Stream.isStream(value);

function wrapRpcClient<C extends object, EAdd = never>(client: C, interceptor: ClientInterceptor): [EAdd] extends [never] ? C : WrappedClient<C, EAdd>;
function wrapRpcClient(client: object, interceptor: ClientInterceptor): object {
    const cache = new Map<string, (...args: readonly unknown[]) => unknown>();
    return new Proxy(client, {
        get(target, property, receiver) {
            const raw: unknown = Reflect.get(target, property, receiver);
            if (!Predicate.isString(property) || !Predicate.isFunction(raw)) {
                return raw;
            }
            return cache.getOrInsertComputed(property, () => (...args: readonly unknown[]) => {
                const headers = readHeaders(args[1]);
                const callArgs = interceptor.stripHeader !== undefined && headers !== undefined && Headers.has(headers, interceptor.stripHeader) && Predicate.isObject(args[1]) ? [args[0], { ...args[1], headers: Headers.remove(headers, interceptor.stripHeader) }, ...args.slice(2)] : args;
                const result: unknown = Reflect.apply(raw, target, callArgs);
                if (isClientEffect(result)) {
                    return interceptor.onEffect(property, result, headers);
                }
                return interceptor.onStream !== undefined && isClientStream(result) ? interceptor.onStream(property, result, headers) : result;
            });
        },
    });
}

const circuitBreaker = Effect.fnUntraced(function* <C extends object>(
    client: C,
    options?: Omit<Parameters<Breaker.CircuitBreaker['execute']>[1], 'key' | 'classify'> & {
        readonly key?: ((method: string) => string) | undefined;
        readonly classify?: Breaker.Classifier<unknown, unknown> | undefined;
    },
): Effect.fn.Return<WrappedClient<C, RpcError>, never, Breaker.CircuitBreaker> {
    const breaker = yield* Breaker.CircuitBreaker;
    const classify = options?.classify ?? classifyClientExit;
    return wrapRpcClient<C, RpcError>(client, {
        onEffect: (method, effect) =>
            breaker.execute(effect, { key: options?.key === undefined ? method : options.key(method), onRejection: options?.onRejection, classify }).pipe(
                Effect.catchIf(isCircuitBreakerError, ({ reason }) =>
                    Match.valueTags(reason, {
                        CircuitOpen: ({ retryAfter }) => RpcError.of({ _tag: 'Unavailable', detail: 'circuit open', retryAfter }, method)(),
                        CircuitHalfOpen: RpcError.of({ _tag: 'Unavailable', detail: 'circuit half-open' }, method),
                        CircuitBreakerStoreError: RpcError.of({ _tag: 'Unavailable', detail: 'circuit breaker unavailable' }, method),
                    }),
                ),
            ),
    });
});

const auth = <I, S, const Name extends string>(tag: Context.Key<I, S>, id: Name): AuthMiddleware<I, S, Name> => {
    class Auth extends RpcMiddleware.Service<AuthId<I, Name>, { readonly provides: I }>()(id, { error: RpcError }) {}
    const server = <R = never>(verify: (context: ServerContext) => Effect.Effect<S, RpcError, R | Scope.Scope>): Layer.Layer<AuthId<I, Name>, never, R> =>
        Layer.effect(
            Auth,
            Effect.map(
                Effect.context<R>(),
                (captured) => (effect, context) =>
                    Effect.provideServiceEffect(
                        effect,
                        tag,
                        Effect.updateContext(verify(context), (requestContext: Context.Context<Scope.Scope>) => Context.merge(captured, requestContext)),
                    ),
            ),
        );
    const bearer = <R = never>(verify: (token: string, context: ServerContext) => Effect.Effect<S, RpcError, R | Scope.Scope>) =>
        server(
            Effect.fnUntraced(function* (context) {
                const raw = Headers.get(context.headers, 'authorization');
                if (Option.isNone(raw)) {
                    return yield* RpcError.of({ _tag: 'Unauthorized', detail: 'missing authorization header' }, context.rpc._tag)();
                }
                const token = /^Bearer[ \t]+(?<token>\S+)$/iu.exec(raw.value.trim())?.groups?.['token'];
                if (token === undefined) {
                    return yield* RpcError.of({ _tag: 'Unauthorized', detail: 'invalid bearer token' }, context.rpc._tag)();
                }
                return yield* verify(token, context);
            }),
        );
    const client = <R = never>(token: string | Effect.Effect<string, RpcError, R>, header?: string): Layer.Layer<RpcMiddleware.ForClient<AuthId<I, Name>>, never, R> => {
        const key = header ?? 'authorization';
        const format = header === undefined ? (value: string) => `Bearer ${value}` : Function.identity;
        const resolveToken = Predicate.isString(token) ? Effect.succeed(format(token)) : Effect.map(token, format);
        return RpcMiddleware.layerClient(Auth, ({ next, request }) => Effect.flatMap(resolveToken, (value) => next({ ...request, headers: Headers.set(request.headers, key, value) })));
    };
    return Object.assign(Auth, { server, bearer, client });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Middleware = {
    Telemetry,
    Deadline,
    RateLimit,
    circuitBreaker,
    auth,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Middleware };
