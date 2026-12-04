import { ATTR_ERROR_TYPE, ERROR_TYPE_VALUE_OTHER } from '@opentelemetry/semantic-conventions';
import { ATTR_MESSAGING_OPERATION_NAME, ATTR_MESSAGING_SYSTEM_NAME, METRIC_MESSAGING_CLIENT_OPERATION_DURATION, METRIC_MESSAGING_CLIENT_SENT_MESSAGES } from '@opentelemetry/semantic-conventions/incubating';
import { Array, Cause, DateTime, Duration, Effect, Exit, Formatter, Metric, Option, Predicate, type Result, Schedule, Schema, type Scope, type Types } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { FetchHttpClient, Headers, HttpClient, HttpClientError, HttpClientRequest, type HttpClientResponse } from 'effect/http';
import { type CircuitBreaker, PersistedQueue } from 'effect/persistence';
import { Destination } from '#/destination';
import type { Endpoint } from '#/endpoint';
import type { WebhookError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const sentMessages = Metric.counter(METRIC_MESSAGING_CLIENT_SENT_MESSAGES, {
    description: 'Number of webhook deliveries attempted',
    incremental: true,
});
const operationDuration = Metric.mapInput(
    Metric.histogram(METRIC_MESSAGING_CLIENT_OPERATION_DURATION, {
        description: 'Duration of webhook delivery operations in seconds',
        boundaries: [0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10],
    }),
    Duration.toSeconds,
);
const defaultTimeout = Duration.seconds(30);
const defaultMaxAttempts = 10;
const defaultBroadcastConcurrency = 8;

// --- [SERVICES] ------------------------------------------------------------------------

class Sender<S extends Schema.Top = Schema.Top, KeyInput = never, ELoad = never, RLoad = never, ESign = never, ERetry = never, RRetry = never, EBreaker = never> {
    // --- [METRICS]

    static readonly metrics = {
        sentMessages,
        operationDuration,
    } as const;

    // --- [CONSTRUCTORS]

    static make<KeyInput, Key extends { readonly canSign: boolean }, ELoad, RLoad, ESign, Payload extends Schema.Top, B = never, ERetry = never, RRetry = never>(options: {
        readonly endpoint: Endpoint<
            Endpoint['protocol'] & {
                loadKey(input: KeyInput): Effect.Effect<Key, ELoad, RLoad>;
                signMessage(
                    keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Key>>,
                    input: {
                        readonly id: string;
                        readonly method: string;
                        readonly url: string;
                        readonly headers: Headers.Headers;
                        readonly body: Uint8Array;
                        readonly now: DateTime.Utc;
                    },
                ): Effect.Effect<Headers.Headers, ESign>;
            },
            Payload
        >;
        readonly secrets: Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>;
        readonly destination?: Destination | undefined;
        readonly timeout?: Duration.Input | undefined;
        readonly retry?: Schedule.Schedule<B, HttpClientError.HttpClientError, ERetry, RRetry> | undefined;
        readonly circuitBreaker?: undefined;
        readonly rateLimiter?:
            | (Omit<HttpClient.WithRateLimiter.Options, 'key' | 'failsWith'> & {
                  readonly key?: HttpClient.WithRateLimiter.Options['key'] | undefined;
              })
            | undefined;
        readonly followRedirects?: boolean | undefined;
    }): Effect.Effect<Sender<Payload, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, never>, ELoad | Cause.IllegalArgumentError, RLoad>;
    static make<KeyInput, Key extends { readonly canSign: boolean }, ELoad, RLoad, ESign, Payload extends Schema.Top, B = never, ERetry = never, RRetry = never>(options: {
        readonly endpoint: Endpoint<
            Endpoint['protocol'] & {
                loadKey(input: KeyInput): Effect.Effect<Key, ELoad, RLoad>;
                signMessage(
                    keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Key>>,
                    input: {
                        readonly id: string;
                        readonly method: string;
                        readonly url: string;
                        readonly headers: Headers.Headers;
                        readonly body: Uint8Array;
                        readonly now: DateTime.Utc;
                    },
                ): Effect.Effect<Headers.Headers, ESign>;
            },
            Payload
        >;
        readonly secrets: Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>;
        readonly destination?: Destination | undefined;
        readonly timeout?: Duration.Input | undefined;
        readonly retry?: Schedule.Schedule<B, HttpClientError.HttpClientError, ERetry, RRetry> | undefined;
        readonly circuitBreaker: CircuitBreaker.CircuitBreaker | undefined;
        readonly rateLimiter?:
            | (Omit<HttpClient.WithRateLimiter.Options, 'key' | 'failsWith'> & {
                  readonly key?: HttpClient.WithRateLimiter.Options['key'] | undefined;
              })
            | undefined;
        readonly followRedirects?: boolean | undefined;
    }): Effect.Effect<Sender<Payload, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, CircuitBreaker.CircuitBreakerError>, ELoad | Cause.IllegalArgumentError, RLoad>;
    static make<KeyInput, Key extends { readonly canSign: boolean }, ELoad, RLoad, ESign, Payload extends Schema.Top, B = never, ERetry = never, RRetry = never>(options: {
        readonly endpoint: Endpoint<
            Endpoint['protocol'] & {
                loadKey(input: KeyInput): Effect.Effect<Key, ELoad, RLoad>;
                signMessage(
                    keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Key>>,
                    input: {
                        readonly id: string;
                        readonly method: string;
                        readonly url: string;
                        readonly headers: Headers.Headers;
                        readonly body: Uint8Array;
                        readonly now: DateTime.Utc;
                    },
                ): Effect.Effect<Headers.Headers, ESign>;
            },
            Payload
        >;
        readonly secrets: Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>;
        readonly destination?: Destination | undefined;
        readonly timeout?: Duration.Input | undefined;
        readonly retry?: Schedule.Schedule<B, HttpClientError.HttpClientError, ERetry, RRetry> | undefined;
        readonly circuitBreaker?: CircuitBreaker.CircuitBreaker | undefined;
        readonly rateLimiter?:
            | (Omit<HttpClient.WithRateLimiter.Options, 'key' | 'failsWith'> & {
                  readonly key?: HttpClient.WithRateLimiter.Options['key'] | undefined;
              })
            | undefined;
        readonly followRedirects?: boolean | undefined;
    }): Effect.Effect<Sender<Payload, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, CircuitBreaker.CircuitBreakerError>, ELoad | Cause.IllegalArgumentError, RLoad> {
        return Effect.gen(function* () {
            const timeout = yield* parseTimeout(options.timeout, defaultTimeout);
            const keys = yield* loadSigningKeys(options.endpoint.protocol, options.secrets);
            const destination = options.destination ?? Destination.publicOnly;
            const followRedirects = options.followRedirects ?? false;
            const breaker = options.circuitBreaker;
            if (breaker === undefined) {
                return new Sender<Payload, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, never>(
                    buildSender<KeyInput, Key, ELoad, RLoad, ESign, Payload, ERetry, RRetry, never>(
                        options.endpoint,
                        keys,
                        destination,
                        timeout,
                        options.retry,
                        <E, R>(http: HttpClient.HttpClient.With<E, R>, req: HttpClientRequest.HttpClientRequest): Effect.Effect<HttpClientResponse.HttpClientResponse, E, R> => http.execute(req),
                        options.rateLimiter,
                        followRedirects,
                    ),
                );
            }
            return new Sender<Payload, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, CircuitBreaker.CircuitBreakerError>(
                buildSender<KeyInput, Key, ELoad, RLoad, ESign, Payload, ERetry, RRetry, CircuitBreaker.CircuitBreakerError>(
                    options.endpoint,
                    keys,
                    destination,
                    timeout,
                    options.retry,
                    <E, R>(http: HttpClient.HttpClient.With<E, R>, req: HttpClientRequest.HttpClientRequest): Effect.Effect<HttpClientResponse.HttpClientResponse, E | CircuitBreaker.CircuitBreakerError, R> => HttpClient.withCircuitBreaker(http, { breaker }).execute(req),
                    options.rateLimiter,
                    followRedirects,
                ),
            );
        });
    }

    // --- [INSTANCE]

    readonly endpoint: Endpoint<Endpoint['protocol'], S>;
    readonly destination: Destination;
    readonly timeout: Duration.Duration;
    readonly followRedirects: boolean;
    readonly generateId: () => Effect.Effect<string>;
    readonly sign: (id: string, body: Uint8Array, request?: { readonly method?: string | undefined; readonly url?: string | undefined; readonly headers?: Headers.Headers | undefined }) => Effect.Effect<Headers.Headers, ESign>;
    readonly request: (url: string | URL, delivery: { readonly id?: string | undefined; readonly event: S['Type'] }) => Effect.Effect<HttpClientRequest.HttpClientRequest, ESign | Schema.SchemaError, S['EncodingServices']>;
    readonly deliver: {
        <B = never, ES = never, RS = never>(
            url: string | URL,
            delivery: { readonly id?: string | undefined; readonly event: S['Type'] },
            overrides?: {
                readonly retry?: Schedule.Schedule<B, HttpClientError.HttpClientError, ES, RS> | undefined;
                readonly timeout?: undefined;
                readonly destination?: Destination | undefined;
            },
        ): Effect.Effect<HttpClientResponse.HttpClientResponse, ESign | ERetry | ES | EBreaker | HttpClientError.HttpClientError | Schema.SchemaError | WebhookError, HttpClient.HttpClient | S['EncodingServices'] | RRetry | RS>;
        <B = never, ES = never, RS = never>(
            url: string | URL,
            delivery: { readonly id?: string | undefined; readonly event: S['Type'] },
            overrides: {
                readonly retry?: Schedule.Schedule<B, HttpClientError.HttpClientError, ES, RS> | undefined;
                readonly timeout: Duration.Input | undefined;
                readonly destination?: Destination | undefined;
            },
        ): Effect.Effect<HttpClientResponse.HttpClientResponse, Cause.IllegalArgumentError | ESign | ERetry | ES | EBreaker | HttpClientError.HttpClientError | Schema.SchemaError | WebhookError, HttpClient.HttpClient | S['EncodingServices'] | RRetry | RS>;
    };
    readonly outbox: <B = never, ES = never, RS = never, EDL = never, RDL = never>(
        options: Omit<Parameters<typeof PersistedQueue.make>[0], 'schema'> & {
            readonly concurrency?: number | undefined;
            readonly retry?: Schedule.Schedule<B, HttpClientError.HttpClientError, ES, RS> | undefined;
            readonly timeout?: Duration.Input | undefined;
            readonly destination?: Destination | undefined;
            readonly onDeadLetter?: ((entry: { readonly url: string; readonly id: string; readonly event: S['Type'] }, cause: Cause.Cause<ESign | ERetry | ES | EBreaker | HttpClientError.HttpClientError | Schema.SchemaError | WebhookError>, attempts: number) => Effect.Effect<unknown, EDL, RDL>) | undefined;
        },
    ) => Effect.Effect<
        (
            entry: { readonly url: string | URL; readonly id?: string | undefined; readonly event: S['Type'] },
            offer?: Omit<NonNullable<Parameters<PersistedQueue.PersistedQueue<never>['offer']>[1]>, 'id'>,
        ) => Effect.Effect<string, PersistedQueue.PersistedQueueError | Schema.SchemaError, S['EncodingServices'] | S['DecodingServices']>,
        Cause.IllegalArgumentError,
        PersistedQueue.PersistedQueueFactory | Scope.Scope | HttpClient.HttpClient | S['EncodingServices'] | S['DecodingServices'] | RRetry | RS | RDL
    >;
    readonly broadcast: {
        (
            subscribers: readonly {
                readonly id: string;
                readonly url: string | URL;
                readonly eventTypes?: readonly string[] | undefined;
                readonly secrets?: undefined;
            }[],
            event: S['Type'],
            options?: { readonly id?: string | undefined; readonly concurrency?: number | undefined },
        ): Effect.Effect<
            readonly {
                readonly subscriberId: string;
                readonly outcome: Result.Result<HttpClientResponse.HttpClientResponse, ESign | ERetry | EBreaker | HttpClientError.HttpClientError | Schema.SchemaError | WebhookError>;
            }[],
            Cause.IllegalArgumentError,
            HttpClient.HttpClient | S['EncodingServices'] | RRetry
        >;
        (
            subscribers: readonly {
                readonly id: string;
                readonly url: string | URL;
                readonly eventTypes?: readonly string[] | undefined;
                readonly secrets?: Array.NonEmptyReadonlyArray<KeyInput> | undefined;
            }[],
            event: S['Type'],
            options?: { readonly id?: string | undefined; readonly concurrency?: number | undefined },
        ): Effect.Effect<
            readonly {
                readonly subscriberId: string;
                readonly outcome: Result.Result<HttpClientResponse.HttpClientResponse, ELoad | Cause.IllegalArgumentError | ESign | ERetry | EBreaker | HttpClientError.HttpClientError | Schema.SchemaError | WebhookError>;
            }[],
            Cause.IllegalArgumentError,
            HttpClient.HttpClient | S['EncodingServices'] | RRetry | RLoad
        >;
    };

    private constructor(parts: {
        readonly endpoint: Sender<S, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, EBreaker>['endpoint'];
        readonly destination: Sender<S, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, EBreaker>['destination'];
        readonly timeout: Sender<S, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, EBreaker>['timeout'];
        readonly followRedirects: Sender<S, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, EBreaker>['followRedirects'];
        readonly generateId: Sender<S, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, EBreaker>['generateId'];
        readonly sign: Sender<S, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, EBreaker>['sign'];
        readonly request: Sender<S, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, EBreaker>['request'];
        readonly deliver: Sender<S, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, EBreaker>['deliver'];
        readonly outbox: Sender<S, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, EBreaker>['outbox'];
        readonly broadcast: Sender<S, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, EBreaker>['broadcast'];
    }) {
        this.endpoint = parts.endpoint;
        this.destination = parts.destination;
        this.timeout = parts.timeout;
        this.followRedirects = parts.followRedirects;
        this.generateId = parts.generateId;
        this.sign = parts.sign;
        this.request = parts.request;
        this.deliver = parts.deliver;
        this.outbox = parts.outbox;
        this.broadcast = parts.broadcast;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const failureAttributes = (exit: Exit.Exit<unknown, unknown>): Readonly<Record<string, string>> => {
    if (Exit.isSuccess(exit)) {
        return {};
    }
    if (Cause.hasInterruptsOnly(exit.cause)) {
        return { [ATTR_ERROR_TYPE]: 'cancelled' };
    }
    const failure = Cause.squash(exit.cause);
    return {
        [ATTR_ERROR_TYPE]: Predicate.isObject(failure) && Predicate.hasProperty(failure, '_tag') && Predicate.isString(failure._tag) ? failure._tag : ERROR_TYPE_VALUE_OTHER,
    };
};

const measureDeliver = <A, E, R>(effect: Effect.Effect<A, E, R>): Effect.Effect<A, E, R> =>
    Effect.gen(function* () {
        const [elapsed, exit] = yield* effect.pipe(Effect.exit, Effect.timed);
        const attributes = {
            [ATTR_MESSAGING_SYSTEM_NAME]: 'webhook',
            [ATTR_MESSAGING_OPERATION_NAME]: 'send',
            ...failureAttributes(exit),
        };
        yield* Metric.update(Metric.withAttributes(sentMessages, attributes), 1);
        yield* Metric.update(Metric.withAttributes(operationDuration, attributes), elapsed);
        return yield* exit;
    }).pipe(Effect.withSpan('Webhook.deliver'));

const parseTimeout = (input: Duration.Input | undefined, fallback: Duration.Duration): Effect.Effect<Duration.Duration, Cause.IllegalArgumentError> => {
    if (input === undefined) {
        return Effect.succeed(fallback);
    }
    const parsed = Duration.fromInput(input);
    if (Option.isNone(parsed)) {
        return new Cause.IllegalArgumentError(`timeout must be a non-negative duration, received ${Formatter.format(input)}`);
    }
    if (Duration.isLessThan(parsed.value, Duration.zero)) {
        return new Cause.IllegalArgumentError(`timeout must be non-negative, received ${Duration.format(parsed.value)}`);
    }
    return Effect.succeed(parsed.value);
};

const validateConcurrency = (value: number): Effect.Effect<number, Cause.IllegalArgumentError> => (Number.isInteger(value) && value >= 1 ? Effect.succeed(value) : new Cause.IllegalArgumentError(`concurrency must be an integer >= 1, received ${value}`));

const loadSigningKeys = <KeyInput, Key extends { readonly canSign: boolean }, ELoad, RLoad>(protocol: { loadKey(input: KeyInput): Effect.Effect<Key, ELoad, RLoad> }, secrets: Array.NonEmptyReadonlyArray<KeyInput>): Effect.Effect<Array.NonEmptyArray<Key>, ELoad | Cause.IllegalArgumentError, RLoad> =>
    Effect.gen(function* () {
        const keys = yield* Effect.forEach(secrets, (secret) => protocol.loadKey(secret));
        if (keys.some((key) => !key.canSign)) {
            return yield* new Cause.IllegalArgumentError('secrets: signing requires a shared secret or private key, received a verify-only key');
        }
        return keys;
    });

const guardSchedule = <B, ES, RS>(schedule: Schedule.Schedule<B, HttpClientError.HttpClientError, ES, RS>): Schedule.Schedule<B | void, unknown, ES, RS> =>
    schedule.pipe(
        Schedule.toStep,
        Effect.map((step) => (now: number, input: unknown) => (HttpClientError.isHttpClientError(input) ? step(now, input) : Cause.done<B | void>(undefined))),
        Schedule.fromStep,
    );

const runOutboxDelivery = <A, E, R, EDL, RDL>(
    entry: { readonly url: string; readonly id: string; readonly event: A },
    attempts: number,
    maxAttempts: number,
    deliver: Effect.Effect<unknown, E, R>,
    onDeadLetter: ((entry: { readonly url: string; readonly id: string; readonly event: A }, cause: Cause.Cause<E>, attempts: number) => Effect.Effect<unknown, EDL, RDL>) | undefined,
): Effect.Effect<unknown, E, R | RDL> => {
    if (onDeadLetter === undefined || attempts < maxAttempts) {
        return deliver;
    }
    return Effect.tapCause(deliver, (cause) => (Cause.hasInterruptsOnly(cause) ? Effect.void : Effect.ignore(onDeadLetter(entry, cause, attempts))));
};

const buildSender = <KeyInput, Key extends { readonly canSign: boolean }, ELoad, RLoad, ESign, Payload extends Schema.Top, ERetry, RRetry, EBreaker>(
    endpoint: Endpoint<
        Endpoint['protocol'] & {
            loadKey(input: KeyInput): Effect.Effect<Key, ELoad, RLoad>;
            signMessage(
                keys: Array.NonEmptyReadonlyArray<Key>,
                input: {
                    readonly id: string;
                    readonly method: string;
                    readonly url: string;
                    readonly headers: Headers.Headers;
                    readonly body: Uint8Array;
                    readonly now: DateTime.Utc;
                },
            ): Effect.Effect<Headers.Headers, ESign>;
        },
        Payload
    >,
    keys: Array.NonEmptyReadonlyArray<Key>,
    destination: Destination,
    timeout: Duration.Duration,
    defaultRetry: Schedule.Schedule<unknown, HttpClientError.HttpClientError, ERetry, RRetry> | undefined,
    guard: <E, R>(http: HttpClient.HttpClient.With<E, R>, request: HttpClientRequest.HttpClientRequest) => Effect.Effect<HttpClientResponse.HttpClientResponse, E | EBreaker, R>,
    rateLimiter:
        | (Omit<HttpClient.WithRateLimiter.Options, 'key' | 'failsWith'> & {
              readonly key?: HttpClient.WithRateLimiter.Options['key'] | undefined;
          })
        | undefined,
    followRedirects: boolean,
) => {
    const generateId: Sender<Payload, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, EBreaker>['generateId'] = () =>
        Effect.flatMap(Effect.serviceOption(SecureRandom.SecureRandom), (random) =>
            Option.match(random, {
                onSome: (service) => Effect.provideService(endpoint.generateId(), SecureRandom.SecureRandom, service),
                onNone: () => Effect.sync(() => `${endpoint.idPrefix}${SecureRandom.uuidV7Unsafe()}`),
            }),
        );

    const signWith = (activeKeys: Array.NonEmptyReadonlyArray<Key>, id: string, body: Uint8Array, request?: { readonly method?: string | undefined; readonly url?: string | undefined; readonly headers?: Headers.Headers | undefined }): Effect.Effect<Headers.Headers, ESign> =>
        Effect.flatMap(DateTime.now, (now) =>
            endpoint.protocol.signMessage(activeKeys, {
                id,
                method: request?.method ?? 'POST',
                url: request?.url ?? 'https://webhook.local/',
                headers: request?.headers ?? Headers.empty,
                body,
                now,
            }),
        );

    const sign: Sender<Payload, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, EBreaker>['sign'] = (id, body, request) => signWith(keys, id, body, request);

    const request: Sender<Payload, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, EBreaker>['request'] = Effect.fnUntraced(function* (url, delivery) {
        const [id, body] = yield* Effect.all([delivery.id === undefined ? generateId() : Effect.succeed(delivery.id), endpoint.encode(delivery.event)]);
        const outgoing = HttpClientRequest.post(url).pipe(HttpClientRequest.bodyUint8Array(body, endpoint.contentType));
        const href = Option.match(HttpClientRequest.toUrl(outgoing), { onSome: (parsed) => parsed.href, onNone: () => outgoing.url });
        const signedHeaders = yield* signWith(keys, id, body, { method: outgoing.method, url: href, headers: outgoing.headers });
        return HttpClientRequest.setHeaders(outgoing, signedHeaders);
    });

    const perAttemptClient = (client: HttpClient.HttpClient, activeKeys: Array.NonEmptyReadonlyArray<Key>, id: string, href: string, body: Uint8Array): HttpClient.HttpClient.With<HttpClientError.HttpClientError | ESign> => {
        const signed = HttpClient.mapRequestEffect(client, (req) => Effect.map(signWith(activeKeys, id, body, { method: req.method, url: href, headers: req.headers }), (headers) => HttpClientRequest.setHeaders(req, headers)));
        return HttpClient.makeWith((requestEffect: Effect.Effect<HttpClientRequest.HttpClientRequest>) => Effect.flatMap(requestEffect, signed.execute), Effect.succeed);
    };

    const deliverResolved = <B = never, ES = never, RS = never>(
        activeKeys: Array.NonEmptyReadonlyArray<Key>,
        url: string | URL,
        delivery: { readonly id?: string | undefined; readonly event: Payload['Type'] },
        overrideRetry: Schedule.Schedule<B, HttpClientError.HttpClientError, ES, RS> | undefined,
        resolvedTimeout: Duration.Duration,
        resolvedDestination: Destination,
    ): Effect.Effect<HttpClientResponse.HttpClientResponse, ESign | ERetry | ES | EBreaker | HttpClientError.HttpClientError | Schema.SchemaError | WebhookError, HttpClient.HttpClient | Payload['EncodingServices'] | RRetry | RS> =>
        measureDeliver(
            Effect.gen(function* () {
                const target = yield* resolvedDestination.resolve(url);
                const [client, id, body] = yield* Effect.all([HttpClient.HttpClient, delivery.id === undefined ? generateId() : Effect.succeed(delivery.id), endpoint.encode(delivery.event)]);
                const outgoing = HttpClientRequest.post(target.href).pipe(HttpClientRequest.bodyUint8Array(body, endpoint.contentType));
                const timed = perAttemptClient(client, activeKeys, id, target.href, body).pipe(HttpClient.timeout(resolvedTimeout), HttpClient.filterStatusOk);
                const limited = rateLimiter === undefined ? timed : HttpClient.withRateLimiter(timed, { ...rateLimiter, key: rateLimiter.key ?? target.origin, failsWith: 'HttpClientError' });
                const retrySchedule: Schedule.Schedule<unknown, HttpClientError.HttpClientError, ERetry | ES, RRetry | RS> | undefined = overrideRetry ?? defaultRetry;
                const executed: Effect.Effect<HttpClientResponse.HttpClientResponse, ESign | ERetry | ES | EBreaker | HttpClientError.HttpClientError, RRetry | RS> =
                    retrySchedule === undefined ? guard(limited, outgoing) : guard(HttpClient.retryTransient(limited, { retryOn: 'errors-only', schedule: guardSchedule(retrySchedule) }), outgoing);
                if (followRedirects) {
                    return yield* executed;
                }
                const existingInit = yield* Effect.serviceOption(FetchHttpClient.RequestInit);
                return yield* Effect.provideService(executed, FetchHttpClient.RequestInit, { ...Option.getOrUndefined(existingInit), redirect: 'manual' });
            }),
        );

    function deliver<B = never, ES = never, RS = never>(
        url: string | URL,
        delivery: { readonly id?: string | undefined; readonly event: Payload['Type'] },
        overrides?: {
            readonly retry?: Schedule.Schedule<B, HttpClientError.HttpClientError, ES, RS> | undefined;
            readonly timeout?: undefined;
            readonly destination?: Destination | undefined;
        },
    ): Effect.Effect<HttpClientResponse.HttpClientResponse, ESign | ERetry | ES | EBreaker | HttpClientError.HttpClientError | Schema.SchemaError | WebhookError, HttpClient.HttpClient | Payload['EncodingServices'] | RRetry | RS>;
    function deliver<B = never, ES = never, RS = never>(
        url: string | URL,
        delivery: { readonly id?: string | undefined; readonly event: Payload['Type'] },
        overrides: {
            readonly retry?: Schedule.Schedule<B, HttpClientError.HttpClientError, ES, RS> | undefined;
            readonly timeout: Duration.Input | undefined;
            readonly destination?: Destination | undefined;
        },
    ): Effect.Effect<HttpClientResponse.HttpClientResponse, Cause.IllegalArgumentError | ESign | ERetry | ES | EBreaker | HttpClientError.HttpClientError | Schema.SchemaError | WebhookError, HttpClient.HttpClient | Payload['EncodingServices'] | RRetry | RS>;
    function deliver<B = never, ES = never, RS = never>(
        url: string | URL,
        delivery: { readonly id?: string | undefined; readonly event: Payload['Type'] },
        overrides?: {
            readonly retry?: Schedule.Schedule<B, HttpClientError.HttpClientError, ES, RS> | undefined;
            readonly timeout?: Duration.Input | undefined;
            readonly destination?: Destination | undefined;
        },
    ): Effect.Effect<HttpClientResponse.HttpClientResponse, Cause.IllegalArgumentError | ESign | ERetry | ES | EBreaker | HttpClientError.HttpClientError | Schema.SchemaError | WebhookError, HttpClient.HttpClient | Payload['EncodingServices'] | RRetry | RS> {
        return Effect.flatMap(parseTimeout(overrides?.timeout, timeout), (resolvedTimeout) => deliverResolved(keys, url, delivery, overrides?.retry, resolvedTimeout, overrides?.destination ?? destination));
    }

    const outbox: Sender<Payload, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, EBreaker>['outbox'] = Effect.fnUntraced(function* (options) {
        const { concurrency: rawConcurrency = 1, retry: outboxRetry, timeout: outboxTimeoutInput, destination: outboxDestination, onDeadLetter, ...queueOptions } = options;
        const concurrency = yield* validateConcurrency(rawConcurrency);
        const outboxTimeout = yield* parseTimeout(outboxTimeoutInput, timeout);
        const resolvedDestination = outboxDestination ?? destination;
        const eventSchema: Schema.Codec<Payload['Type'], Schema.Json, Payload['DecodingServices'], Payload['EncodingServices']> = Schema.toCodecJson(endpoint.payload);
        const schema = Schema.Struct({ url: Schema.String, event: eventSchema });
        const queue = yield* PersistedQueue.make({ ...queueOptions, schema });
        const maxAttempts = queueOptions.maxAttempts ?? defaultMaxAttempts;
        const worker = queue
            .take(({ url, event }, { id, attempts }) => runOutboxDelivery({ url, id, event }, attempts, maxAttempts, deliverResolved(keys, url, { id, event }, outboxRetry, outboxTimeout, resolvedDestination), onDeadLetter))
            .pipe(Effect.ignoreCause({ log: 'Warn', message: `${queueOptions.name}: webhook outbox delivery failed` }), Effect.forever);
        yield* Effect.forEach(Array.range(1, concurrency), () => Effect.forkScoped(worker), { discard: true });
        return (entry, offer) => Effect.flatMap(entry.id === undefined ? generateId() : Effect.succeed(entry.id), (id) => queue.offer({ url: typeof entry.url === 'string' ? entry.url : entry.url.href, event: entry.event }, { ...offer, id }));
    });

    function broadcast(
        subscribers: readonly {
            readonly id: string;
            readonly url: string | URL;
            readonly eventTypes?: readonly string[] | undefined;
            readonly secrets?: undefined;
        }[],
        event: Payload['Type'],
        options?: { readonly id?: string | undefined; readonly concurrency?: number | undefined },
    ): Effect.Effect<
        readonly {
            readonly subscriberId: string;
            readonly outcome: Result.Result<HttpClientResponse.HttpClientResponse, ESign | ERetry | EBreaker | HttpClientError.HttpClientError | Schema.SchemaError | WebhookError>;
        }[],
        Cause.IllegalArgumentError,
        HttpClient.HttpClient | Payload['EncodingServices'] | RRetry
    >;
    function broadcast(
        subscribers: readonly {
            readonly id: string;
            readonly url: string | URL;
            readonly eventTypes?: readonly string[] | undefined;
            readonly secrets?: Array.NonEmptyReadonlyArray<KeyInput> | undefined;
        }[],
        event: Payload['Type'],
        options?: { readonly id?: string | undefined; readonly concurrency?: number | undefined },
    ): Effect.Effect<
        readonly {
            readonly subscriberId: string;
            readonly outcome: Result.Result<HttpClientResponse.HttpClientResponse, ELoad | Cause.IllegalArgumentError | ESign | ERetry | EBreaker | HttpClientError.HttpClientError | Schema.SchemaError | WebhookError>;
        }[],
        Cause.IllegalArgumentError,
        HttpClient.HttpClient | Payload['EncodingServices'] | RRetry | RLoad
    >;
    function broadcast(
        subscribers: readonly {
            readonly id: string;
            readonly url: string | URL;
            readonly eventTypes?: readonly string[] | undefined;
            readonly secrets?: Array.NonEmptyReadonlyArray<KeyInput> | undefined;
        }[],
        event: Payload['Type'],
        options?: { readonly id?: string | undefined; readonly concurrency?: number | undefined },
    ): Effect.Effect<
        readonly {
            readonly subscriberId: string;
            readonly outcome: Result.Result<HttpClientResponse.HttpClientResponse, ELoad | Cause.IllegalArgumentError | ESign | ERetry | EBreaker | HttpClientError.HttpClientError | Schema.SchemaError | WebhookError>;
        }[],
        Cause.IllegalArgumentError,
        HttpClient.HttpClient | Payload['EncodingServices'] | RRetry | RLoad
    > {
        return Effect.gen(function* () {
            const concurrency = yield* validateConcurrency(options?.concurrency ?? defaultBroadcastConcurrency);
            const eventType = endpoint.eventTypeOf(event);
            const matched = subscribers.filter((sub) => sub.eventTypes === undefined || (Option.isSome(eventType) && sub.eventTypes.includes(eventType.value)));
            const deliverSubscriber = (sub: (typeof matched)[number]) =>
                Effect.map(
                    Effect.result(
                        sub.secrets === undefined ? deliverResolved(keys, sub.url, { id: options?.id, event }, undefined, timeout, destination) : Effect.flatMap(loadSigningKeys(endpoint.protocol, sub.secrets), (subKeys) => deliverResolved(subKeys, sub.url, { id: options?.id, event }, undefined, timeout, destination)),
                    ),
                    (outcome) => ({ subscriberId: sub.id, outcome }),
                );
            return yield* Effect.forEach(matched, deliverSubscriber, { concurrency });
        });
    }

    return { endpoint, destination, timeout, followRedirects, generateId, sign, request, deliver, outbox, broadcast };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sender };
