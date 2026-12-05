import { METRIC_MESSAGING_CLIENT_OPERATION_DURATION, METRIC_MESSAGING_CLIENT_SENT_MESSAGES } from '@opentelemetry/semantic-conventions/incubating';
import { type Array, Cause, DateTime, Duration, Effect, Formatter, Option, Predicate, type Result, Schedule, Schema, type Scope, type Types } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { FetchHttpClient, Headers, HttpClient, HttpClientError, HttpClientRequest, type HttpClientResponse } from 'effect/http';
import type { CircuitBreaker, PersistedQueue } from 'effect/persistence';
import { Delivery } from '#/delivery';
import { Destination } from '#/destination';
import type { Endpoint } from '#/endpoint';
import type { WebhookError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type SignInput = Parameters<Endpoint['protocol']['signMessage']>[1];
type SigningProtocol<KeyInput, Key extends { readonly canSign: boolean }, ELoad, RLoad, ESign> = Endpoint['protocol'] & {
    loadKey(input: KeyInput): Effect.Effect<Key, ELoad, RLoad>;
    signMessage(keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Key>>, input: SignInput): Effect.Effect<Headers.Headers, ESign>;
};
type RateLimiterOptions = Omit<HttpClient.WithRateLimiter.Options, 'key' | 'failsWith'> & {
    readonly key?: HttpClient.WithRateLimiter.Options['key'] | undefined;
};
type Signer<ESign> = (input: SignInput) => Effect.Effect<Headers.Headers, ESign>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const telemetry = Delivery.telemetry({
    span: 'Webhook.deliver',
    operation: 'send',
    count: { name: METRIC_MESSAGING_CLIENT_SENT_MESSAGES, description: 'Number of webhook deliveries attempted' },
    duration: { name: METRIC_MESSAGING_CLIENT_OPERATION_DURATION, description: 'Duration of webhook delivery operations in seconds' },
});
const defaultTimeout = Duration.seconds(30);
const defaultBroadcastConcurrency = 8;

// --- [SERVICES] ------------------------------------------------------------------------

class Sender<S extends Schema.Top = Schema.Top, KeyInput = never, ELoad = never, RLoad = never, ESign = never, ERetry = never, RRetry = never, EBreaker = never> {
    // --- [METRICS]

    static readonly metrics = {
        sentMessages: telemetry.messages,
        operationDuration: telemetry.duration,
    } as const;

    // --- [CONSTRUCTORS]

    static make<KeyInput, Key extends { readonly canSign: boolean }, ELoad, RLoad, ESign, Payload extends Schema.Top, B = never, ERetry = never, RRetry = never, Breaker extends CircuitBreaker.CircuitBreaker | undefined = undefined>(options: {
        readonly endpoint: Endpoint<SigningProtocol<KeyInput, Key, ELoad, RLoad, ESign>, Payload>;
        readonly secrets: Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>;
        readonly destination?: Destination | undefined;
        readonly timeout?: Duration.Input | undefined;
        readonly retry?: Schedule.Schedule<B, HttpClientError.HttpClientError, ERetry, RRetry> | undefined;
        readonly circuitBreaker?: Breaker;
        readonly rateLimiter?: RateLimiterOptions | undefined;
        readonly followRedirects?: boolean | undefined;
    }): Effect.Effect<Sender<Payload, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, [Breaker] extends [undefined] ? never : CircuitBreaker.CircuitBreakerError>, ELoad | Cause.IllegalArgumentError, RLoad>;
    static make<KeyInput, Key extends { readonly canSign: boolean }, ELoad, RLoad, ESign, Payload extends Schema.Top, B = never, ERetry = never, RRetry = never>(options: {
        readonly endpoint: Endpoint<SigningProtocol<KeyInput, Key, ELoad, RLoad, ESign>, Payload>;
        readonly secrets: Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>;
        readonly destination?: Destination | undefined;
        readonly timeout?: Duration.Input | undefined;
        readonly retry?: Schedule.Schedule<B, HttpClientError.HttpClientError, ERetry, RRetry> | undefined;
        readonly circuitBreaker?: CircuitBreaker.CircuitBreaker | undefined;
        readonly rateLimiter?: RateLimiterOptions | undefined;
        readonly followRedirects?: boolean | undefined;
    }): Effect.Effect<Sender<Payload, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, CircuitBreaker.CircuitBreakerError>, ELoad | Cause.IllegalArgumentError, RLoad> {
        return Effect.gen(function* () {
            const timeout = yield* parseTimeout(options.timeout, defaultTimeout);
            const keys = yield* loadSigningKeys(options.endpoint.protocol, options.secrets);
            const destination = options.destination ?? Destination.publicOnly;
            const followRedirects = options.followRedirects ?? false;
            const signDefault: Signer<ESign> = (input) => options.endpoint.protocol.signMessage(keys, input);
            const loadSigner = (secrets: Array.NonEmptyReadonlyArray<KeyInput>) =>
                Effect.map(
                    loadSigningKeys(options.endpoint.protocol, secrets),
                    (loaded): Signer<ESign> =>
                        (input) =>
                            options.endpoint.protocol.signMessage(loaded, input),
                );
            const breaker = options.circuitBreaker;
            const guard = <E, R>(http: HttpClient.HttpClient.With<E, R>, request: HttpClientRequest.HttpClientRequest): Effect.Effect<HttpClientResponse.HttpClientResponse, E | CircuitBreaker.CircuitBreakerError, R> =>
                breaker === undefined ? http.execute(request) : HttpClient.withCircuitBreaker(http, { breaker }).execute(request);
            return new Sender<Payload, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, CircuitBreaker.CircuitBreakerError>(options.endpoint, destination, timeout, followRedirects, signDefault, loadSigner, options.retry, guard, options.rateLimiter);
        });
    }

    // --- [INSTANCE]

    readonly endpoint: Endpoint<Endpoint['protocol'], S>;
    readonly destination: Destination;
    readonly timeout: Duration.Duration;
    readonly followRedirects: boolean;
    readonly #signDefault: Signer<ESign>;
    readonly #loadSigner: (secrets: Array.NonEmptyReadonlyArray<KeyInput>) => Effect.Effect<Signer<ESign>, ELoad | Cause.IllegalArgumentError, RLoad>;
    readonly #defaultRetry: Schedule.Schedule<unknown, HttpClientError.HttpClientError, ERetry, RRetry> | undefined;
    readonly #guard: <E, R>(http: HttpClient.HttpClient.With<E, R>, request: HttpClientRequest.HttpClientRequest) => Effect.Effect<HttpClientResponse.HttpClientResponse, E | EBreaker, R>;
    readonly #rateLimiter: RateLimiterOptions | undefined;

    private constructor(
        endpoint: Endpoint<Endpoint['protocol'], S>,
        destination: Destination,
        timeout: Duration.Duration,
        followRedirects: boolean,
        signDefault: Signer<ESign>,
        loadSigner: (secrets: Array.NonEmptyReadonlyArray<KeyInput>) => Effect.Effect<Signer<ESign>, ELoad | Cause.IllegalArgumentError, RLoad>,
        defaultRetry: Schedule.Schedule<unknown, HttpClientError.HttpClientError, ERetry, RRetry> | undefined,
        guard: <E, R>(http: HttpClient.HttpClient.With<E, R>, request: HttpClientRequest.HttpClientRequest) => Effect.Effect<HttpClientResponse.HttpClientResponse, E | EBreaker, R>,
        rateLimiter: RateLimiterOptions | undefined,
    ) {
        this.endpoint = endpoint;
        this.destination = destination;
        this.timeout = timeout;
        this.followRedirects = followRedirects;
        this.#signDefault = signDefault;
        this.#loadSigner = loadSigner;
        this.#defaultRetry = defaultRetry;
        this.#guard = guard;
        this.#rateLimiter = rateLimiter;
    }

    generateId(): Effect.Effect<string> {
        return Effect.flatMap(Effect.serviceOption(SecureRandom.SecureRandom), (random) =>
            Option.match(random, {
                onSome: (service) => Effect.provideService(this.endpoint.generateId(), SecureRandom.SecureRandom, service),
                onNone: () => Effect.sync(() => `${this.endpoint.idPrefix}${SecureRandom.uuidV7Unsafe()}`),
            }),
        );
    }

    sign(id: string, body: Uint8Array, request?: { readonly method?: string | undefined; readonly url?: string | undefined; readonly headers?: Headers.Headers | undefined }): Effect.Effect<Headers.Headers, ESign> {
        return signWith(this.#signDefault, id, body, request);
    }

    request(url: string | URL, delivery: { readonly id?: string | undefined; readonly event: S['Type'] }): Effect.Effect<HttpClientRequest.HttpClientRequest, ESign | Schema.SchemaError, S['EncodingServices']> {
        return Effect.gen({ self: this }, function* () {
            const [id, body] = yield* Effect.all([delivery.id === undefined ? this.generateId() : Effect.succeed(delivery.id), this.endpoint.encode(delivery.event)]);
            const outgoing = HttpClientRequest.post(url).pipe(HttpClientRequest.bodyUint8Array(body, this.endpoint.contentType));
            const href = Option.match(HttpClientRequest.toUrl(outgoing), { onSome: (parsed) => parsed.href, onNone: () => outgoing.url });
            const signedHeaders = yield* signWith(this.#signDefault, id, body, { method: outgoing.method, url: href, headers: outgoing.headers });
            return HttpClientRequest.setHeaders(outgoing, signedHeaders);
        });
    }

    deliver<B = never, ES = never, RS = never, Timeout extends Duration.Input | undefined = undefined>(
        url: string | URL,
        delivery: { readonly id?: string | undefined; readonly event: S['Type'] },
        overrides?: {
            readonly retry?: Schedule.Schedule<B, HttpClientError.HttpClientError, ES, RS> | undefined;
            readonly timeout?: Timeout;
            readonly destination?: Destination | undefined;
        },
    ): Effect.Effect<HttpClientResponse.HttpClientResponse, ([Timeout] extends [undefined] ? never : Cause.IllegalArgumentError) | ESign | ERetry | ES | EBreaker | HttpClientError.HttpClientError | Schema.SchemaError | WebhookError, HttpClient.HttpClient | S['EncodingServices'] | RRetry | RS>;
    deliver<B = never, ES = never, RS = never>(
        url: string | URL,
        delivery: { readonly id?: string | undefined; readonly event: S['Type'] },
        overrides?: {
            readonly retry?: Schedule.Schedule<B, HttpClientError.HttpClientError, ES, RS> | undefined;
            readonly timeout?: Duration.Input | undefined;
            readonly destination?: Destination | undefined;
        },
    ): Effect.Effect<HttpClientResponse.HttpClientResponse, Cause.IllegalArgumentError | ESign | ERetry | ES | EBreaker | HttpClientError.HttpClientError | Schema.SchemaError | WebhookError, HttpClient.HttpClient | S['EncodingServices'] | RRetry | RS> {
        return Effect.flatMap(parseTimeout(overrides?.timeout, this.timeout), (resolvedTimeout) => this.#deliverResolved(this.#signDefault, url, delivery, overrides?.retry, resolvedTimeout, overrides?.destination ?? this.destination));
    }

    outbox<B = never, ES = never, RS = never, EDL = never, RDL = never>(
        options: Omit<Parameters<typeof PersistedQueue.make>[0], 'schema'> & {
            readonly concurrency?: number | undefined;
            readonly retry?: Schedule.Schedule<B, HttpClientError.HttpClientError, ES, RS> | undefined;
            readonly timeout?: Duration.Input | undefined;
            readonly destination?: Destination | undefined;
            readonly onDeadLetter?: ((entry: { readonly url: string; readonly id: string; readonly event: S['Type'] }, cause: Cause.Cause<ESign | ERetry | ES | EBreaker | HttpClientError.HttpClientError | Schema.SchemaError | WebhookError>, attempts: number) => Effect.Effect<unknown, EDL, RDL>) | undefined;
        },
    ): Effect.Effect<
        (
            entry: { readonly url: string | URL; readonly id?: string | undefined; readonly event: S['Type'] },
            offer?: Omit<NonNullable<Parameters<PersistedQueue.PersistedQueue<never>['offer']>[1]>, 'id'>,
        ) => Effect.Effect<string, PersistedQueue.PersistedQueueError | Schema.SchemaError, S['EncodingServices'] | S['DecodingServices']>,
        Cause.IllegalArgumentError,
        PersistedQueue.PersistedQueueFactory | Scope.Scope | HttpClient.HttpClient | S['EncodingServices'] | S['DecodingServices'] | RRetry | RS | RDL
    > {
        return Effect.gen({ self: this }, function* () {
            const { retry: outboxRetry, timeout: outboxTimeoutInput, destination: outboxDestination, ...workerOptions } = options;
            const outboxTimeout = yield* parseTimeout(outboxTimeoutInput, this.timeout);
            const resolvedDestination = outboxDestination ?? this.destination;
            const eventSchema: Schema.Codec<S['Type'], Schema.Json, S['DecodingServices'], S['EncodingServices']> = Schema.toCodecJson(this.endpoint.payload);
            const queue = yield* Delivery.workers(
                Schema.Struct({ url: Schema.String, event: eventSchema }),
                ({ url, event }, id) => ({ url, id, event }),
                ({ url, id, event }) => this.#deliverResolved(this.#signDefault, url, { id, event }, outboxRetry, outboxTimeout, resolvedDestination),
                { ...workerOptions, failureMessage: 'webhook outbox delivery failed' },
            );
            return (entry, offer) => Effect.flatMap(entry.id === undefined ? this.generateId() : Effect.succeed(entry.id), (id) => queue.offer({ url: Predicate.isString(entry.url) ? entry.url : entry.url.href, event: entry.event }, { ...offer, id }));
        });
    }

    broadcast<
        Sub extends {
            readonly id: string;
            readonly url: string | URL;
            readonly eventTypes?: readonly string[] | undefined;
            readonly secrets?: Array.NonEmptyReadonlyArray<KeyInput> | undefined;
        },
    >(
        subscribers: readonly Sub[],
        event: S['Type'],
        options?: { readonly id?: string | undefined; readonly concurrency?: number | undefined },
    ): Effect.Effect<
        readonly {
            readonly subscriberId: string;
            readonly outcome: Result.Result<HttpClientResponse.HttpClientResponse, ([Sub['secrets']] extends [undefined] ? never : ELoad | Cause.IllegalArgumentError) | ESign | ERetry | EBreaker | HttpClientError.HttpClientError | Schema.SchemaError | WebhookError>;
        }[],
        Cause.IllegalArgumentError,
        HttpClient.HttpClient | S['EncodingServices'] | RRetry | ([Sub['secrets']] extends [undefined] ? never : RLoad)
    >;
    broadcast(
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
    > {
        return Effect.gen({ self: this }, function* () {
            const concurrency = yield* Delivery.positiveInteger('concurrency', options?.concurrency ?? defaultBroadcastConcurrency);
            const eventType = this.endpoint.eventTypeOf(event);
            const matched = subscribers.filter((subscriber) => subscriber.eventTypes === undefined || (Option.isSome(eventType) && subscriber.eventTypes.includes(eventType.value)));
            const deliverSubscriber = (subscriber: (typeof matched)[number]) =>
                Effect.map(
                    Effect.result(
                        subscriber.secrets === undefined
                            ? this.#deliverResolved(this.#signDefault, subscriber.url, { id: options?.id, event }, undefined, this.timeout, this.destination)
                            : Effect.flatMap(this.#loadSigner(subscriber.secrets), (signer) => this.#deliverResolved(signer, subscriber.url, { id: options?.id, event }, undefined, this.timeout, this.destination)),
                    ),
                    (outcome) => ({ subscriberId: subscriber.id, outcome }),
                );
            return yield* Effect.forEach(matched, deliverSubscriber, { concurrency });
        });
    }

    #deliverResolved<B = never, ES = never, RS = never>(
        signer: Signer<ESign>,
        url: string | URL,
        delivery: { readonly id?: string | undefined; readonly event: S['Type'] },
        overrideRetry: Schedule.Schedule<B, HttpClientError.HttpClientError, ES, RS> | undefined,
        resolvedTimeout: Duration.Duration,
        resolvedDestination: Destination,
    ): Effect.Effect<HttpClientResponse.HttpClientResponse, ESign | ERetry | ES | EBreaker | HttpClientError.HttpClientError | Schema.SchemaError | WebhookError, HttpClient.HttpClient | S['EncodingServices'] | RRetry | RS> {
        const retrySchedule: Schedule.Schedule<unknown, HttpClientError.HttpClientError, ERetry | ES, RRetry | RS> | undefined = overrideRetry ?? this.#defaultRetry;
        const guardedRetry =
            retrySchedule === undefined
                ? undefined
                : retrySchedule.pipe(
                      Schedule.toStep,
                      Effect.map((step) => (now: number, input: unknown) => (HttpClientError.isHttpClientError(input) ? step(now, input) : Cause.done<unknown>(undefined))),
                      Schedule.fromStep,
                  );
        return telemetry.measure(
            Effect.gen({ self: this }, function* () {
                const target = yield* resolvedDestination.resolve(url);
                const [client, id, body] = yield* Effect.all([HttpClient.HttpClient, delivery.id === undefined ? this.generateId() : Effect.succeed(delivery.id), this.endpoint.encode(delivery.event)]);
                const outgoing = HttpClientRequest.post(target.href).pipe(HttpClientRequest.bodyUint8Array(body, this.endpoint.contentType));
                const perAttempt = HttpClient.makeWith(
                    Effect.fnUntraced(function* (requestEffect: Effect.Effect<HttpClientRequest.HttpClientRequest>) {
                        const req = yield* requestEffect;
                        const headers = yield* signWith(signer, id, body, { method: req.method, url: target.href, headers: req.headers });
                        return yield* client.execute(HttpClientRequest.setHeaders(req, headers));
                    }),
                    Effect.succeed,
                );
                const timed = perAttempt.pipe(HttpClient.timeout(resolvedTimeout), HttpClient.filterStatusOk);
                const limited = this.#rateLimiter === undefined ? timed : HttpClient.withRateLimiter(timed, { ...this.#rateLimiter, key: this.#rateLimiter.key ?? target.origin, failsWith: 'HttpClientError' });
                const executed: Effect.Effect<HttpClientResponse.HttpClientResponse, ESign | ERetry | ES | EBreaker | HttpClientError.HttpClientError, RRetry | RS> =
                    guardedRetry === undefined ? this.#guard(limited, outgoing) : this.#guard(HttpClient.retryTransient(limited, { retryOn: 'errors-only', schedule: guardedRetry }), outgoing);
                if (this.followRedirects) {
                    return yield* executed;
                }
                const existingInit = yield* Effect.serviceOption(FetchHttpClient.RequestInit);
                return yield* Effect.provideService(executed, FetchHttpClient.RequestInit, { ...Option.getOrUndefined(existingInit), redirect: 'manual' });
            }),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const signWith = <ESign>(signer: Signer<ESign>, id: string, body: Uint8Array, request?: { readonly method?: string | undefined; readonly url?: string | undefined; readonly headers?: Headers.Headers | undefined }): Effect.Effect<Headers.Headers, ESign> =>
    Effect.flatMap(DateTime.now, (now) =>
        signer({
            id,
            method: request?.method ?? 'POST',
            url: request?.url ?? 'https://webhook.local/',
            headers: request?.headers ?? Headers.empty,
            body,
            now,
        }),
    );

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

const loadSigningKeys = <KeyInput, Key extends { readonly canSign: boolean }, ELoad, RLoad>(protocol: { loadKey(input: KeyInput): Effect.Effect<Key, ELoad, RLoad> }, secrets: Array.NonEmptyReadonlyArray<KeyInput>): Effect.Effect<Array.NonEmptyArray<Key>, ELoad | Cause.IllegalArgumentError, RLoad> =>
    Effect.gen(function* () {
        const keys = yield* Effect.forEach(secrets, (secret) => protocol.loadKey(secret));
        if (keys.some((key) => !key.canSign)) {
            return yield* new Cause.IllegalArgumentError('secrets: signing requires a shared secret or private key, received a verify-only key');
        }
        return keys;
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sender };
