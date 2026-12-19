import { ATTR_MESSAGING_OPERATION_NAME, ATTR_MESSAGING_SYSTEM_NAME, METRIC_MESSAGING_CLIENT_OPERATION_DURATION, METRIC_MESSAGING_CLIENT_SENT_MESSAGES } from '@opentelemetry/semantic-conventions/incubating';
import { HttpBinding } from '@rasm/cloudevents/bindings/http';
import type { HttpSecurityError } from '@rasm/http/errors';
import { Egress } from '@rasm/http/policy/egress';
import { Boundaries } from '@rasm/metrics/measurement/boundaries';
import { Operation } from '@rasm/metrics/measurement/operation';
import { Unit } from '@rasm/metrics/measurement/unit';
import { type Array, Cause, Context, Duration, Effect, Option, Predicate, type Record, type Result, Schedule, Schema, type Types } from 'effect';
import { type CryptoError, SecureRandom } from 'effect/crypto';
import { Base64 } from 'effect/encoding';
import { type Headers, HttpBody, HttpClient, HttpClientError, HttpClientRequest, type HttpClientResponse, type HttpMethod } from 'effect/http';
import type { CircuitBreaker } from 'effect/persistence';
import type { Endpoint } from '#/endpoint';
import { WebhookError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Signer<ESign> = (request: HttpClientRequest.HttpClientRequest, id: string) => Effect.Effect<HttpClientRequest.HttpClientRequest, ESign>;
type DeliverError<ESign, ERetry, ES, EBreaker> = ESign | ERetry | ES | EBreaker | HttpClientError.HttpClientError | Schema.SchemaError;
type HasSecrets<Sub> = Sub extends unknown ? ('secrets' extends keyof Sub ? ([Sub['secrets']] extends [undefined] ? never : true) : never) : never;
interface DeliveryInput<A> {
    readonly id?: string | undefined;
    readonly event: A;
}
interface DeliverOverrides<B = never, ES = never, RS = never> {
    readonly retry?: Schedule.Schedule<B, HttpClientError.HttpClientError, ES, RS> | undefined;
    readonly timeout?: Duration.Duration | undefined;
    readonly egress?: Egress | undefined;
}
interface Subscriber<KeyInput> {
    readonly id: string;
    readonly url: string | URL;
    readonly eventTypes?: readonly string[] | undefined;
    readonly secrets?: Array.NonEmptyReadonlyArray<KeyInput> | undefined;
}
interface SenderOptions<
    KeyInput,
    Key extends Effect.Success<ReturnType<Endpoint['protocol']['loadKey']>>,
    ELoad,
    RLoad,
    ESign,
    Payload extends Schema.Top,
    B = never,
    ERetry = never,
    RRetry = never,
    Breaker extends CircuitBreaker.CircuitBreaker | undefined = CircuitBreaker.CircuitBreaker | undefined,
> extends DeliverOverrides<B, ERetry, RRetry> {
    readonly endpoint: Endpoint<
        Endpoint['protocol'] & {
            loadKey(input: KeyInput): Effect.Effect<Key, ELoad, RLoad>;
            sign(keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Extract<Key, { readonly _tag: 'Signing' }>>>, request: HttpClientRequest.HttpClientRequest, options: { readonly nonce: string }): Effect.Effect<HttpClientRequest.HttpClientRequest, ESign>;
            readonly verifyChallengeKeys?: ((keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Key>>, challenge: string) => Effect.Effect<(response: Headers.Headers) => Effect.Effect<void, HttpSecurityError>, CryptoError.CryptoError | Cause.IllegalArgumentError>) | undefined;
        },
        Payload
    >;
    readonly secrets: Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>;
    readonly circuitBreaker?: Breaker;
    readonly rateLimiter?: (Omit<HttpClient.WithRateLimiter.Options, 'key' | 'failsWith'> & { readonly key?: HttpClient.WithRateLimiter.Options['key'] | undefined }) | undefined;
    readonly origin?: string | undefined;
}
interface SenderConfig<KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, EBreaker> {
    readonly sign: Signer<ESign>;
    readonly loadSigner: (secrets: Array.NonEmptyReadonlyArray<KeyInput>) => Effect.Effect<Signer<ESign>, ELoad | Cause.IllegalArgumentError, RLoad>;
    readonly verifyChallenge: Option.Option<(challenge: string) => Effect.Effect<(response: Headers.Headers) => Effect.Effect<void, HttpSecurityError>, CryptoError.CryptoError | Cause.IllegalArgumentError>>;
    readonly retry: Schedule.Schedule<unknown, HttpClientError.HttpClientError, ERetry, RRetry> | undefined;
    readonly guard: <E, R>(http: HttpClient.HttpClient.With<E, R>, request: HttpClientRequest.HttpClientRequest) => Effect.Effect<HttpClientResponse.HttpClientResponse, E | EBreaker, R>;
    readonly limit: (http: HttpClient.HttpClient.With<HttpClientError.HttpClientError | ESign>) => HttpClient.HttpClient.With<HttpClientError.HttpClientError | ESign>;
    readonly egress: Egress;
    readonly timeout: Duration.Duration;
    readonly origin: string | undefined;
}

// --- [MODELS] --------------------------------------------------------------------------

const Timeout = Schema.Duration.check(Schema.makeIsGreaterThan({ order: Duration.Order })(Duration.zero));
const Settings = Schema.Struct({ timeout: Timeout.pipe(Schema.withDecodingDefault(Effect.succeed(Duration.seconds(30)))), origin: Schema.optional(HttpBinding.Origin) });
const Overrides = Schema.Struct({ timeout: Schema.optional(Timeout) });
const Verification = Schema.Struct({ ...Overrides.fields, challenge: Schema.optional(Schema.NonEmptyString) });
const Preflight = Schema.Struct({ ...Overrides.fields, origin: Schema.optional(HttpBinding.Origin), rate: HttpBinding.RequestRate.pipe(Schema.toType, Schema.optional), callback: Schema.optional(Schema.Union([Schema.URL, Schema.URLFromString])) });
const Broadcast = Schema.Struct({ concurrency: Schema.Int.check(Schema.isGreaterThan(0)).pipe(Schema.withDecodingDefault(Effect.succeed(8))) });
const decodeSettings = Schema.decodeEffect(Settings);
const decodeOverrides = Schema.decodeEffect(Overrides);
const decodePreflight = Schema.decodeEffect(Preflight);
const decodeVerification = Schema.decodeEffect(Verification);
const decodeBroadcast = Schema.decodeEffect(Broadcast);
const encodeValidationRequest = Schema.encodeEffect(HttpBinding.ValidationRequest);
const decodeValidationResponse = Schema.decodeUnknownEffect(HttpBinding.ValidationResponse);
const decodeOrigin = Schema.decodeOption(HttpBinding.Origin);

// --- [SERVICES] ------------------------------------------------------------------------

class Sender<S extends Schema.Top = Schema.Top, KeyInput = never, ELoad = never, RLoad = never, ESign = never, ERetry = never, RRetry = never, EBreaker = never> {
    // --- [METRICS]

    static readonly metrics = Operation.make({
        duration: { name: METRIC_MESSAGING_CLIENT_OPERATION_DURATION, boundaries: Boundaries.logarithmic({ min: 0.005, max: 10, precision: 0.35 }) },
        count: { name: METRIC_MESSAGING_CLIENT_SENT_MESSAGES, unit: Unit.count('message') },
        fixedAttributes: { [ATTR_MESSAGING_SYSTEM_NAME]: 'webhook', [ATTR_MESSAGING_OPERATION_NAME]: 'send' },
    });

    // --- [CONSTRUCTORS]

    static make<KeyInput, Key extends Effect.Success<ReturnType<Endpoint['protocol']['loadKey']>>, ELoad, RLoad, ESign, Payload extends Schema.Top, B = never, ERetry = never, RRetry = never, Breaker extends CircuitBreaker.CircuitBreaker | undefined = undefined>(
        options: SenderOptions<KeyInput, Key, ELoad, RLoad, ESign, Payload, B, ERetry, RRetry, Breaker>,
    ): Effect.Effect<Sender<Payload, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, [Breaker] extends [undefined] ? never : CircuitBreaker.CircuitBreakerError>, ELoad | Cause.IllegalArgumentError | Schema.SchemaError, RLoad>;
    static make<KeyInput, Key extends Effect.Success<ReturnType<Endpoint['protocol']['loadKey']>>, ELoad, RLoad, ESign, Payload extends Schema.Top, B = never, ERetry = never, RRetry = never>({
        endpoint,
        secrets,
        egress = Egress.publicOnly,
        retry,
        circuitBreaker,
        rateLimiter,
        ...options
    }: SenderOptions<KeyInput, Key, ELoad, RLoad, ESign, Payload, B, ERetry, RRetry>): Effect.Effect<Sender<Payload, KeyInput, ELoad, RLoad, ESign, ERetry, RRetry, CircuitBreaker.CircuitBreakerError>, ELoad | Cause.IllegalArgumentError | Schema.SchemaError, RLoad> {
        return Effect.gen(function* () {
            const { timeout, origin } = yield* decodeSettings(options);
            const { protocol } = endpoint;
            const loadKeys = (input: Array.NonEmptyReadonlyArray<KeyInput>) =>
                Effect.forEach(input, (secret) => protocol.loadKey(secret)).pipe(
                    Effect.filterOrFail(
                        (loaded): loaded is Array.NonEmptyArray<Extract<Key, { readonly _tag: 'Signing' }>> => loaded.every(Predicate.isTagged('Signing')),
                        () => new Cause.IllegalArgumentError('secrets: signing requires a shared secret or private key, received a verify-only key'),
                    ),
                );
            const signer = (loaded: Array.NonEmptyReadonlyArray<Extract<Key, { readonly _tag: 'Signing' }>>) => (request: HttpClientRequest.HttpClientRequest, id: string) => protocol.sign(loaded, request, { nonce: id });
            const keys = yield* loadKeys(secrets);
            class Attempt extends Context.Service<Attempt, HttpClient.HttpClient.With<HttpClientError.HttpClientError | ESign>>()('@rasm/webhooks/sender/Attempt') {}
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
                verifyChallenge: Option.map(Option.fromUndefinedOr(protocol.verifyChallengeKeys), (verify) => (challenge: string) => verify.call(protocol, keys, challenge)),
                retry,
                guard: <E, R>(http: HttpClient.HttpClient.With<E, R>, request: HttpClientRequest.HttpClientRequest): Effect.Effect<HttpClientResponse.HttpClientResponse, E | CircuitBreaker.CircuitBreakerError, R> =>
                    (circuitBreaker === undefined ? http : HttpClient.withCircuitBreaker(http, { breaker: circuitBreaker })).execute(request),
                limit: (http) => Option.match(limiter, { onNone: () => http, onSome: (limited) => HttpClient.transformResponse(limited, Effect.provideService(Attempt, http)) }),
                egress,
                timeout,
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

    sign(request: HttpClientRequest.HttpClientRequest, id: string) {
        return this.#config.sign(request, id);
    }

    buildRequest(url: string | URL, delivery: DeliveryInput<S['Type']>) {
        return Effect.gen({ self: this }, function* () {
            return yield* this.sign(this.#post(url, yield* this.endpoint.encode(delivery.event)), delivery.id ?? (yield* this.endpoint.generateId()));
        });
    }

    deliver<B = never, ES = never, RS = never>(
        url: string | URL,
        delivery: DeliveryInput<S['Type']>,
        overrides?: DeliverOverrides<B, ES, RS>,
    ): Effect.Effect<HttpClientResponse.HttpClientResponse, DeliverError<ESign, ERetry, ES, EBreaker>, HttpClient.HttpClient | SecureRandom.SecureRandom | S['EncodingServices'] | RRetry | RS> {
        const schedule: Schedule.Schedule<unknown, HttpClientError.HttpClientError, ERetry | ES, RRetry | RS> | undefined = overrides?.retry ?? this.#config.retry;
        const retry = Option.map(Option.fromUndefinedOr(schedule), (chosen) =>
            chosen.pipe(
                Schedule.toStep,
                Effect.map((step) => (now: number, input: unknown) => (HttpClientError.isHttpClientError(input) ? step(now, input) : Cause.done<unknown>(undefined))),
                Schedule.fromStep,
            ),
        );
        return Effect.flatMap(decodeOverrides(overrides ?? {}), ({ timeout = this.#config.timeout }) =>
            Sender.metrics
                .measure(
                    Effect.gen({ self: this }, function* () {
                        const { guard, limit } = this.#config;
                        const egress = overrides?.egress ?? this.#config.egress;
                        const client = yield* this.#client(egress);
                        const id = delivery.id ?? (yield* this.endpoint.generateId());
                        const outgoing = this.#post(url, yield* this.endpoint.encode(delivery.event));
                        const attempt = HttpClient.makeWith(
                            Effect.fnUntraced({ self: this }, function* (request: Effect.Effect<HttpClientRequest.HttpClientRequest>) {
                                return yield* client.execute(yield* this.sign(yield* request, id));
                            }),
                            Effect.succeed,
                        );
                        const limited = limit((egress.redirects > 0 ? HttpClient.followRedirects(attempt, egress.redirects) : attempt).pipe(HttpClient.timeout(timeout), HttpClient.filterStatusOk));
                        return yield* Option.match(retry, { onNone: () => guard(limited, outgoing), onSome: (retrying) => guard(HttpClient.retryTransient(limited, { retryOn: 'errors-only', schedule: retrying }), outgoing) });
                    }),
                )
                .pipe(Effect.withSpan('Webhook.deliver', { attributes: Sender.metrics.attributes }, { captureStackTrace: false })),
        );
    }

    preflight(
        url: string | URL,
        options?: (typeof Preflight)['Encoded'] & { readonly egress?: Egress | undefined },
    ): Effect.Effect<{ readonly allowedOrigin: string; readonly allowedRate: Option.Option<number>; readonly allow: Option.Option<readonly HttpMethod.HttpMethod[]> }, Cause.IllegalArgumentError | Schema.SchemaError | HttpClientError.HttpClientError | WebhookError, HttpClient.HttpClient> {
        return Effect.gen({ self: this }, function* () {
            const { origin = this.#config.origin, rate, callback, timeout = this.#config.timeout } = yield* decodePreflight(options ?? {});
            const requestOrigin = yield* Effect.fromOption(Option.fromUndefinedOr(origin), () => new Cause.IllegalArgumentError('origin: abuse protection preflight requires an origin'));
            const validation = yield* encodeValidationRequest({ 'webhook-request-origin': requestOrigin, 'webhook-request-rate': rate, 'webhook-request-callback': callback?.href }).pipe(Effect.orDie);
            const response = yield* (yield* this.#client(options?.egress)).pipe(HttpClient.timeout(timeout), HttpClient.filterStatusOk).execute(HttpClientRequest.options(url, { headers: validation }));
            const disallowedRate = WebhookError.from({ _tag: 'DisallowedRate' }, 'webhook-allowed-rate');
            const allowance = yield* decodeValidationResponse(response.headers).pipe(
                Effect.mapError(disallowedRate),
                Effect.filterOrFail((held) => rate === undefined || held['webhook-allowed-rate'] !== undefined, disallowedRate),
            );
            const answeredOrigin = Option.fromUndefinedOr(allowance['webhook-allowed-origin']);
            const allowedRate = Option.fromUndefinedOr(allowance['webhook-allowed-rate']);
            const allow = Option.fromUndefinedOr(allowance.allow);
            yield* allow.pipe(
                Option.filter((methods) => !methods.includes('POST')),
                Option.map((methods) => WebhookError.of({ _tag: 'DisallowedMethod', allow: methods }, 'allow')),
                Effect.transposeOption,
            );
            const allowedOrigin = yield* answeredOrigin.pipe(
                Option.filter((allowed) => allowed === '*' || Option.contains(decodeOrigin(allowed), requestOrigin)),
                Option.map((allowed) => (allowed === '*' ? allowed : requestOrigin)),
                Effect.fromOption(WebhookError.from({ _tag: 'DisallowedOrigin', origin: answeredOrigin }, 'webhook-allowed-origin')),
            );
            return { allowedOrigin, allowedRate: Option.filter(allowedRate, Predicate.isNumber), allow };
        });
    }

    verifyEndpoint(url: string | URL, overrides?: (typeof Verification)['Encoded'] & { readonly egress?: Egress | undefined }) {
        return Effect.gen({ self: this }, function* () {
            const verifyChallenge = yield* Effect.fromOption(this.#config.verifyChallenge, () => new Cause.IllegalArgumentError('webhook-challenge: protocol defines no endpoint verification challenge'));
            const { timeout = this.#config.timeout, challenge = Base64.encode(yield* SecureRandom.SecureRandom.pipe(Effect.flatMap((random) => random.randomBytes(32)))) } = yield* decodeVerification(overrides ?? {});
            const check = yield* verifyChallenge(challenge);
            const signed = yield* this.sign(this.#post(url, new TextEncoder().encode('{}'), { 'webhook-challenge': challenge }), yield* this.endpoint.generateId());
            const response = yield* (yield* this.#client(overrides?.egress)).pipe(HttpClient.timeout(timeout), HttpClient.filterStatusOk).execute(signed);
            yield* check(response.headers);
        });
    }

    broadcast<Sub extends Subscriber<KeyInput>>(
        subscribers: readonly Sub[],
        event: S['Type'],
        options?: (typeof Broadcast)['Encoded'] & { readonly id?: string | undefined },
    ): Effect.Effect<
        readonly { readonly subscriberId: string; readonly outcome: Result.Result<HttpClientResponse.HttpClientResponse, ([HasSecrets<Sub>] extends [never] ? never : ELoad | Cause.IllegalArgumentError) | DeliverError<ESign, ERetry, never, EBreaker>> }[],
        Schema.SchemaError,
        HttpClient.HttpClient | SecureRandom.SecureRandom | S['EncodingServices'] | RRetry | ([HasSecrets<Sub>] extends [never] ? never : RLoad)
    >;
    broadcast(
        subscribers: readonly Subscriber<KeyInput>[],
        event: S['Type'],
        options?: (typeof Broadcast)['Encoded'] & { readonly id?: string | undefined },
    ): Effect.Effect<
        readonly { readonly subscriberId: string; readonly outcome: Result.Result<HttpClientResponse.HttpClientResponse, ELoad | Cause.IllegalArgumentError | DeliverError<ESign, ERetry, never, EBreaker>> }[],
        Schema.SchemaError,
        HttpClient.HttpClient | SecureRandom.SecureRandom | S['EncodingServices'] | RRetry | RLoad
    > {
        return Effect.gen({ self: this }, function* () {
            const { concurrency } = yield* decodeBroadcast(options ?? {});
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

    #client(egress = this.#config.egress) {
        return Effect.map(HttpClient.HttpClient, (http) => new Egress({ ...egress, redirects: 0 }).client(http));
    }

    #post(url: string | URL, body: Uint8Array, headers?: Record.ReadonlyRecord<string, string>) {
        return HttpClientRequest.post(url, { body: HttpBody.uint8Array(body, this.endpoint.contentType), headers: { ...({ 'webhook-request-origin': this.#config.origin } satisfies (typeof HttpBinding.ValidationRequest)['Encoded']), ...headers } });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sender };
