import { METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, METRIC_MESSAGING_PROCESS_DURATION } from '@opentelemetry/semantic-conventions/incubating';
import { Array, type Cause, Data, DateTime, Duration, Effect, Function, type Layer, Number, Option, Order, Predicate, Schema, type Scope, String, TxHashSet, type Types } from 'effect';
import { type CryptoError, Digest } from 'effect/crypto';
import { Headers, HttpEffect, type HttpMiddleware, HttpRouter, type HttpServerError, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { type PersistedQueue, Persistence } from 'effect/persistence';
import { Delivery } from '#/delivery';
import type { Endpoint } from '#/endpoint';
import { WebhookError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type DeduplicationError<D> = [D] extends [undefined] ? never : Persistence.PersistenceError;
type DeduplicationServices<D> = [D] extends [undefined] ? never : Persistence.BackingPersistence | Scope.Scope;
type QueueServices<Payload extends Schema.Top, RH, RDL, Q> = [Q] extends [undefined] ? never : PersistedQueue.PersistedQueueFactory | Scope.Scope | Payload['EncodingServices'] | Payload['DecodingServices'] | RH | RDL;
type MountRoute<Payload extends Schema.Top, EH, RH, EResolve, RResolve, D, Q> = HttpRouter.Route<
    ([Q] extends [undefined] ? EH : PersistedQueue.PersistedQueueError) | EResolve | DeduplicationError<D> | CryptoError.CryptoError | HttpServerError.HttpServerError | Schema.SchemaError | WebhookError,
    Exclude<([Q] extends [undefined] ? RH : Payload['EncodingServices']) | RResolve | Payload['DecodingServices'], HttpRouter.Provided>
>;
type VerifyingProtocol<KeyInput, Key, ELoad, RLoad> = Endpoint['protocol'] & {
    loadKey(input: KeyInput): Effect.Effect<Key, ELoad, RLoad>;
    verifyMessage(keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Key>>, input: Parameters<Endpoint['protocol']['verifyMessage']>[1]): ReturnType<Endpoint['protocol']['verifyMessage']>;
    readonly challengeResponse?: ((keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Key>>, headers: Headers.Headers) => Effect.Effect<Option.Option<Headers.Headers>, CryptoError.CryptoError>) | undefined;
};
type QueueOptions<A, E, EDL, RDL> = Omit<Parameters<typeof PersistedQueue.make>[0], 'schema'> & {
    readonly concurrency?: number | undefined;
    readonly onDeadLetter?: ((delivery: VerifiedDelivery<A>, cause: Cause.Cause<Types.NoInfer<E>>, attempts: number) => Effect.Effect<unknown, EDL, RDL>) | undefined;
};
type MountOptions<Payload extends Schema.Top, EH, RH, EDL, RDL, D extends DeduplicationOptions | undefined, A extends AbuseProtectionOptions | undefined, Q extends QueueOptions<Payload['Type'], EH, EDL, RDL> | undefined> = ReceiverOptions<D, A> &
    NonNullable<Parameters<Receiver['route']>[2]> & {
        readonly path: HttpRouter.PathInput;
        readonly handle: (delivery: VerifiedDelivery<Payload['Type']>, attempts: number) => Effect.Effect<unknown, EH, RH>;
        readonly queue?: Q;
    };
type DeduplicationOptions = Parameters<typeof Deduplication.make>[0];
type Secrets<KeyInput, ESec, RSec> =
    | { readonly secrets: Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>> | Effect.Effect<Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>, ESec, RSec>; readonly resolveSecrets?: undefined }
    | { readonly secrets?: undefined; readonly resolveSecrets: (headers: Headers.Headers) => Effect.Effect<Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>, ESec, RSec> };
interface VerifiedDelivery<A> {
    readonly id: string;
    readonly event: A;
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
interface ReceiverConfig<EResolve, RResolve, EDeduplication> {
    readonly verifySignature: (input: Parameters<Endpoint['protocol']['verifyMessage']>[1]) => Effect.Effect<Effect.Success<ReturnType<Endpoint['protocol']['verifyMessage']>>, EResolve | CryptoError.CryptoError | WebhookError, RResolve>;
    readonly respondChallenge: (headers: Headers.Headers) => Effect.Effect<Option.Option<Headers.Headers>, EResolve | CryptoError.CryptoError, RResolve>;
    readonly digest: Digest.Digest['Service'];
    readonly requireContentType: boolean;
    readonly runOnce: <A, E, R>(id: string, work: Effect.Effect<A, E, R>) => Effect.Effect<Option.Option<A>, E | EDeduplication, R>;
    readonly abuseProtection: { readonly allowedOrigins: '*' | ReadonlySet<string>; readonly allowedRate: '*' | number | undefined; readonly requireOriginHeader: boolean } | undefined;
}

// --- [SERVICES] ------------------------------------------------------------------------

class Deduplication extends Data.Class<{ readonly store: Persistence.BackingPersistenceStore; readonly inFlight: TxHashSet.TxHashSet<string>; readonly expires: Duration.Duration | undefined }> {
    static readonly make = Effect.fnUntraced(function* ({ storeId, ttl }: { readonly storeId: string; readonly ttl?: Duration.Input | undefined }) {
        return new Deduplication({
            expires: (yield* Delivery.validateNonNegativeDuration('deduplicate.ttl', ttl, Duration.hours(24))).pipe(Option.liftPredicate(Duration.isFinite), Option.getOrUndefined),
            store: yield* (yield* Persistence.BackingPersistence).make(storeId),
            inFlight: yield* TxHashSet.empty<string>(),
        });
    });

    runOnce<A, E, R>(id: string, work: Effect.Effect<A, E, R>): Effect.Effect<Option.Option<A>, E | Persistence.PersistenceError, R> {
        return Effect.acquireRelease(
            this.inFlight.pipe(
                TxHashSet.has(id),
                Effect.flatMap((active) => this.inFlight.pipe(TxHashSet.add(id), Effect.when(Effect.succeed(!active)))),
                Effect.map(Option.isSome),
                Effect.tx,
            ),
            (claimed) => this.inFlight.pipe(TxHashSet.remove(id), Effect.when(Effect.succeed(claimed))),
        ).pipe(
            Effect.flatMap((claimed) =>
                work.pipe(
                    Effect.tap(() => this.store.set(id, { seen: true }, this.expires)),
                    Effect.when(this.store.get(id).pipe(Effect.map(Predicate.isUndefined))),
                    Effect.when(Effect.succeed(claimed)),
                ),
            ),
            Effect.map(Option.flatten),
            Effect.scoped,
        );
    }
}

class Receiver<S extends Schema.Top = Schema.Top, EResolve = never, RResolve = never, EDeduplication = never> {
    // --- [METRICS]

    static readonly delivery = Delivery.make({
        operation: 'receive',
        span: 'Webhook.verify',
        count: { name: METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, description: 'Number of webhook deliveries received' },
        duration: { name: METRIC_MESSAGING_PROCESS_DURATION, description: 'Duration of webhook verification and decoding in seconds' },
    });

    // --- [CONSTRUCTORS]

    static make<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, ESec = never, RSec = never, D extends DeduplicationOptions | undefined = undefined, A extends AbuseProtectionOptions | undefined = undefined>(
        options: ReceiverOptions<D, A> & {
            readonly endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload>;
            readonly secrets: Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>> | Effect.Effect<Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>, ESec, RSec>;
            readonly resolveSecrets?: undefined;
        },
    ): Effect.Effect<Receiver<Payload, never, never, DeduplicationError<D>>, Types.NoInfer<ESec> | ELoad | ([D | A] extends [undefined] ? never : Cause.IllegalArgumentError), Types.NoInfer<RSec> | RLoad | Digest.Digest | DeduplicationServices<D>>;
    static make<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, ESec, RSec, D extends DeduplicationOptions | undefined = undefined, A extends AbuseProtectionOptions | undefined = undefined>(
        options: ReceiverOptions<D, A> & { readonly endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload>; readonly secrets?: undefined; readonly resolveSecrets: (headers: Headers.Headers) => Effect.Effect<Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>, ESec, RSec> },
    ): Effect.Effect<Receiver<Payload, ESec | ELoad, RSec | RLoad, DeduplicationError<D>>, [D | A] extends [undefined] ? never : Cause.IllegalArgumentError, Digest.Digest | DeduplicationServices<D>>;
    static make<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, ESec, RSec>(
        options: ReceiverOptions & { readonly endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload> } & Secrets<KeyInput, ESec, RSec>,
    ): Effect.Effect<Receiver<Payload, ESec | ELoad, RSec | RLoad, Persistence.PersistenceError>, ESec | ELoad | Cause.IllegalArgumentError, RSec | RLoad | Digest.Digest | Persistence.BackingPersistence | Scope.Scope>;
    static make<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, ESec, RSec>({ endpoint, deduplicate, abuseProtection, requireContentType = true, ...options }: ReceiverOptions & { readonly endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload> } & Secrets<KeyInput, ESec, RSec>) {
        return Effect.gen(function* () {
            const checkedAbuseProtection = yield* Option.fromUndefinedOr(abuseProtection).pipe(
                Option.map(
                    Effect.fnUntraced(function* ({ allowedOrigins, allowedRate, requireOriginHeader = true }: AbuseProtectionOptions) {
                        return {
                            allowedOrigins: allowedOrigins === '*' ? allowedOrigins : new Set(yield* Effect.forEach(allowedOrigins, (origin) => Delivery.validateOriginDomain('abuseProtection.allowedOrigins', origin))),
                            allowedRate: Predicate.isNumber(allowedRate) ? yield* Delivery.validatePositiveInteger('abuseProtection.allowedRate', allowedRate) : allowedRate,
                            requireOriginHeader,
                        };
                    }),
                ),
                Effect.transposeOption,
            );
            const { protocol } = endpoint;
            const load = (secret: KeyInput) => protocol.loadKey(secret);
            const resolveKeys: (headers: Headers.Headers) => Effect.Effect<Array.NonEmptyReadonlyArray<Key>, ESec | ELoad, RSec | RLoad> =
                options.secrets === undefined ? (headers) => Effect.flatMap(options.resolveSecrets(headers), Effect.forEach(load)) : Function.constant(Effect.succeed(yield* Effect.forEach(Effect.isEffect(options.secrets) ? yield* options.secrets : options.secrets, load)));
            const deduplication = yield* Option.fromUndefinedOr(deduplicate).pipe(Option.map(Deduplication.make), Effect.transposeOption);
            return new Receiver<Payload, ESec | ELoad, RSec | RLoad, Persistence.PersistenceError>(endpoint, {
                verifySignature: (input) => Effect.flatMap(resolveKeys(input.headers), (keys) => protocol.verifyMessage(keys, input)),
                respondChallenge: (headers) => Option.fromUndefinedOr(protocol.challengeResponse).pipe(Option.match({ onNone: () => Effect.succeedNone, onSome: (challenge) => Effect.flatMap(resolveKeys(headers), (keys) => challenge(keys, headers)) })),
                digest: yield* Digest.Digest,
                requireContentType,
                runOnce: (id, work) => Option.match(deduplication, { onNone: () => Effect.asSome(work), onSome: (store) => store.runOnce(id, work) }),
                abuseProtection: Option.getOrUndefined(checkedAbuseProtection),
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
        options: MountOptions<Payload, EH, RH, EDL, RDL, D, A, Q> & { readonly secrets?: undefined; readonly resolveSecrets: (headers: Headers.Headers) => Effect.Effect<Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>, ESec, RSec> },
    ): Effect.Effect<MountRoute<Payload, EH, RH, ESec | ELoad, RSec | RLoad, D, Q>, [D | A | Q] extends [undefined] ? never : Cause.IllegalArgumentError, Digest.Digest | DeduplicationServices<D> | QueueServices<Payload, RH, RDL, Q>>;
    static mount<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, EH, RH, ESec = never, RSec = never, EDL = never, RDL = never>(
        endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload>,
        { path, handle, queue, uninterruptible, redactedParams, ...options }: MountOptions<Payload, EH, RH, EDL, RDL, DeduplicationOptions | undefined, AbuseProtectionOptions | undefined, QueueOptions<Payload['Type'], EH, EDL, RDL> | undefined> & Secrets<KeyInput, ESec, RSec>,
    ) {
        return Effect.gen(function* () {
            const receiver = yield* Receiver.make({ ...options, endpoint });
            const handler: (delivery: VerifiedDelivery<Payload['Type']>) => Effect.Effect<unknown, EH | PersistedQueue.PersistedQueueError | Schema.SchemaError, RH | Payload['DecodingServices'] | Payload['EncodingServices']> =
                queue === undefined ? (delivery) => handle(delivery, 1) : yield* receiver.queue(queue, handle);
            return receiver.route(path, handler, { uninterruptible, redactedParams });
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
        return Receiver.delivery.measure(
            Effect.gen({ self: this }, function* () {
                const now = yield* DateTime.now;
                const verified = yield* this.#config.verifySignature({ method: request?.method ?? 'POST', url: request?.url ?? Delivery.defaultUrl, headers, body, now, tolerance: this.endpoint.tolerance });
                const event = yield* this.endpoint.decode(body);
                yield* this.endpoint.timestampOf(event).pipe(Delivery.rejectStale(now, this.endpoint.tolerance, this.endpoint.protocol.signatureHeader));
                const id = yield* Option.orElse(verified.id, () => this.endpoint.deliveryIdOf(event)).pipe(Option.match({ onNone: () => this.#config.digest.digestHex(Digest.sha256, body), onSome: Effect.succeed }));
                return { id, event, queryAuth: verified.queryAuth === true };
            }),
        );
    }

    receive<A, E, R>(
        accept: (delivery: VerifiedDelivery<S['Type']>) => Effect.Effect<A, E, R>,
    ): Effect.Effect<HttpServerResponse.HttpServerResponse, E | EDeduplication | EResolve | CryptoError.CryptoError | HttpServerError.HttpServerError | Schema.SchemaError | WebhookError, R | RResolve | S['DecodingServices'] | HttpServerRequest.HttpServerRequest> {
        return Effect.gen({ self: this }, function* () {
            const incoming = yield* HttpServerRequest.HttpServerRequest;
            const { abuseProtection, respondChallenge, requireContentType, runOnce } = this.#config;
            const preflight = abuseProtection !== undefined && incoming.method === 'OPTIONS';
            const origin = Headers.get(incoming.headers, 'webhook-request-origin');
            const allowedOrigin = Option.flatMap(origin, Delivery.parseOriginDomain).pipe(
                Option.filter((domain) => abuseProtection?.allowedOrigins === '*' || abuseProtection?.allowedOrigins.has(domain) === true),
                Option.map((domain) => (abuseProtection?.allowedOrigins === '*' ? '*' : domain)),
            );
            const contentType = Headers.get(incoming.headers, 'content-type');
            yield* HttpServerResponse.empty({ status: 405, headers: { allow: abuseProtection === undefined ? 'POST' : 'POST, OPTIONS' } }).pipe(Effect.fail, Effect.when(Effect.succeed(incoming.method !== 'POST' && !preflight)));
            yield* Effect.when(WebhookError.of({ _tag: 'DisallowedOrigin', origin }, 'webhook-request-origin')(), Effect.succeed(abuseProtection !== undefined && Option.isNone(allowedOrigin) && (preflight || abuseProtection.requireOriginHeader || Option.isSome(origin))));
            yield* allowedOrigin.pipe(
                Option.filter(() => preflight),
                Option.map((allowed) =>
                    Effect.fail(
                        HttpServerResponse.empty({
                            status: 200,
                            headers: {
                                allow: 'POST, OPTIONS',
                                'webhook-allowed-origin': allowed,
                                'webhook-allowed-rate': Function.pipe(
                                    Array.getSomes([
                                        Headers.get(incoming.headers, 'webhook-request-rate').pipe(
                                            Option.flatMap(Delivery.parsePositiveInteger),
                                            Option.filter(() => abuseProtection?.allowedRate !== '*'),
                                        ),
                                        Option.liftPredicate(abuseProtection?.allowedRate, Predicate.isNumber),
                                    ]),
                                    Array.match({ onEmpty: () => '*', onNonEmpty: (rates) => `${Array.min(rates, Order.Number)}` }),
                                ),
                            },
                        }),
                    ),
                ),
                Effect.transposeOption,
            );
            yield* Effect.suspend(() => respondChallenge(incoming.headers)).pipe(
                Effect.flatMap((challenged) =>
                    challenged.pipe(
                        Option.map((headers) => Effect.fail(HttpServerResponse.empty({ status: 204, headers }))),
                        Effect.transposeOption,
                    ),
                ),
                Effect.when(Headers.get(incoming.headers, 'webhook-challenge').pipe(Option.exists(String.isNonEmpty), Effect.succeed)),
            );
            yield* Effect.when(WebhookError.of({ _tag: 'UnsupportedMediaType', received: contentType, expected: this.endpoint.contentType }, 'content-type')(), Effect.succeed(requireContentType && !Option.exists(contentType, (value) => this.endpoint.matchesContentType(value))));
            const delivery = yield* this.verify(incoming.headers, new Uint8Array(yield* Effect.provideService(incoming.arrayBuffer, HttpServerRequest.MaxBodySize, this.endpoint.maxBodySize)), {
                method: incoming.method,
                url: Option.getOrUndefined(HttpServerRequest.toURL(incoming.modify({ url: incoming.originalUrl })))?.href ?? incoming.originalUrl,
            });
            const response = yield* Option.match(this.endpoint.handshakeOf(delivery.event), {
                onSome: Effect.succeed,
                onNone: () => runOnce(delivery.id, Effect.map(accept({ id: delivery.id, event: delivery.event }), Option.liftPredicate(HttpServerResponse.isHttpServerResponse))).pipe(Effect.map(Function.flow(Option.flatten, Option.getOrElse(HttpServerResponse.empty)))),
            });
            return delivery.queryAuth && Number.between({ minimum: 200, maximum: 299 })(response.status) ? HttpServerResponse.setHeader(response, 'cache-control', 'private') : response;
        }).pipe(Effect.catchIf(HttpServerResponse.isHttpServerResponse, Effect.succeed));
    }

    queue<E, R, EDL = never, RDL = never>(options: QueueOptions<S['Type'], E, EDL, RDL>, handle: (delivery: VerifiedDelivery<S['Type']>, attempts: number) => Effect.Effect<unknown, E, R>) {
        return Effect.map(
            Receiver.delivery.startWorkers({ ...options, fields: { event: Schema.revealCodec<S['Type'], S['Encoded'], S['DecodingServices'], S['EncodingServices']>(this.endpoint.payload) }, handle }),
            (persisted) =>
                ({ id, event }: VerifiedDelivery<S['Type']>, offer?: Omit<NonNullable<Parameters<PersistedQueue.PersistedQueue<never>['offer']>[1]>, 'id'>) =>
                    persisted.offer({ event }, { ...offer, id }),
        );
    }

    route<A, E, R>(path: HttpRouter.PathInput, accept: (delivery: VerifiedDelivery<S['Type']>) => Effect.Effect<A, E, R>, options?: Parameters<typeof HttpRouter.route>[3]) {
        return HttpRouter.route(this.#config.abuseProtection === undefined ? 'POST' : '*', path, this.receive(accept), options);
    }

    toWebHandler<A, E, R>(accept: (delivery: VerifiedDelivery<S['Type']>) => Effect.Effect<A, E, R>, options?: { readonly middleware?: HttpMiddleware.HttpMiddleware | undefined }) {
        type Provided = Exclude<R | RResolve | S['DecodingServices'], HttpServerRequest.HttpServerRequest | Scope.Scope>;
        return Effect.map(Effect.context<Provided>(), (context) => HttpEffect.toWebHandlerWith<Provided, R | RResolve | S['DecodingServices'] | HttpServerRequest.HttpServerRequest, never>(context)(this.receive(accept), options?.middleware));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Receiver };
