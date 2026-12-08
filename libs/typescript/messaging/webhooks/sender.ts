import { METRIC_MESSAGING_CLIENT_OPERATION_DURATION, METRIC_MESSAGING_CLIENT_SENT_MESSAGES } from '@opentelemetry/semantic-conventions/incubating';
import { type Array, Cause, Context, DateTime, Duration, Effect, Option, type Record, type Result, Schedule, Schema, String, Struct, type Types } from 'effect';
import { type CryptoError, SecureRandom } from 'effect/crypto';
import { Base64 } from 'effect/encoding';
import { FetchHttpClient, Headers, HttpBody, HttpClient, HttpClientError, HttpClientRequest, type HttpClientResponse } from 'effect/http';
import type { CircuitBreaker, PersistedQueue } from 'effect/persistence';
import { Delivery } from '#/delivery';
import { Destination } from '#/destination';
import type { Endpoint } from '#/endpoint';
import { WebhookError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type SignInput = Parameters<Endpoint['protocol']['signMessage']>[1];
type Signer<ESign> = (input: SignInput) => Effect.Effect<Headers.Headers, ESign>;
type DeliverError<ESign, ERetry, ES, EBreaker> = ESign | ERetry | ES | EBreaker | HttpClientError.HttpClientError | Schema.SchemaError | WebhookError;
type HasSecrets<Sub> = Sub extends unknown ? ('secrets' extends keyof Sub ? ([Sub['secrets']] extends [undefined] ? never : true) : never) : never;
interface DeliveryInput<A> {
    readonly id?: string | undefined;
    readonly event: A;
}
interface DeliverOverrides<B = never, ES = never, RS = never, Timeout extends Duration.Input | undefined = Duration.Input | undefined> {
    readonly retry?: Schedule.Schedule<B, HttpClientError.HttpClientError, ES, RS> | undefined;
    readonly timeout?: Timeout;
    readonly destination?: Destination | undefined;
}
interface Subscriber<KeyInput> {
    readonly id: string;
    readonly url: string | URL;
    readonly eventTypes?: readonly string[] | undefined;
    readonly secrets?: Array.NonEmptyReadonlyArray<KeyInput> | undefined;
}
interface SenderOptions<KeyInput, Key extends { readonly canSign: boolean }, ELoad, RLoad, ESign, Payload extends Schema.Top, B = never, ERetry = never, RRetry = never, Breaker extends CircuitBreaker.CircuitBreaker | undefined = CircuitBreaker.CircuitBreaker | undefined> extends DeliverOverrides<B, ERetry, RRetry> {
    readonly endpoint: Endpoint<
        Endpoint['protocol'] & {
            loadKey(input: KeyInput): Effect.Effect<Key, ELoad, RLoad>;
            signMessage(keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Key>>, input: SignInput): Effect.Effect<Headers.Headers, ESign>;
            readonly verifyChallengeKeys?: ((keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Key>>, challenge: string, header: string) => Effect.Effect<void, CryptoError.CryptoError | Cause.IllegalArgumentError | WebhookError>) | undefined;
        },
        Payload
    >;
    readonly secrets: Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>;
    readonly circuitBreaker?: Breaker;
    readonly rateLimiter?: (Omit<HttpClient.WithRateLimiter.Options, 'key' | 'failsWith'> & { readonly key?: HttpClient.WithRateLimiter.Options['key'] | undefined }) | undefined;
    readonly followRedirects?: boolean | undefined;
    readonly origin?: string | undefined;
}
interface SenderConfig<KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, EBreaker> {
    readonly sign: Signer<ESign>;
    readonly loadSigner: (secrets: Array.NonEmptyReadonlyArray<KeyInput>) => Effect.Effect<Signer<ESign>, ELoad | Cause.IllegalArgumentError, RLoad>;
    readonly verifyChallenge: Option.Option<(challenge: string, header: string) => Effect.Effect<void, CryptoError.CryptoError | Cause.IllegalArgumentError | WebhookError>>;
    readonly retry: Schedule.Schedule<unknown, HttpClientError.HttpClientError, ERetry, RRetry> | undefined;
    readonly guard: <E, R>(http: HttpClient.HttpClient.With<E, R>, request: HttpClientRequest.HttpClientRequest) => Effect.Effect<HttpClientResponse.HttpClientResponse, E | EBreaker, R>;
    readonly limit: (http: HttpClient.HttpClient.With<HttpClientError.HttpClientError | ESign | WebhookError>) => HttpClient.HttpClient.With<HttpClientError.HttpClientError | ESign | WebhookError>;
    readonly destination: Destination;
    readonly timeout: Duration.Duration;
    readonly followRedirects: boolean;
    readonly origin: string | undefined;
}

// --- [SERVICES] ------------------------------------------------------------------------

class Sender<S extends Schema.Top = Schema.Top, KeyInput = never, ELoad = never, RLoad = never, ESign = never, ERetry = never, RRetry = never, EBreaker = never> {
    // --- [METRICS]

    static readonly delivery = Delivery.make({
        operation: 'send',
        span: 'Webhook.deliver',
        count: { name: METRIC_MESSAGING_CLIENT_SENT_MESSAGES, description: 'Number of webhook deliveries attempted' },
        duration: { name: METRIC_MESSAGING_CLIENT_OPERATION_DURATION, description: 'Duration of webhook delivery operations in seconds' },
    });

    // --- [CONSTRUCTORS]

    static make<KeyInput, Key extends { readonly canSign: boolean }, ELoad, RLoad, ESign, Payload extends Schema.Top, B = never, ERetry = never, RRetry = never, Breaker extends CircuitBreaker.CircuitBreaker | undefined = undefined>(
        options: SenderOptions<KeyInput, Key, ELoad, RLoad, ESign, Payload, B, ERetry, RRetry, Breaker>,
    ): Effect.Effect<Sender<Payload, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, [Breaker] extends [undefined] ? never : CircuitBreaker.CircuitBreakerError>, ELoad | Cause.IllegalArgumentError, RLoad>;
    static make<KeyInput, Key extends { readonly canSign: boolean }, ELoad, RLoad, ESign, Payload extends Schema.Top, B = never, ERetry = never, RRetry = never>({
        endpoint,
        secrets,
        destination = Destination.publicOnly,
        followRedirects = false,
        retry,
        circuitBreaker,
        rateLimiter,
        ...options
    }: SenderOptions<KeyInput, Key, ELoad, RLoad, ESign, Payload, B, ERetry, RRetry>): Effect.Effect<Sender<Payload, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, CircuitBreaker.CircuitBreakerError>, ELoad | Cause.IllegalArgumentError, RLoad> {
        return Effect.gen(function* () {
            const timeout = yield* Delivery.validateNonNegativeDuration('timeout', options.timeout, Duration.seconds(30));
            const origin = options.origin === undefined ? undefined : yield* Delivery.validateOriginDomain('origin', options.origin);
            const { protocol } = endpoint;
            const loadKeys = (input: Array.NonEmptyReadonlyArray<KeyInput>) =>
                Effect.forEach(input, (secret) => protocol.loadKey(secret)).pipe(
                    Effect.filterOrFail(
                        (loaded) => loaded.every(Struct.get('canSign')),
                        () => new Cause.IllegalArgumentError('secrets: signing requires a shared secret or private key, received a verify-only key'),
                    ),
                );
            const signer = (loaded: Array.NonEmptyReadonlyArray<Key>) => (input: SignInput) => protocol.signMessage(loaded, input);
            const keys = yield* loadKeys(secrets);
            class Attempt extends Context.Service<Attempt, HttpClient.HttpClient.With<HttpClientError.HttpClientError | ESign | WebhookError>>()('@rasm/webhooks/sender/Attempt') {}
            const limiter = Option.map(Option.fromUndefinedOr(rateLimiter), (limits) =>
                HttpClient.withRateLimiter(
                    HttpClient.makeWith(
                        Effect.fnUntraced(function* (request: Effect.Effect<HttpClientRequest.HttpClientRequest>) {
                            return yield* (yield* Attempt).execute(yield* request);
                        }),
                        Effect.succeed,
                    ),
                    { ...limits, key: limits.key ?? ((request) => request.pipe(HttpClientRequest.toUrl, Option.getOrUndefined)?.origin ?? request.url), failsWith: 'HttpClientError' },
                ),
            );
            return new Sender<Payload, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, CircuitBreaker.CircuitBreakerError>(endpoint, {
                sign: signer(keys),
                loadSigner: (next) => Effect.map(loadKeys(next), signer),
                verifyChallenge: Option.map(Option.fromUndefinedOr(protocol.verifyChallengeKeys), (verify) => (challenge: string, header: string) => verify(keys, challenge, header)),
                retry,
                guard: <E, R>(http: HttpClient.HttpClient.With<E, R>, request: HttpClientRequest.HttpClientRequest): Effect.Effect<HttpClientResponse.HttpClientResponse, E | CircuitBreaker.CircuitBreakerError, R> =>
                    (circuitBreaker === undefined ? http : HttpClient.withCircuitBreaker(http, { breaker: circuitBreaker })).execute(request),
                limit: (http) => Option.match(limiter, { onNone: () => http, onSome: (limited) => HttpClient.transformResponse(limited, Effect.provideService(Attempt, http)) }),
                destination,
                timeout,
                followRedirects,
                origin,
            });
        });
    }

    readonly endpoint: Endpoint<Endpoint['protocol'], S>;
    readonly #config: SenderConfig<KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, EBreaker>;

    private constructor(endpoint: Endpoint<Endpoint['protocol'], S>, config: SenderConfig<KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, EBreaker>) {
        this.endpoint = endpoint;
        this.#config = config;
    }

    // --- [OPERATIONS]

    sign(id: string, body: Uint8Array, request?: { readonly method?: string | undefined; readonly url?: string | undefined; readonly headers?: Headers.Headers | undefined }) {
        return Effect.flatMap(DateTime.now, (now) => this.#config.sign({ id, method: request?.method ?? 'POST', url: request?.url ?? Delivery.defaultUrl, headers: request?.headers ?? Headers.empty, body, now }));
    }

    request(url: string | URL, delivery: DeliveryInput<S['Type']>) {
        return Effect.gen({ self: this }, function* () {
            return yield* this.#signRequest(delivery.id ?? (yield* this.endpoint.generateId()), this.#post(url, yield* this.endpoint.encode(delivery.event)));
        });
    }

    deliver<B = never, ES = never, RS = never, Timeout extends Duration.Input | undefined = undefined>(
        url: string | URL,
        delivery: DeliveryInput<S['Type']>,
        overrides?: DeliverOverrides<B, ES, RS, Timeout>,
    ): Effect.Effect<HttpClientResponse.HttpClientResponse, ([Timeout] extends [undefined] ? never : Cause.IllegalArgumentError) | DeliverError<ESign, ERetry, ES, EBreaker>, HttpClient.HttpClient | S['EncodingServices'] | RRetry | RS>;
    deliver<B = never, ES = never, RS = never>(
        url: string | URL,
        delivery: DeliveryInput<S['Type']>,
        overrides?: DeliverOverrides<B, ES, RS>,
    ): Effect.Effect<HttpClientResponse.HttpClientResponse, Cause.IllegalArgumentError | DeliverError<ESign, ERetry, ES, EBreaker>, HttpClient.HttpClient | S['EncodingServices'] | RRetry | RS> {
        const schedule: Schedule.Schedule<unknown, HttpClientError.HttpClientError, ERetry | ES, RRetry | RS> | undefined = overrides?.retry ?? this.#config.retry;
        const retry = Option.map(Option.fromUndefinedOr(schedule), (chosen) =>
            chosen.pipe(
                Schedule.toStep,
                Effect.map((step) => (now: number, input: unknown) => (HttpClientError.isHttpClientError(input) ? step(now, input) : Cause.done<unknown>(undefined))),
                Schedule.fromStep,
            ),
        );
        return Effect.flatMap(Delivery.validateNonNegativeDuration('timeout', overrides?.timeout, this.#config.timeout), (timeout) =>
            Sender.delivery.measure(
                Effect.gen({ self: this }, function* () {
                    const { guard, limit, followRedirects } = this.#config;
                    const destination = overrides?.destination ?? this.#config.destination;
                    const target = yield* destination.resolve(url);
                    const client = yield* manualRedirectClient;
                    const id = delivery.id ?? (yield* this.endpoint.generateId());
                    const outgoing = this.#post(target.href, yield* this.endpoint.encode(delivery.event));
                    const attempt = HttpClient.makeWith(
                        Effect.fnUntraced({ self: this }, function* (request: Effect.Effect<HttpClientRequest.HttpClientRequest>) {
                            const hop = yield* request;
                            yield* Effect.when(destination.resolve(hop.url), Effect.succeed(hop.url !== target.href));
                            return yield* client.execute(yield* this.#signRequest(id, hop));
                        }),
                        Effect.succeed,
                    );
                    const limited = limit((followRedirects ? HttpClient.followRedirects(attempt) : attempt).pipe(HttpClient.timeout(timeout), HttpClient.filterStatusOk));
                    return yield* Option.match(retry, { onNone: () => guard(limited, outgoing), onSome: (retrying) => guard(HttpClient.retryTransient(limited, { retryOn: 'errors-only', schedule: retrying }), outgoing) });
                }),
            ),
        );
    }

    preflight(
        url: string | URL,
        options?: { readonly origin?: string | undefined; readonly rate?: number | undefined; readonly callback?: string | URL | undefined; readonly timeout?: Duration.Input | undefined; readonly destination?: Destination | undefined },
    ): Effect.Effect<{ readonly allowedOrigin: string; readonly allowedRate: Option.Option<number> }, Cause.IllegalArgumentError | HttpClientError.HttpClientError | WebhookError, HttpClient.HttpClient> {
        return Effect.gen({ self: this }, function* () {
            const origin = yield* options?.origin === undefined ? Effect.fromOption(Option.fromUndefinedOr(this.#config.origin), () => new Cause.IllegalArgumentError('CloudEvents abuse protection preflight requires origin')) : Delivery.validateOriginDomain('origin', options.origin);
            const rate = yield* Option.fromUndefinedOr(options?.rate).pipe(
                Option.map((requested) => Delivery.validatePositiveInteger('rate', requested)),
                Effect.transposeOption,
            );
            const callback = options?.callback === undefined ? undefined : (URL.parse(options.callback)?.href ?? (yield* new Cause.IllegalArgumentError(`callback must be a valid URL, received "${options.callback}"`)));
            const timeout = yield* Delivery.validateNonNegativeDuration('timeout', options?.timeout, this.#config.timeout);
            const target = yield* (options?.destination ?? this.#config.destination).resolve(url);
            const blocked = (detail: string) => WebhookError.of({ _tag: 'BlockedDestination', url: target.href, detail: `abuse protection preflight ${detail}` }, 'destination');
            const response = yield* (yield* manualRedirectClient)
                .pipe(HttpClient.timeout(timeout), HttpClient.filterStatusOk)
                .execute(HttpClientRequest.options(target.href, { headers: { 'webhook-request-origin': origin, 'webhook-request-rate': Option.getOrUndefined(rate)?.toString(), 'webhook-request-callback': callback } }));
            const allowedOrigin = yield* Headers.get(response.headers, 'webhook-allowed-origin').pipe(
                Option.map(String.trim),
                Option.filter((allowed) => allowed === '*' || Option.contains(Delivery.parseOriginDomain(allowed), origin)),
                Option.map((allowed) => (allowed === '*' ? allowed : origin)),
                Effect.fromOption(blocked('rejected origin')),
            );
            const allowedRate = Option.map(Headers.get(response.headers, 'webhook-allowed-rate'), String.trim);
            yield* Effect.when(blocked('omitted allowed rate')(), Effect.succeed(Option.isNone(allowedRate) && Option.isSome(rate)));
            return {
                allowedOrigin,
                allowedRate: yield* allowedRate.pipe(
                    Option.filter((raw) => raw !== '*'),
                    Option.map((raw) => Effect.fromOption(Delivery.parsePositiveInteger(raw), blocked('returned invalid rate'))),
                    Effect.transposeOption,
                ),
            };
        });
    }

    verifyEndpoint(url: string | URL, overrides?: { readonly challenge?: string | undefined; readonly timeout?: Duration.Input | undefined; readonly destination?: Destination | undefined }) {
        return Effect.gen({ self: this }, function* () {
            const verifyChallenge = yield* Effect.fromOption(this.#config.verifyChallenge, () => new Cause.IllegalArgumentError(`${this.endpoint.protocol.signatureHeader}: protocol does not define an endpoint verification challenge`));
            yield* Effect.when(new Cause.IllegalArgumentError('challenge must be non-empty'), Effect.succeed(overrides?.challenge === ''));
            const timeout = yield* Delivery.validateNonNegativeDuration('timeout', overrides?.timeout, this.#config.timeout);
            const target = yield* (overrides?.destination ?? this.#config.destination).resolve(url);
            const challenge = overrides?.challenge ?? Base64.encode(yield* Effect.serviceOption(SecureRandom.SecureRandom).pipe(Effect.flatMap(Option.match({ onSome: (random) => random.randomBytes(32), onNone: () => Effect.sync(() => SecureRandom.randomBytesUnsafe(32)) }))));
            const signed = yield* this.#signRequest(yield* this.endpoint.generateId(), this.#post(target.href, new TextEncoder().encode('{}'), { 'webhook-challenge': challenge }));
            const response = yield* (yield* manualRedirectClient).pipe(HttpClient.timeout(timeout), HttpClient.filterStatusOk).execute(signed);
            yield* verifyChallenge(
                challenge,
                Option.getOrElse(Headers.get(response.headers, 'webhook-challenge-response'), () => ''),
            );
        });
    }

    outbox<B = never, ES = never, RS = never, EDL = never, RDL = never>(
        options: Omit<Parameters<typeof PersistedQueue.make>[0], 'schema'> &
            DeliverOverrides<B, ES, RS> & {
                readonly concurrency?: number | undefined;
                readonly onDeadLetter?: ((entry: { readonly url: string; readonly id: string; readonly event: S['Type'] }, cause: Cause.Cause<DeliverError<ESign, ERetry, ES, EBreaker>>, attempts: number) => Effect.Effect<unknown, EDL, RDL>) | undefined;
            },
    ) {
        return Effect.gen({ self: this }, function* () {
            const { retry, timeout, destination = this.#config.destination, ...workerOptions } = options;
            const sender = new Sender<S, KeyInput, ELoad, RLoad, ESign, ERetry | ES, RRetry | RS, EBreaker>(this.endpoint, {
                ...this.#config,
                retry: retry ?? this.#config.retry,
                timeout: yield* Delivery.validateNonNegativeDuration('timeout', timeout, this.#config.timeout),
                destination,
            });
            const queue = yield* Sender.delivery.startWorkers({
                ...workerOptions,
                fields: { url: Schema.String, event: Schema.revealCodec<S['Type'], S['Encoded'], S['DecodingServices'], S['EncodingServices']>(this.endpoint.payload) },
                handle: ({ url, id, event }) => sender.deliver(url, { id, event }),
            });
            return (entry: DeliveryInput<S['Type']> & { readonly url: string | URL }, offer?: Omit<NonNullable<Parameters<PersistedQueue.PersistedQueue<never>['offer']>[1]>, 'id'>) =>
                Effect.flatMap(entry.id === undefined ? this.endpoint.generateId() : Effect.succeed(entry.id), (id) => queue.offer({ url: entry.url.toString(), event: entry.event }, { ...offer, id }));
        });
    }

    broadcast<Sub extends Subscriber<KeyInput>>(
        subscribers: readonly Sub[],
        event: S['Type'],
        options?: { readonly id?: string | undefined; readonly concurrency?: number | undefined },
    ): Effect.Effect<
        readonly { readonly subscriberId: string; readonly outcome: Result.Result<HttpClientResponse.HttpClientResponse, ([HasSecrets<Sub>] extends [never] ? never : ELoad | Cause.IllegalArgumentError) | DeliverError<ESign, ERetry, never, EBreaker>> }[],
        Cause.IllegalArgumentError,
        HttpClient.HttpClient | S['EncodingServices'] | RRetry | ([HasSecrets<Sub>] extends [never] ? never : RLoad)
    >;
    broadcast(
        subscribers: readonly Subscriber<KeyInput>[],
        event: S['Type'],
        options?: { readonly id?: string | undefined; readonly concurrency?: number | undefined },
    ): Effect.Effect<readonly { readonly subscriberId: string; readonly outcome: Result.Result<HttpClientResponse.HttpClientResponse, ELoad | Cause.IllegalArgumentError | DeliverError<ESign, ERetry, never, EBreaker>> }[], Cause.IllegalArgumentError, HttpClient.HttpClient | S['EncodingServices'] | RRetry | RLoad> {
        return Effect.gen({ self: this }, function* () {
            const concurrency = yield* Delivery.validatePositiveInteger('concurrency', options?.concurrency ?? 8);
            const eventType = this.endpoint.eventTypeOf(event);
            return yield* Effect.forEach(
                subscribers.filter(({ eventTypes }) => eventTypes === undefined || Option.exists(eventType, (type) => eventTypes.includes(type))),
                (subscriber) =>
                    Effect.gen({ self: this }, function* () {
                        const sign = subscriber.secrets === undefined ? this.#config.sign : yield* this.#config.loadSigner(subscriber.secrets);
                        return yield* new Sender<S, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, EBreaker>(this.endpoint, { ...this.#config, sign }).deliver(subscriber.url, { id: options?.id, event });
                    }).pipe(
                        Effect.result,
                        Effect.map((outcome) => ({ subscriberId: subscriber.id, outcome })),
                    ),
                { concurrency },
            );
        });
    }

    #post(url: string | URL, body: Uint8Array, headers?: Record.ReadonlyRecord<string, string>) {
        return HttpClientRequest.post(url, { body: HttpBody.uint8Array(body, this.endpoint.contentType), headers: { 'webhook-request-origin': this.#config.origin, ...headers } });
    }

    #signRequest(id: string, request: HttpClientRequest.HttpClientRequest) {
        return Effect.map(
            this.sign(id, request.body._tag === 'Uint8Array' ? request.body.body : new Uint8Array(), {
                method: request.method,
                url: request.pipe(HttpClientRequest.removeHash, HttpClientRequest.toUrl, Option.getOrUndefined)?.href ?? request.url,
                headers: request.headers,
            }),
            (headers) => HttpClientRequest.setHeaders(request, headers),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const manualRedirectClient = Effect.map(HttpClient.HttpClient, (client) =>
    HttpClient.transformResponse(client, (response) => Effect.serviceOption(FetchHttpClient.RequestInit).pipe(Effect.flatMap((init) => Effect.provideService(response, FetchHttpClient.RequestInit, { ...Option.getOrUndefined(init), redirect: 'manual' })))),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sender };
