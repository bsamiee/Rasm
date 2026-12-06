import { METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, METRIC_MESSAGING_PROCESS_DURATION } from '@opentelemetry/semantic-conventions/incubating';
import { type Array, type Cause, DateTime, Duration, Effect, Function, type Layer, Option, Predicate, type Schema, type Scope, String, type Types } from 'effect';
import { type CryptoError, Digest } from 'effect/crypto';
import { Headers, HttpEffect, type HttpMiddleware, HttpRouter, type HttpServerError, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { type PersistedQueue, Persistence } from 'effect/persistence';
import { Delivery } from '#/delivery';
import type { Endpoint } from '#/endpoint';
import { WebhookError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type VerifyInput = Parameters<Endpoint['protocol']['verifyMessage']>[1];
type RouteOptions = NonNullable<Parameters<typeof HttpRouter.route>[3]>;
type ReceiveError = CryptoError.CryptoError | HttpServerError.HttpServerError | Schema.SchemaError | WebhookError;
type DeduplicationError<D> = [D] extends [undefined] ? never : Persistence.PersistenceError;
type DeduplicationServices<D> = [D] extends [undefined] ? never : Persistence.BackingPersistence | Scope.Scope;
type QueueServices<Payload extends Schema.Top, RH, RDL, Q> = [Q] extends [undefined] ? never : PersistedQueue.PersistedQueueFactory | Scope.Scope | Payload['EncodingServices'] | Payload['DecodingServices'] | RH | RDL;
type MountRoute<Payload extends Schema.Top, EH, RH, EResolve, RResolve, D, Q> = HttpRouter.Route<
    ([Q] extends [undefined] ? EH : PersistedQueue.PersistedQueueError) | EResolve | DeduplicationError<D> | ReceiveError,
    Exclude<([Q] extends [undefined] ? RH : Payload['EncodingServices']) | RResolve | Payload['DecodingServices'], HttpRouter.Provided>
>;
type VerifyingProtocol<KeyInput, Key, ELoad, RLoad> = Endpoint['protocol'] & {
    loadKey(input: KeyInput): Effect.Effect<Key, ELoad, RLoad>;
    verifyMessage(keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Key>>, input: VerifyInput): ReturnType<Endpoint['protocol']['verifyMessage']>;
    readonly challengeResponse?: ((this: Endpoint['protocol'], keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Key>>, headers: Headers.Headers) => Effect.Effect<Option.Option<Headers.Headers>, CryptoError.CryptoError>) | undefined;
};
type QueueOptions<A, E, EDL, RDL> = Omit<Parameters<typeof PersistedQueue.make>[0], 'schema'> & {
    readonly concurrency?: number | undefined;
    readonly onDeadLetter?: ((delivery: VerifiedDelivery<A>, cause: Cause.Cause<Types.NoInfer<E>>, attempts: number) => Effect.Effect<unknown, EDL, RDL>) | undefined;
};
type MountOptions<
    Payload extends Schema.Top,
    EH,
    RH,
    EDL = never,
    RDL = never,
    D extends DeduplicationOptions | undefined = DeduplicationOptions | undefined,
    A extends AbuseProtectionOptions | undefined = AbuseProtectionOptions | undefined,
    Q extends QueueOptions<Payload['Type'], EH, EDL, RDL> | undefined = QueueOptions<Payload['Type'], EH, EDL, RDL> | undefined,
> = ReceiverOptions<D, A> &
    RouteOptions & {
        readonly path: HttpRouter.PathInput;
        readonly handle: (delivery: VerifiedDelivery<Payload['Type']>, attempts: number) => Effect.Effect<unknown, EH, RH>;
        readonly queue?: Q;
    };
interface VerifiedDelivery<A> {
    readonly id: string;
    readonly event: A;
}
interface DeduplicationOptions {
    readonly storeId: string;
    readonly ttl?: Duration.Input | undefined;
}
interface AbuseProtectionOptions {
    readonly allowedOrigins: '*' | Array.NonEmptyReadonlyArray<string>;
    readonly allowedRate?: '*' | number | undefined;
    readonly requireOriginHeader?: boolean | undefined;
}
interface ReceiverOptions<D extends DeduplicationOptions | undefined = DeduplicationOptions | undefined, A extends AbuseProtectionOptions | undefined = AbuseProtectionOptions | undefined> {
    readonly requireContentType?: boolean | undefined;
    readonly deduplicate?: D;
    readonly abuseProtection?: A;
}
interface DynamicSecrets<KeyInput, ESec, RSec> {
    readonly secrets?: undefined;
    readonly resolveSecrets: (headers: Headers.Headers) => Effect.Effect<Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>, ESec, RSec>;
}
interface ReceiverConfig<EResolve, RResolve, EDeduplication> {
    readonly verifySignature: (headers: Headers.Headers, input: VerifyInput) => Effect.Effect<{ readonly id: Option.Option<string>; readonly queryAuth?: boolean | undefined }, EResolve | CryptoError.CryptoError | WebhookError, RResolve>;
    readonly respondChallenge: ((headers: Headers.Headers) => Effect.Effect<Option.Option<Headers.Headers>, EResolve | CryptoError.CryptoError, RResolve>) | undefined;
    readonly digest: Digest.Digest['Service'];
    readonly requireContentType: boolean;
    readonly deduplication: { readonly isSeen: (id: string) => Effect.Effect<boolean, EDeduplication>; readonly markSeen: (id: string) => Effect.Effect<void, EDeduplication> } | undefined;
    readonly abuseProtection: { readonly allowedOrigins: '*' | ReadonlySet<string>; readonly allowedRate: '*' | number | undefined; readonly requireOriginHeader: boolean } | undefined;
}

// --- [SERVICES] ------------------------------------------------------------------------

class Receiver<S extends Schema.Top = Schema.Top, EResolve = never, RResolve = never, EDeduplication = never> {
    // --- [METRICS]

    static readonly #delivery = new Delivery('Webhook.verify', 'receive', { name: METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, description: 'Number of webhook deliveries received' }, { name: METRIC_MESSAGING_PROCESS_DURATION, description: 'Duration of webhook verification and decoding in seconds' });
    static readonly metrics = { consumedMessages: Receiver.#delivery.metrics.count, processDuration: Receiver.#delivery.metrics.duration };

    // --- [CONSTRUCTORS]

    static make<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, D extends DeduplicationOptions | undefined = undefined, A extends AbuseProtectionOptions | undefined = undefined>(
        options: ReceiverOptions<D, A> & {
            readonly endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload>;
            readonly secrets: Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>;
            readonly resolveSecrets?: undefined;
        },
    ): Effect.Effect<Receiver<Payload, never, never, DeduplicationError<D>>, ELoad | ([D | A] extends [undefined] ? never : Cause.IllegalArgumentError), RLoad | Digest.Digest | DeduplicationServices<D>>;
    static make<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, ESec, RSec, D extends DeduplicationOptions | undefined = undefined, A extends AbuseProtectionOptions | undefined = undefined>(
        options: ReceiverOptions<D, A> & { readonly endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload> } & DynamicSecrets<KeyInput, ESec, RSec>,
    ): Effect.Effect<Receiver<Payload, ESec | ELoad, RSec | RLoad, DeduplicationError<D>>, [D | A] extends [undefined] ? never : Cause.IllegalArgumentError, Digest.Digest | DeduplicationServices<D>>;
    static make<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, ESec = never, RSec = never>(
        options: ReceiverOptions & { readonly endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload> } & ({ readonly secrets: Array.NonEmptyReadonlyArray<KeyInput>; readonly resolveSecrets?: undefined } | DynamicSecrets<KeyInput, ESec, RSec>),
    ): Effect.Effect<Receiver<Payload, ESec | ELoad, RSec | RLoad, Persistence.PersistenceError>, ELoad | Cause.IllegalArgumentError, RLoad | Digest.Digest | Persistence.BackingPersistence | Scope.Scope> {
        return Effect.gen(function* () {
            const abuse = options.abuseProtection;
            const abuseProtection =
                abuse === undefined
                    ? undefined
                    : {
                          allowedOrigins: abuse.allowedOrigins === '*' ? abuse.allowedOrigins : new Set(yield* Effect.forEach(abuse.allowedOrigins, (origin) => Delivery.validateOriginDomain('abuseProtection.allowedOrigins', origin))),
                          allowedRate: abuse.allowedRate === undefined || abuse.allowedRate === '*' ? abuse.allowedRate : yield* Delivery.validatePositiveInteger('abuseProtection.allowedRate', abuse.allowedRate),
                          requireOriginHeader: abuse.requireOriginHeader ?? true,
                      };
            const { protocol } = options.endpoint;
            const load = (secret: KeyInput) => protocol.loadKey(secret);
            const resolveKeys: (headers: Headers.Headers) => Effect.Effect<Array.NonEmptyReadonlyArray<Key>, ESec | ELoad, RSec | RLoad> =
                options.secrets === undefined ? (headers) => Effect.flatMap(options.resolveSecrets(headers), Effect.forEach(load)) : Function.constant(Effect.succeed(yield* Effect.forEach(options.secrets, load)));
            const challenge = protocol.challengeResponse;
            const { deduplicate } = options;
            const ttl = yield* Delivery.validateNonNegativeDuration('deduplicate.ttl', deduplicate?.ttl, Duration.hours(24));
            const expires = Duration.isFinite(ttl) ? ttl : undefined;
            const store = deduplicate === undefined ? undefined : yield* (yield* Persistence.BackingPersistence).make(deduplicate.storeId);
            const deduplication = store === undefined ? undefined : { isSeen: (id: string) => Effect.map(store.get(id), Predicate.isNotUndefined), markSeen: (id: string) => store.set(id, { seen: true }, expires) };
            return new Receiver(options.endpoint, {
                verifySignature: (headers, input) => Effect.flatMap(resolveKeys(headers), (keys) => protocol.verifyMessage(keys, input)),
                respondChallenge: challenge === undefined ? undefined : (headers) => Effect.flatMap(resolveKeys(headers), (keys) => challenge.call(protocol, keys, headers)),
                digest: yield* Digest.Digest,
                requireContentType: options.requireContentType ?? true,
                deduplication,
                abuseProtection,
            });
        });
    }

    readonly endpoint: Endpoint<Endpoint['protocol'], S>;
    readonly #config: ReceiverConfig<EResolve, RResolve, EDeduplication>;

    private constructor(endpoint: Endpoint<Endpoint['protocol'], S>, config: ReceiverConfig<EResolve, RResolve, EDeduplication>) {
        this.endpoint = endpoint;
        this.#config = config;
    }

    // --- [ROUTING]

    static mount<
        KeyInput,
        Key,
        ELoad,
        RLoad,
        Payload extends Schema.Top,
        EH,
        RH,
        ESec = never,
        RSec = never,
        EDL = never,
        RDL = never,
        D extends DeduplicationOptions | undefined = undefined,
        A extends AbuseProtectionOptions | undefined = undefined,
        Q extends QueueOptions<Payload['Type'], EH, EDL, RDL> | undefined = undefined,
    >(
        endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload>,
        options: MountOptions<Payload, EH, RH, EDL, RDL, D, A, Q> & {
            readonly secrets: Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>> | Effect.Effect<Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>, ESec, RSec>;
            readonly resolveSecrets?: undefined;
        },
    ): Effect.Effect<MountRoute<Payload, EH, RH, never, never, D, Q>, ESec | ELoad | ([D | A | Q] extends [undefined] ? never : Cause.IllegalArgumentError), RSec | RLoad | Digest.Digest | DeduplicationServices<D> | QueueServices<Payload, RH, RDL, Q>>;
    static mount<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, EH, RH, ESec, RSec, EDL = never, RDL = never, D extends DeduplicationOptions | undefined = undefined, A extends AbuseProtectionOptions | undefined = undefined, Q extends QueueOptions<Payload['Type'], EH, EDL, RDL> | undefined = undefined>(
        endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload>,
        options: MountOptions<Payload, EH, RH, EDL, RDL, D, A, Q> & DynamicSecrets<KeyInput, ESec, RSec>,
    ): Effect.Effect<MountRoute<Payload, EH, RH, ESec | ELoad, RSec | RLoad, D, Q>, [D | A | Q] extends [undefined] ? never : Cause.IllegalArgumentError, Digest.Digest | DeduplicationServices<D> | QueueServices<Payload, RH, RDL, Q>>;
    static mount<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, EH, RH, ESec = never, RSec = never, EDL = never, RDL = never>(
        endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload>,
        options: MountOptions<Payload, EH, RH, EDL, RDL> & ({ readonly secrets: Array.NonEmptyReadonlyArray<KeyInput> | Effect.Effect<Array.NonEmptyReadonlyArray<KeyInput>, ESec, RSec>; readonly resolveSecrets?: undefined } | DynamicSecrets<KeyInput, ESec, RSec>),
    ): Effect.Effect<
        HttpRouter.Route<EH | ESec | ELoad | Persistence.PersistenceError | PersistedQueue.PersistedQueueError | ReceiveError, Exclude<RH | RSec | RLoad | Payload['EncodingServices'] | Payload['DecodingServices'], HttpRouter.Provided>>,
        ESec | ELoad | Cause.IllegalArgumentError,
        RSec | RLoad | Digest.Digest | Persistence.BackingPersistence | PersistedQueue.PersistedQueueFactory | Scope.Scope | Payload['EncodingServices'] | Payload['DecodingServices'] | RH | RDL
    > {
        return Effect.gen(function* () {
            const { path, handle, queue, uninterruptible, redactedParams, requireContentType, deduplicate, abuseProtection } = options;
            const receiver: Receiver<Payload, ESec | ELoad, RSec | RLoad, Persistence.PersistenceError> =
                options.secrets === undefined
                    ? yield* Receiver.make({ endpoint, resolveSecrets: options.resolveSecrets, requireContentType, deduplicate, abuseProtection })
                    : yield* Receiver.make({ endpoint, secrets: Effect.isEffect(options.secrets) ? yield* options.secrets : options.secrets, requireContentType, deduplicate, abuseProtection });
            if (queue === undefined) {
                return receiver.route(path, (delivery) => handle(delivery, 1), { uninterruptible, redactedParams });
            }
            return receiver.route(path, yield* receiver.queue(queue, handle), { uninterruptible, redactedParams });
        });
    }

    static router<const Mounts extends readonly unknown[]>(
        mounts: Mounts & { readonly [I in keyof Mounts]: Mounts[I] extends Effect.Effect<HttpRouter.Route<infer ERoute, infer RRoute>, infer EBuild, infer RBuild> ? Effect.Effect<HttpRouter.Route<ERoute, RRoute>, EBuild, RBuild> : never },
        options?: Parameters<typeof HttpRouter.addAll>[1],
    ): [Mounts[number]] extends [never]
        ? Layer.Layer<never, never, HttpRouter.HttpRouter>
        : Mounts[number] extends Effect.Effect<HttpRouter.Route<infer ERoute, infer RRoute>, infer EBuild, infer RBuild>
          ? Layer.Layer<never, EBuild, HttpRouter.HttpRouter | Exclude<RBuild, Scope.Scope> | HttpRouter.Request.From<'Requires', Exclude<RRoute, HttpRouter.Provided>> | HttpRouter.Request.From<'Error', ERoute>>
          : never;
    static router<ERoute, RRoute, EBuild, RBuild>(mounts: readonly Effect.Effect<HttpRouter.Route<ERoute, RRoute>, EBuild, RBuild>[], options?: Parameters<typeof HttpRouter.addAll>[1]) {
        return HttpRouter.addAll(Effect.all(mounts), options);
    }

    // --- [OPERATIONS]

    verify(headers: Headers.Headers, body: Uint8Array, request?: { readonly method?: string | undefined; readonly url?: string | undefined }) {
        return Effect.map(this.#verify(headers, body, request), ({ id, event }) => ({ id, event }));
    }

    receive<A, E, R>(accept: (delivery: VerifiedDelivery<S['Type']>) => Effect.Effect<A, E, R>): Effect.Effect<HttpServerResponse.HttpServerResponse, E | EDeduplication | EResolve | ReceiveError, R | RResolve | S['DecodingServices'] | HttpServerRequest.HttpServerRequest> {
        return Effect.gen({ self: this }, function* () {
            const incoming = yield* HttpServerRequest.HttpServerRequest;
            const { abuseProtection: policy, respondChallenge, requireContentType, deduplication } = this.#config;
            if (incoming.method !== 'POST' && !(policy !== undefined && incoming.method === 'OPTIONS')) {
                return HttpServerResponse.empty({ status: 405, headers: { allow: policy === undefined ? 'POST' : 'POST, OPTIONS' } });
            }
            const preflight = yield* this.#checkAbuse(incoming);
            if (Option.isSome(preflight)) {
                return preflight.value;
            }
            const challenge = respondChallenge !== undefined && Option.exists(Headers.get(incoming.headers, 'webhook-challenge'), String.isNonEmpty) ? yield* respondChallenge(incoming.headers) : Option.none<Headers.Headers>();
            if (Option.isSome(challenge)) {
                return HttpServerResponse.empty({ status: 204, headers: challenge.value });
            }
            const contentType = Headers.get(incoming.headers, 'content-type');
            if (requireContentType && !Option.exists(contentType, (value) => this.endpoint.matchesContentType(value))) {
                return yield* WebhookError.of({ _tag: 'UnsupportedMediaType', received: contentType, expected: this.endpoint.contentType }, 'content-type')();
            }
            const url = Option.getOrUndefined(HttpServerRequest.toURL(incoming.url === incoming.originalUrl ? incoming : incoming.modify({ url: incoming.originalUrl })))?.href ?? incoming.originalUrl;
            const delivery = yield* this.#verify(incoming.headers, new Uint8Array(yield* Effect.provideService(incoming.arrayBuffer, HttpServerRequest.MaxBodySize, this.endpoint.maxBodySize)), { method: incoming.method, url });
            const finish = (response: HttpServerResponse.HttpServerResponse) => (delivery.queryAuth && response.status >= 200 && response.status < 300 ? HttpServerResponse.setHeader(response, 'cache-control', 'private') : response);
            const handshake = this.endpoint.handshakeOf(delivery.event);
            if (Option.isSome(handshake)) {
                return finish(handshake.value);
            }
            if (deduplication !== undefined && (yield* deduplication.isSeen(delivery.id))) {
                return finish(HttpServerResponse.empty());
            }
            const result = yield* accept({ id: delivery.id, event: delivery.event });
            if (deduplication !== undefined) {
                yield* deduplication.markSeen(delivery.id);
            }
            return finish(HttpServerResponse.isHttpServerResponse(result) ? result : HttpServerResponse.empty());
        });
    }

    queue<E, R, EDL = never, RDL = never>(options: QueueOptions<S['Type'], E, EDL, RDL>, handle: (delivery: VerifiedDelivery<S['Type']>, attempts: number) => Effect.Effect<unknown, E, R>) {
        return Effect.map(
            Receiver.#delivery.startWorkers(this.endpoint.payload, (event, id) => ({ id, event }), handle, options),
            (persisted) =>
                ({ id, event }: VerifiedDelivery<S['Type']>, offer?: Omit<NonNullable<Parameters<PersistedQueue.PersistedQueue<never>['offer']>[1]>, 'id'>) =>
                    persisted.offer(event, { ...offer, id }),
        );
    }

    route<A, E, R>(path: HttpRouter.PathInput, accept: (delivery: VerifiedDelivery<S['Type']>) => Effect.Effect<A, E, R>, options?: RouteOptions) {
        return HttpRouter.route(this.#config.abuseProtection === undefined ? 'POST' : '*', path, this.receive(accept), options);
    }

    toWebHandler<A, E, R>(accept: (delivery: VerifiedDelivery<S['Type']>) => Effect.Effect<A, E, R>, options?: { readonly middleware?: HttpMiddleware.HttpMiddleware | undefined }) {
        const effect = this.receive(accept);
        type Provided = Exclude<R | RResolve | S['DecodingServices'], HttpServerRequest.HttpServerRequest | Scope.Scope>;
        return Effect.map(Effect.context<Provided>(), (context) => HttpEffect.toWebHandlerWith<Provided, Effect.Services<typeof effect>, never>(context)(effect, options?.middleware));
    }

    #checkAbuse(incoming: HttpServerRequest.HttpServerRequest): Effect.Effect<Option.Option<HttpServerResponse.HttpServerResponse>, WebhookError> {
        const policy = this.#config.abuseProtection;
        if (policy === undefined) {
            return Effect.succeedNone;
        }
        const rawOrigin = Headers.get(incoming.headers, 'webhook-request-origin');
        const parsedOrigin = Option.flatMap(rawOrigin, Delivery.parseOriginDomain);
        const { allowedOrigins } = policy;
        const allowedOrigin = allowedOrigins === '*' ? Option.as(parsedOrigin, '*') : Option.filter(parsedOrigin, (origin) => allowedOrigins.has(origin));
        return Option.match(allowedOrigin, {
            onNone: () => (incoming.method === 'OPTIONS' || policy.requireOriginHeader || Option.isSome(rawOrigin) ? WebhookError.of({ _tag: 'DisallowedOrigin', origin: rawOrigin }, 'webhook-request-origin')() : Effect.succeedNone),
            onSome: (origin) => {
                if (incoming.method !== 'OPTIONS') {
                    return Effect.succeedNone;
                }
                const limit = policy.allowedRate;
                const allowedRate = limit === '*' ? '*' : `${Headers.get(incoming.headers, 'webhook-request-rate').pipe(Option.flatMap(Delivery.parsePositiveInteger), Option.match({ onNone: () => limit ?? '*', onSome: (rate) => Math.min(rate, limit ?? Number.POSITIVE_INFINITY) }))}`;
                return Effect.succeedSome(HttpServerResponse.empty({ status: 200, headers: { allow: 'POST, OPTIONS', 'webhook-allowed-origin': origin, 'webhook-allowed-rate': allowedRate } }));
            },
        });
    }

    #verify(headers: Headers.Headers, body: Uint8Array, request?: { readonly method?: string | undefined; readonly url?: string | undefined }) {
        return Receiver.#delivery.measure(
            Effect.gen({ self: this }, function* () {
                const now = yield* DateTime.now;
                const verified = yield* this.#config.verifySignature(headers, {
                    method: request?.method ?? 'POST',
                    url: request?.url ?? Delivery.defaultUrl,
                    headers,
                    body,
                    now,
                    tolerance: this.endpoint.tolerance,
                });
                const event = yield* this.endpoint.decode(body);
                const stale = this.endpoint.timestampOf(event).pipe(Option.map(DateTime.distance(now)), Option.map(Duration.abs), Option.filter(Duration.isGreaterThan(this.endpoint.tolerance)));
                if (Option.isSome(stale)) {
                    return yield* WebhookError.of({ _tag: 'Stale', skew: stale.value }, this.endpoint.protocol.signatureHeader)();
                }
                const id = Option.getOrUndefined(verified.id) ?? Option.getOrUndefined(this.endpoint.deliveryIdOf(event)) ?? (yield* this.#config.digest.digestHex(Digest.sha256, body));
                return { id, event, queryAuth: verified.queryAuth === true };
            }),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Receiver };
