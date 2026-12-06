import { METRIC_MESSAGING_CLIENT_OPERATION_DURATION, METRIC_MESSAGING_CLIENT_SENT_MESSAGES } from '@opentelemetry/semantic-conventions/incubating';
import { type Array, Cause, Context, DateTime, Duration, Effect, Function, Option, Predicate, type Result, Schedule, Schema, Struct, type Types } from 'effect';
import { type CryptoError, SecureRandom } from 'effect/crypto';
import { Base64 } from 'effect/encoding';
import { FetchHttpClient, Headers, HttpBody, HttpClient, HttpClientError, HttpClientRequest, type HttpClientResponse } from 'effect/http';
import type { CircuitBreaker, PersistedQueue } from 'effect/persistence';
import { Delivery } from '#/delivery';
import { Destination } from '#/destination';
import type { Endpoint } from '#/endpoint';
import { WebhookError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type SignInput = Parameters<Endpoint['protocol']['signMessage']>[1];
type RateLimiterOptions = Omit<HttpClient.WithRateLimiter.Options, 'key' | 'failsWith'> & { readonly key?: HttpClient.WithRateLimiter.Options['key'] | undefined };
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
            readonly verifyChallengeKeys?: ((this: Endpoint['protocol'], keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Key>>, challenge: string, header: string) => Effect.Effect<void, CryptoError.CryptoError | Cause.IllegalArgumentError | WebhookError>) | undefined;
        },
        Payload
    >;
    readonly secrets: Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>;
    readonly circuitBreaker?: Breaker;
    readonly rateLimiter?: RateLimiterOptions | undefined;
    readonly followRedirects?: boolean | undefined;
    readonly origin?: string | undefined;
}
interface SenderConfig<KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, EBreaker> {
    readonly signDefault: Signer<ESign>;
    readonly loadSigner: (secrets: Array.NonEmptyReadonlyArray<KeyInput>) => Effect.Effect<Signer<ESign>, ELoad | Cause.IllegalArgumentError, RLoad>;
    readonly verifyChallenge: ((challenge: string, header: string) => Effect.Effect<void, CryptoError.CryptoError | Cause.IllegalArgumentError | WebhookError>) | undefined;
    readonly retry: Schedule.Schedule<unknown, HttpClientError.HttpClientError, ERetry, RRetry> | undefined;
    readonly guard: <E, R>(http: HttpClient.HttpClient.With<E, R>, request: HttpClientRequest.HttpClientRequest) => Effect.Effect<HttpClientResponse.HttpClientResponse, E | EBreaker, R>;
    readonly limit: (http: HttpClient.HttpClient.With<HttpClientError.HttpClientError | ESign | WebhookError>) => HttpClient.HttpClient.With<HttpClientError.HttpClientError | ESign | WebhookError>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const emptyChallengeBody = new TextEncoder().encode('{}');
const emptyBytes = new Uint8Array();

// --- [SERVICES] ------------------------------------------------------------------------

class Sender<S extends Schema.Top = Schema.Top, KeyInput = never, ELoad = never, RLoad = never, ESign = never, ERetry = never, RRetry = never, EBreaker = never> {
    // --- [METRICS]

    static readonly #delivery = new Delivery('Webhook.deliver', 'send', { name: METRIC_MESSAGING_CLIENT_SENT_MESSAGES, description: 'Number of webhook deliveries attempted' }, { name: METRIC_MESSAGING_CLIENT_OPERATION_DURATION, description: 'Duration of webhook delivery operations in seconds' });
    static readonly metrics = { sentMessages: Sender.#delivery.metrics.count, operationDuration: Sender.#delivery.metrics.duration };

    // --- [CONSTRUCTORS]

    static make<KeyInput, Key extends { readonly canSign: boolean }, ELoad, RLoad, ESign, Payload extends Schema.Top, B = never, ERetry = never, RRetry = never, Breaker extends CircuitBreaker.CircuitBreaker | undefined = undefined>(
        options: SenderOptions<KeyInput, Key, ELoad, RLoad, ESign, Payload, B, ERetry, RRetry, Breaker>,
    ): Effect.Effect<Sender<Payload, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, [Breaker] extends [undefined] ? never : CircuitBreaker.CircuitBreakerError>, ELoad | Cause.IllegalArgumentError, RLoad>;
    static make<KeyInput, Key extends { readonly canSign: boolean }, ELoad, RLoad, ESign, Payload extends Schema.Top, B = never, ERetry = never, RRetry = never>(
        options: SenderOptions<KeyInput, Key, ELoad, RLoad, ESign, Payload, B, ERetry, RRetry>,
    ): Effect.Effect<Sender<Payload, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, CircuitBreaker.CircuitBreakerError>, ELoad | Cause.IllegalArgumentError, RLoad> {
        return Effect.gen(function* () {
            const { endpoint, secrets, destination = Destination.publicOnly, followRedirects = false, retry, circuitBreaker: breaker, rateLimiter } = options;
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
            const keys = yield* loadKeys(secrets);
            const signWithKeys = (loaded: Array.NonEmptyReadonlyArray<Key>) => (input: SignInput) => protocol.signMessage(loaded, input);
            const { verifyChallengeKeys } = protocol;
            return new Sender<Payload, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, CircuitBreaker.CircuitBreakerError>(endpoint, destination, timeout, followRedirects, origin, {
                signDefault: signWithKeys(keys),
                loadSigner: (next) => Effect.map(loadKeys(next), signWithKeys),
                verifyChallenge: verifyChallengeKeys === undefined ? undefined : (challenge, header) => verifyChallengeKeys.call(protocol, keys, challenge, header),
                retry,
                guard: <E, R>(http: HttpClient.HttpClient.With<E, R>, request: HttpClientRequest.HttpClientRequest): Effect.Effect<HttpClientResponse.HttpClientResponse, E | CircuitBreaker.CircuitBreakerError, R> => (breaker === undefined ? http : HttpClient.withCircuitBreaker(http, { breaker })).execute(request),
                limit: rateLimiter === undefined ? Function.identity : makeRateLimiter<ESign>(rateLimiter),
            });
        });
    }

    readonly endpoint: Endpoint<Endpoint['protocol'], S>;
    readonly destination: Destination;
    readonly timeout: Duration.Duration;
    readonly followRedirects: boolean;
    readonly origin: string | undefined;
    readonly #config: SenderConfig<KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, EBreaker>;

    private constructor(endpoint: Endpoint<Endpoint['protocol'], S>, destination: Destination, timeout: Duration.Duration, followRedirects: boolean, origin: string | undefined, config: SenderConfig<KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, EBreaker>) {
        this.endpoint = endpoint;
        this.destination = destination;
        this.timeout = timeout;
        this.followRedirects = followRedirects;
        this.origin = origin;
        this.#config = config;
    }

    // --- [OPERATIONS]

    sign(id: string, body: Uint8Array, request?: { readonly method?: string | undefined; readonly url?: string | undefined; readonly headers?: Headers.Headers | undefined }) {
        return signWith(this.#config.signDefault, id, body, request);
    }

    request(url: string | URL, delivery: DeliveryInput<S['Type']>) {
        return Effect.gen({ self: this }, function* () {
            const id = delivery.id ?? (yield* this.endpoint.generateId());
            const outgoing = this.#post(url, yield* this.endpoint.encode(delivery.event));
            return yield* signRequest(this.#config.signDefault, id, outgoing, outgoing.pipe(HttpClientRequest.toUrl, Option.getOrUndefined)?.href ?? outgoing.url);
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
        return Effect.flatMap(Delivery.validateNonNegativeDuration('timeout', overrides?.timeout, this.timeout), (timeout) => this.#deliver(this.#config.signDefault, url, delivery, overrides?.retry, timeout, overrides?.destination ?? this.destination));
    }

    preflight(
        url: string | URL,
        options?: { readonly origin?: string | undefined; readonly rate?: number | undefined; readonly callback?: string | URL | undefined; readonly timeout?: Duration.Input | undefined; readonly destination?: Destination | undefined },
    ): Effect.Effect<{ readonly allowedOrigin: string; readonly allowedRate: Option.Option<number> }, Cause.IllegalArgumentError | HttpClientError.HttpClientError | WebhookError, HttpClient.HttpClient> {
        return Effect.gen({ self: this }, function* () {
            const origin = options?.origin === undefined ? this.origin : yield* Delivery.validateOriginDomain('origin', options.origin);
            if (origin === undefined) {
                return yield* new Cause.IllegalArgumentError('CloudEvents abuse protection preflight requires origin');
            }
            const rate = options?.rate === undefined ? undefined : yield* Delivery.validatePositiveInteger('rate', options.rate);
            const rawCallback = options?.callback;
            const callback = Predicate.isString(rawCallback) ? (URL.parse(rawCallback)?.href ?? (yield* new Cause.IllegalArgumentError(`callback must be a valid URL, received "${rawCallback}"`))) : rawCallback?.href;
            const timeout = yield* Delivery.validateNonNegativeDuration('timeout', options?.timeout, this.timeout);
            const target = yield* (options?.destination ?? this.destination).resolve(url);
            const blocked = (detail: string) => WebhookError.of({ _tag: 'BlockedDestination', url: target.href, detail: `abuse protection preflight ${detail}` }, 'destination');
            const headers = { 'webhook-request-origin': origin, ...(rate === undefined ? {} : { 'webhook-request-rate': `${rate}` }), ...(callback === undefined ? {} : { 'webhook-request-callback': callback }) };
            const response = yield* (yield* HttpClient.HttpClient).pipe(HttpClient.timeout(timeout), HttpClient.filterStatusOk).execute(HttpClientRequest.options(target.href, { headers })).pipe(withManualRedirect);
            const rawAllowed = Option.getOrUndefined(Headers.get(response.headers, 'webhook-allowed-origin'))?.trim();
            if (rawAllowed === undefined || (rawAllowed !== '*' && !Option.contains(Delivery.parseOriginDomain(rawAllowed), origin))) {
                return yield* blocked('rejected origin')();
            }
            const allowedOrigin = rawAllowed === '*' ? '*' : origin;
            const rawRate = Option.getOrUndefined(Headers.get(response.headers, 'webhook-allowed-rate'))?.trim();
            if (rawRate === undefined && rate !== undefined) {
                return yield* blocked('omitted allowed rate')();
            }
            const allowedRate = rawRate === undefined || rawRate === '*' ? Option.none<number>() : Option.some(yield* Effect.fromOption(Delivery.parsePositiveInteger(rawRate), blocked('returned invalid rate')));
            return { allowedOrigin, allowedRate };
        });
    }

    verifyEndpoint(url: string | URL, overrides?: { readonly challenge?: string | undefined; readonly timeout?: Duration.Input | undefined; readonly destination?: Destination | undefined }) {
        return Effect.gen({ self: this }, function* () {
            const { verifyChallenge } = this.#config;
            if (verifyChallenge === undefined) {
                return yield* new Cause.IllegalArgumentError(`${this.endpoint.protocol.signatureHeader}: protocol does not define an endpoint verification challenge`);
            }
            if (overrides?.challenge === '') {
                return yield* new Cause.IllegalArgumentError('challenge must be non-empty');
            }
            const timeout = yield* Delivery.validateNonNegativeDuration('timeout', overrides?.timeout, this.timeout);
            const target = yield* (overrides?.destination ?? this.destination).resolve(url);
            const random = overrides?.challenge === undefined ? Option.getOrUndefined(yield* Effect.serviceOption(SecureRandom.SecureRandom)) : undefined;
            const challenge = overrides?.challenge ?? Base64.encode(random === undefined ? SecureRandom.randomBytesUnsafe(32) : yield* random.randomBytes(32));
            const signed = yield* signRequest(this.#config.signDefault, yield* this.endpoint.generateId(), this.#post(target.href, emptyChallengeBody, { 'webhook-challenge': challenge }), target.href);
            const response = yield* (yield* HttpClient.HttpClient).pipe(HttpClient.timeout(timeout), HttpClient.filterStatusOk).execute(signed).pipe(withManualRedirect);
            yield* verifyChallenge(challenge, Option.getOrUndefined(Headers.get(response.headers, 'webhook-challenge-response')) ?? '');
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
            const { retry, timeout: timeoutInput, destination = this.destination, ...workerOptions } = options;
            const timeout = yield* Delivery.validateNonNegativeDuration('timeout', timeoutInput, this.timeout);
            const queue = yield* Sender.#delivery.startWorkers(
                Schema.Struct({ url: Schema.String, event: Schema.revealCodec<S['Type'], S['Encoded'], S['DecodingServices'], S['EncodingServices']>(this.endpoint.payload) }),
                ({ url, event }, id) => ({ url, id, event }),
                ({ url, id, event }) => this.#deliver(this.#config.signDefault, url, { id, event }, retry, timeout, destination),
                workerOptions,
            );
            return (entry: DeliveryInput<S['Type']> & { readonly url: string | URL }, offer?: Omit<NonNullable<Parameters<PersistedQueue.PersistedQueue<never>['offer']>[1]>, 'id'>) => {
                const record = { url: Predicate.isString(entry.url) ? entry.url : entry.url.href, event: entry.event };
                return entry.id === undefined ? Effect.flatMap(this.endpoint.generateId(), (id) => queue.offer(record, { ...offer, id })) : queue.offer(record, { ...offer, id: entry.id });
            };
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
            const eventType = Option.getOrUndefined(this.endpoint.eventTypeOf(event));
            const matched = subscribers.filter(({ eventTypes }) => eventTypes === undefined || (eventType !== undefined && eventTypes.includes(eventType)));
            return yield* Effect.forEach(
                matched,
                (subscriber) =>
                    Effect.gen({ self: this }, function* () {
                        const signer = subscriber.secrets === undefined ? this.#config.signDefault : yield* this.#config.loadSigner(subscriber.secrets);
                        return yield* this.#deliver(signer, subscriber.url, { id: options?.id, event }, undefined, this.timeout, this.destination);
                    }).pipe(
                        Effect.result,
                        Effect.map((outcome) => ({ subscriberId: subscriber.id, outcome })),
                    ),
                { concurrency },
            );
        });
    }

    #post(url: string | URL, body: Uint8Array, extra?: Readonly<Record<string, string>>) {
        return HttpClientRequest.post(url, { body: HttpBody.uint8Array(body, this.endpoint.contentType), headers: { ...(this.origin === undefined ? {} : { 'webhook-request-origin': this.origin }), ...extra } });
    }

    #deliver<B = never, ES = never, RS = never>(
        signer: Signer<ESign>,
        url: string | URL,
        delivery: DeliveryInput<S['Type']>,
        overrideRetry: Schedule.Schedule<B, HttpClientError.HttpClientError, ES, RS> | undefined,
        timeout: Duration.Duration,
        destination: Destination,
    ): Effect.Effect<HttpClientResponse.HttpClientResponse, DeliverError<ESign, ERetry, ES, EBreaker>, HttpClient.HttpClient | S['EncodingServices'] | RRetry | RS> {
        const retrySchedule: Schedule.Schedule<unknown, HttpClientError.HttpClientError, ERetry | ES, RRetry | RS> | undefined = overrideRetry ?? this.#config.retry;
        const guardedRetry =
            retrySchedule === undefined
                ? undefined
                : retrySchedule.pipe(
                      Schedule.toStep,
                      Effect.map((step) => (now: number, input: unknown) => (HttpClientError.isHttpClientError(input) ? step(now, input) : Cause.done<unknown>(undefined))),
                      Schedule.fromStep,
                  );
        return Sender.#delivery.measure(
            Effect.gen({ self: this }, function* () {
                const target = yield* destination.resolve(url);
                const client = yield* HttpClient.HttpClient;
                const id = delivery.id ?? (yield* this.endpoint.generateId());
                const outgoing = this.#post(target.href, yield* this.endpoint.encode(delivery.event));
                const perAttempt = HttpClient.makeWith(
                    Effect.fnUntraced(function* (requestEffect: Effect.Effect<HttpClientRequest.HttpClientRequest>) {
                        const request = yield* requestEffect;
                        const hop = request.url === target.href ? target : yield* destination.resolve(request.url);
                        return yield* client.execute(yield* signRequest(signer, id, request, hop.href));
                    }),
                    Effect.succeed,
                );
                const timed = (this.followRedirects ? HttpClient.followRedirects(perAttempt) : perAttempt).pipe(HttpClient.timeout(timeout), HttpClient.filterStatusOk);
                const limited = this.#config.limit(timed);
                return yield* withManualRedirect(guardedRetry === undefined ? this.#config.guard(limited, outgoing) : this.#config.guard(HttpClient.retryTransient(limited, { retryOn: 'errors-only', schedule: guardedRetry }), outgoing));
            }),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeRateLimiter = <ESign>(rateLimiter: RateLimiterOptions) => {
    class Attempt extends Context.Service<Attempt, HttpClient.HttpClient.With<HttpClientError.HttpClientError | ESign | WebhookError>>()('@rasm/webhooks/sender/Attempt') {}
    const dispatch = HttpClient.makeWith(
        Effect.fnUntraced(function* (requestEffect: Effect.Effect<HttpClientRequest.HttpClientRequest>) {
            return yield* (yield* Attempt).execute(yield* requestEffect);
        }),
        Effect.succeed,
    );
    const limited = HttpClient.withRateLimiter(dispatch, {
        ...rateLimiter,
        key: rateLimiter.key ?? ((request) => request.pipe(HttpClientRequest.toUrl, Option.match({ onNone: () => request.url, onSome: Struct.get('origin') }))),
        failsWith: 'HttpClientError',
    });
    return (http: HttpClient.HttpClient.With<HttpClientError.HttpClientError | ESign | WebhookError>) => HttpClient.transformResponse(limited, Effect.provideService(Attempt, http));
};

const withManualRedirect = <A, E, R>(effect: Effect.Effect<A, E, R>): Effect.Effect<A, E, R> => Effect.serviceOption(FetchHttpClient.RequestInit).pipe(Effect.flatMap((init) => Effect.provideService(effect, FetchHttpClient.RequestInit, { ...Option.getOrUndefined(init), redirect: 'manual' })));

const signWith = <ESign>(signer: Signer<ESign>, id: string, body: Uint8Array, request?: { readonly method?: string | undefined; readonly url?: string | undefined; readonly headers?: Headers.Headers | undefined }): Effect.Effect<Headers.Headers, ESign> =>
    Effect.flatMap(DateTime.now, (now) => signer({ id, method: request?.method ?? 'POST', url: request?.url ?? Delivery.defaultUrl, headers: request?.headers ?? Headers.empty, body, now }));

const signRequest = <ESign>(signer: Signer<ESign>, id: string, request: HttpClientRequest.HttpClientRequest, url: string) =>
    Effect.map(signWith(signer, id, request.body._tag === 'Uint8Array' ? request.body.body : emptyBytes, { method: request.method, url, headers: request.headers }), (headers) => HttpClientRequest.setHeaders(request, headers));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sender };
