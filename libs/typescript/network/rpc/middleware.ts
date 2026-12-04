import { ATTR_ERROR_TYPE, ATTR_RPC_METHOD, ATTR_RPC_STATUS_CODE, ATTR_RPC_SYSTEM_NAME, ERROR_TYPE_VALUE_OTHER, METRIC_RPC_CLIENT_CALL_DURATION, METRIC_RPC_SERVER_CALL_DURATION } from '@opentelemetry/semantic-conventions';
import { Array, Cause, Clock, Context, Duration, Effect, Exit, Function, Layer, Match, Metric, Option, Predicate, Result, Schema, type Scope, Stream, String } from 'effect';
import { Headers } from 'effect/http';
import { CircuitBreaker as Breaker, RateLimiter } from 'effect/persistence';
import { type Rpc, RpcClient, RpcClientError, RpcMiddleware } from 'effect/rpc';
import { RpcError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type ServerContext = Parameters<RpcMiddleware.RpcMiddleware<never, RpcError, never>>[1];
interface ClientInterceptor {
    readonly onEffect: <A, E, R>(method: string, effect: Effect.Effect<A, E, R>, headers: Option.Option<Headers.Headers>) => Effect.Effect<A, E | RpcError, R>;
    readonly onStream?: <A, E, R>(method: string, stream: Stream.Stream<A, E, R>, headers: Option.Option<Headers.Headers>) => Stream.Stream<A, E | RpcError, R>;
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
const serverDuration = Metric.mapInput(Metric.histogram(METRIC_RPC_SERVER_CALL_DURATION, { description: 'Duration of inbound RPC calls in seconds', boundaries: DURATION_BUCKETS }), Duration.toSeconds);
const clientDuration = Metric.mapInput(Metric.histogram(METRIC_RPC_CLIENT_CALL_DURATION, { description: 'Duration of outbound RPC calls in seconds', boundaries: DURATION_BUCKETS }), Duration.toSeconds);

// --- [SERVICES] ------------------------------------------------------------------------

class Telemetry extends RpcMiddleware.Service<Telemetry>()('@rasm/rpc/middleware/Telemetry') {
    static readonly server = Layer.succeed(Telemetry, (effect, { rpc }) => measureEffect(serverDuration, rpc._tag, effect));

    static readonly onRequest = <X, E, R>(effect: Effect.Effect<X, E, R>, request: { readonly tag: string }): Effect.Effect<X, E, R> => measureEffect(serverDuration, request.tag, effect);

    static readonly wrapClient = <Rpcs extends Rpc.Any, E>(client: RpcClient.RpcClient<Rpcs, E>): RpcClient.RpcClient<Rpcs, E> =>
        wrapRpcClient<Rpcs, E, never>(client, {
            onEffect: (method, effect) => measureEffect(clientDuration, method, effect),
            onStream: (method, stream) => measureStream(clientDuration, method, stream),
        });
}

class Deadline extends RpcMiddleware.Service<Deadline>()('@rasm/rpc/middleware/Deadline', { error: RpcError }) {
    static readonly header = DEADLINE_HEADER;

    static readonly server = (options?: { readonly default?: Duration.Input | undefined; readonly max?: Duration.Input | undefined }) => {
        const fallback = Option.map(Option.fromUndefinedOr(options?.default), Duration.fromInputUnsafe);
        const cap = Option.map(Option.fromUndefinedOr(options?.max), Duration.fromInputUnsafe);
        return Layer.succeed(Deadline, (effect, { headers, rpc }) => applyServerDeadline(effect, headers, fallback, cap, rpc._tag));
    };

    static readonly wrapClient = <Rpcs extends Rpc.Any, E>(client: RpcClient.RpcClient<Rpcs, E>, timeout: Duration.Input): RpcClient.RpcClient<Rpcs, E | RpcError> => {
        const configured = Duration.fromInputUnsafe(timeout);
        return wrapRpcClient<Rpcs, E, RpcError>(client, {
            onEffect: (method, effect, headers) => applyClientDeadline(effect, headers, configured, method),
            onStream: (method, stream, headers) => applyClientStreamDeadline(stream, headers, configured, method),
        });
    };
}

class RateLimit extends RpcMiddleware.Service<RateLimit>()('@rasm/rpc/middleware/RateLimit', { error: RpcError }) {
    static readonly server = (options: {
        readonly limit: number;
        readonly window: Duration.Input;
        readonly algorithm?: 'fixed-window' | 'token-bucket' | undefined;
        readonly onExceeded?: 'fail' | 'delay' | undefined;
        readonly tokens?: number | undefined;
        readonly key?: ((context: ServerContext) => string) | undefined;
    }) =>
        Layer.effect(
            RateLimit,
            Effect.map(RateLimiter.makeWithRateLimiter, (withLimiter) => (effect, context) => {
                const key = options.key === undefined ? context.rpc._tag : options.key(context);
                return withLimiter({ key, limit: options.limit, window: options.window, algorithm: options.algorithm, onExceeded: options.onExceeded, tokens: options.tokens })(effect).pipe(Effect.catchTag('RateLimiterError', ({ reason }) => mapRateLimitError(reason, context.rpc._tag)));
            }),
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const errorAttributesForValue = (value: unknown): Readonly<Record<string, string>> => {
    if (isRpcError(value)) {
        return { [ATTR_ERROR_TYPE]: value.reason._tag, [ATTR_RPC_STATUS_CODE]: `${value.code}` };
    }
    if (Predicate.hasProperty(value, 'reason') && Predicate.hasProperty(value.reason, '_tag') && Predicate.isString(value.reason._tag)) {
        return { [ATTR_ERROR_TYPE]: value.reason._tag };
    }
    if (Predicate.hasProperty(value, '_tag') && Predicate.isString(value._tag)) {
        return { [ATTR_ERROR_TYPE]: value._tag };
    }
    if (Error.isError(value) && String.isNonEmpty(value.name)) {
        return { [ATTR_ERROR_TYPE]: value.name };
    }
    return { [ATTR_ERROR_TYPE]: ERROR_TYPE_VALUE_OTHER };
};

const errorAttributes = (cause: Cause.Cause<unknown>): Readonly<Record<string, string>> => {
    if (Cause.hasInterruptsOnly(cause)) {
        return { [ATTR_ERROR_TYPE]: 'cancelled' };
    }
    const failure = Cause.findErrorOption(cause);
    if (Option.isSome(failure)) {
        return errorAttributesForValue(failure.value);
    }
    const defect = Cause.findDefect(cause);
    if (Result.isSuccess(defect)) {
        return errorAttributesForValue(defect.success);
    }
    return { [ATTR_ERROR_TYPE]: ERROR_TYPE_VALUE_OTHER };
};

const recordDuration = (histogram: Metric.Histogram<Duration.Duration>, method: string, elapsed: Duration.Duration, exit: Exit.Exit<unknown, unknown>) => {
    const base = { [ATTR_RPC_SYSTEM_NAME]: RPC_SYSTEM, [ATTR_RPC_METHOD]: method };
    const attributes = Exit.isFailure(exit) ? { ...base, ...errorAttributes(exit.cause) } : base;
    return Metric.update(Metric.withAttributes(histogram, attributes), elapsed);
};

const measureEffect = <A, E, R>(histogram: Metric.Histogram<Duration.Duration>, method: string, effect: Effect.Effect<A, E, R>) =>
    Effect.uninterruptibleMask((restore) =>
        restore(effect).pipe(
            Effect.exit,
            Effect.timed,
            Effect.tap(([elapsed, exit]) => recordDuration(histogram, method, elapsed, exit)),
            Effect.flatMap(([, exit]) => exit),
        ),
    );

const measureStream = <A, E, R>(histogram: Metric.Histogram<Duration.Duration>, method: string, stream: Stream.Stream<A, E, R>) =>
    Stream.unwrap(Clock.Clock.use((clock) => clock.monotonicTimeNanos).pipe(Effect.map((started) => Stream.onExit(stream, (exit) => Clock.Clock.use((clock) => clock.monotonicTimeNanos).pipe(Effect.flatMap((ended) => recordDuration(histogram, method, Duration.nanos(ended > started ? ended - started : 0n), exit)))))));

const parseDeadlineHeader = (headers: Headers.Headers, subject: string): Result.Result<Option.Option<Duration.Duration>, RpcError> => {
    const raw = Headers.get(headers, DEADLINE_HEADER);
    if (Option.isNone(raw)) {
        return Result.succeed(Option.none());
    }
    const trimmed = raw.value.trim();
    if (!/^-?\d+$/u.test(trimmed)) {
        return Result.fail(RpcError.of({ _tag: 'InvalidArgument', detail: `invalid ${DEADLINE_HEADER} header` }, subject)());
    }
    const millis = Number(trimmed);
    if (!Number.isSafeInteger(millis)) {
        return Result.fail(RpcError.of({ _tag: 'InvalidArgument', detail: `invalid ${DEADLINE_HEADER} header` }, subject)());
    }
    return millis <= 0 ? Result.fail(RpcError.of({ _tag: 'DeadlineExceeded', duration: Duration.zero }, subject)()) : Duration.millis(millis).pipe(Option.some, Result.succeed);
};

const resolveDeadline = (incoming: Option.Option<Duration.Duration>, fallback: Option.Option<Duration.Duration>, cap: Option.Option<Duration.Duration>) => {
    const candidates = Array.getSomes([Option.orElse(incoming, () => fallback), cap]);
    return Option.filter(
        Array.match(candidates, {
            onEmpty: Option.none<Duration.Duration>,
            onNonEmpty: ([head, ...tail]) => Option.some(tail.reduce(Duration.min, head)),
        }),
        Duration.isFinite,
    );
};

const enforceTimeout = <A, E, R>(effect: Effect.Effect<A, E, R>, duration: Duration.Duration, subject: string): Effect.Effect<A, E | RpcError, R> =>
    Duration.isLessThanOrEqualTo(duration, Duration.zero) ? RpcError.of({ _tag: 'DeadlineExceeded', duration }, subject)() : Effect.timeoutOrElse(effect, { duration, orElse: RpcError.of({ _tag: 'DeadlineExceeded', duration }, subject) });

const applyServerDeadline = <A, E, R>(effect: Effect.Effect<A, E, R>, headers: Headers.Headers, fallback: Option.Option<Duration.Duration>, cap: Option.Option<Duration.Duration>, subject: string) =>
    Effect.fromResult(parseDeadlineHeader(headers, subject)).pipe(
        Effect.flatMap((incoming) =>
            Option.match(resolveDeadline(incoming, fallback, cap), {
                onNone: Function.constant(effect),
                onSome: (duration) => enforceTimeout(effect, duration, subject),
            }),
        ),
    );

const effectiveClientDeadline = Effect.fnUntraced(function* (callHeaders: Option.Option<Headers.Headers>, configured: Duration.Duration, subject: string) {
    const current = yield* RpcClient.CurrentHeaders;
    const merged = Option.match(callHeaders, { onNone: Function.constant(current), onSome: (extra) => Headers.merge(current, extra) });
    const incoming = yield* Effect.fromResult(parseDeadlineHeader(merged, subject));
    const chosen = Option.match(incoming, { onNone: Function.constant(configured), onSome: (existing) => Duration.min(existing, configured) });
    if (!Duration.isFinite(chosen)) {
        return Option.none<{ readonly current: Headers.Headers; readonly duration: Duration.Duration }>();
    }
    if (Duration.isLessThanOrEqualTo(chosen, Duration.zero)) {
        return yield* RpcError.of({ _tag: 'DeadlineExceeded', duration: chosen }, subject)();
    }
    return Option.some({ current, duration: chosen });
});

const stampHeader = (duration: Duration.Duration) => ({ [DEADLINE_HEADER]: `${Math.max(1, Math.ceil(Duration.toMillis(duration)))}` });

const applyClientDeadline = <A, E, R>(effect: Effect.Effect<A, E, R>, callHeaders: Option.Option<Headers.Headers>, configured: Duration.Duration, method: string): Effect.Effect<A, E | RpcError, R> =>
    effectiveClientDeadline(callHeaders, configured, method).pipe(
        Effect.flatMap(
            Option.match({
                onNone: Function.constant(effect),
                onSome: ({ duration }) => enforceTimeout(RpcClient.withHeaders(effect, stampHeader(duration)), duration, method),
            }),
        ),
    );

const applyClientStreamDeadline = <A, E, R>(stream: Stream.Stream<A, E, R>, callHeaders: Option.Option<Headers.Headers>, configured: Duration.Duration, method: string): Stream.Stream<A, E | RpcError, R> =>
    Stream.unwrap(
        effectiveClientDeadline(callHeaders, configured, method).pipe(
            Effect.map(
                Option.match({
                    onNone: Function.constant(stream),
                    onSome: ({ current, duration }) => stream.pipe(Stream.provideService(RpcClient.CurrentHeaders, Headers.merge(current, duration.pipe(stampHeader, Headers.fromInput))), Stream.interruptWhen(Effect.sleep(duration).pipe(Effect.andThen(RpcError.of({ _tag: 'DeadlineExceeded', duration }, method))))),
                }),
            ),
        ),
    );

const mapRateLimitError = (reason: RateLimiter.RateLimiterErrorReason, subject: string) =>
    Match.valueTags(reason, {
        RateLimitExceeded: ({ retryAfter }) => RpcError.of({ _tag: 'RateLimited', retryAfter }, subject)(),
        RateLimitStoreError: RpcError.of({ _tag: 'Unavailable', detail: 'rate limiter unavailable' }, subject),
    });

const mapBreakerError = (reason: Breaker.CircuitBreakerErrorReason, subject: string) =>
    Match.valueTags(reason, {
        CircuitOpen: ({ retryAfter }) => RpcError.of({ _tag: 'Unavailable', detail: 'circuit open', retryAfter }, subject)(),
        CircuitHalfOpen: RpcError.of({ _tag: 'Unavailable', detail: 'circuit half-open' }, subject),
        CircuitBreakerStoreError: RpcError.of({ _tag: 'Unavailable', detail: 'circuit breaker unavailable' }, subject),
    });

const classifyClientExit: Breaker.Classifier<unknown, unknown> = (exit, { probe }) => {
    if (Exit.isSuccess(exit)) {
        return Breaker.success;
    }
    if (Cause.hasInterruptsOnly(exit.cause)) {
        return Breaker.ignored;
    }
    const failure = Cause.findErrorOption(exit.cause);
    if (Option.isSome(failure)) {
        if (isRpcClientError(failure.value)) {
            return Breaker.failure();
        }
        if (isRpcError(failure.value)) {
            return RpcError.fields.reason.matchOrElse(
                failure.value.reason,
                {
                    Unavailable: ({ retryAfter }) => Breaker.failure({ retryAfter }),
                    DeadlineExceeded: () => Breaker.failure(),
                    RateLimited: ({ retryAfter }) => (probe ? Breaker.failure({ retryAfter }) : Breaker.ignored),
                },
                () => Breaker.ignored,
            );
        }
        return Breaker.ignored;
    }
    return Cause.hasDies(exit.cause) ? Breaker.failure() : Breaker.ignored;
};

const HeadersInputSchema = Schema.Union([Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Array(Schema.String), Schema.Undefined])), Schema.Array(Schema.Tuple([Schema.String, Schema.String]))]);
const decodeHeadersInput = Schema.decodeUnknownOption(HeadersInputSchema);

const readHeadersOption = (options: unknown): Option.Option<Headers.Headers> => {
    if (!Predicate.hasProperty(options, 'headers')) {
        return Option.none();
    }
    if (Headers.isHeaders(options.headers)) {
        return Option.some(options.headers);
    }
    return Option.map(decodeHeadersInput(options.headers), Headers.fromInput);
};

const isClientEffect = (value: unknown): value is Effect.Effect<unknown, never> => Effect.isEffect(value);
const isClientStream = (value: unknown): value is Stream.Stream<unknown, never> => Stream.isStream(value);

const wrapRpcClient = <Rpcs extends Rpc.Any, E, EAdd>(client: RpcClient.RpcClient<Rpcs, E>, interceptor: ClientInterceptor): RpcClient.RpcClient<Rpcs, E | EAdd> => {
    const widened: RpcClient.RpcClient<Rpcs, E | EAdd> = client;
    const cache = new Map<string, (...args: readonly unknown[]) => unknown>();
    return new Proxy(widened, {
        get(target, property, receiver) {
            if (!Predicate.isString(property)) {
                return Reflect.get(target, property, receiver);
            }
            const cached = cache.get(property);
            if (cached !== undefined) {
                return cached;
            }
            const raw: unknown = Reflect.get(target, property, receiver);
            if (!Predicate.isFunction(raw)) {
                return raw;
            }
            const wrapped = (...args: readonly unknown[]) => {
                const headers = readHeadersOption(args[1]);
                const result: unknown = Reflect.apply(raw, target, args);
                if (isClientEffect(result)) {
                    return interceptor.onEffect(property, result, headers);
                }
                return interceptor.onStream !== undefined && isClientStream(result) ? interceptor.onStream(property, result, headers) : result;
            };
            cache.set(property, wrapped);
            return wrapped;
        },
    });
};

const wrapCircuitBreaker = Effect.fnUntraced(function* <Rpcs extends Rpc.Any, E>(
    client: RpcClient.RpcClient<Rpcs, E>,
    options?: {
        readonly key?: ((method: string) => string) | undefined;
        readonly onRejection?: 'fail' | 'allow' | undefined;
        readonly classify?: Breaker.Classifier<unknown, unknown> | undefined;
    },
) {
    const breaker = yield* Breaker.CircuitBreaker;
    const classify = options?.classify ?? classifyClientExit;
    return wrapRpcClient<Rpcs, E, RpcError>(client, {
        onEffect: (method, effect) => breaker.execute(effect, { key: options?.key === undefined ? method : options.key(method), onRejection: options?.onRejection, classify }).pipe(Effect.catchIf(isCircuitBreakerError, ({ reason }) => mapBreakerError(reason, method))),
    });
});

const extractBearer = (headers: Headers.Headers, subject: string): Effect.Effect<string, RpcError> => {
    const raw = Headers.get(headers, 'authorization');
    if (Option.isNone(raw)) {
        return RpcError.of({ _tag: 'Unauthorized', detail: 'missing authorization header' }, subject)();
    }
    const match = /^Bearer[ \t]+(?<token>\S+)$/iu.exec(raw.value.trim());
    const token = match?.groups?.['token'];
    return token === undefined ? RpcError.of({ _tag: 'Unauthorized', detail: 'invalid bearer token' }, subject)() : Effect.succeed(token);
};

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
    const bearer = <R = never>(verify: (token: string, context: ServerContext) => Effect.Effect<S, RpcError, R | Scope.Scope>) => server((context) => Effect.flatMap(extractBearer(context.headers, context.rpc._tag), (token) => verify(token, context)));
    const client = <R = never>(token: string | Effect.Effect<string, RpcError, R>, header?: string): Layer.Layer<RpcMiddleware.ForClient<AuthId<I, Name>>, never, R> => {
        const key = header ?? 'authorization';
        const format = header === undefined ? (value: string) => `Bearer ${value}` : Function.identity;
        if (Predicate.isString(token)) {
            const formatted = format(token);
            return RpcMiddleware.layerClient(Auth, ({ next, request }) => next({ ...request, headers: Headers.set(request.headers, key, formatted) }));
        }
        return RpcMiddleware.layerClient(Auth, ({ next, request }) => Effect.flatMap(token, (value) => next({ ...request, headers: Headers.set(request.headers, key, format(value)) })));
    };
    return Object.assign(Auth, { server, bearer, client });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const CircuitBreaker = {
    wrapClient: wrapCircuitBreaker,
} as const;

const Middleware = {
    Telemetry,
    Deadline,
    RateLimit,
    CircuitBreaker,
    auth,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Middleware };
