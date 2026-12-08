import { METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, METRIC_MESSAGING_PROCESS_DURATION } from '@opentelemetry/semantic-conventions/incubating';
import { HttpBinding } from '@rasm/cloudevents/http';
import { Egress } from '@rasm/http/policy/egress';
import { Array, type Cause, DateTime, Effect, Function, type Layer, Number, Option, Order, Predicate, Result, Schema, type Scope, String, type Types } from 'effect';
import { type CryptoError, Digest } from 'effect/crypto';
import { Headers, HttpEffect, type HttpMiddleware, HttpRouter, type HttpServerError, HttpServerRequest, HttpServerResponse, Url } from 'effect/http';
import { Delivery } from '#/delivery';
import type { Endpoint } from '#/endpoint';
import { WebhookError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type MountRoute<Payload extends Schema.Top, EH, RH, EResolve, RResolve> = HttpRouter.Route<EH | EResolve | CryptoError.CryptoError | HttpServerError.HttpServerError | Schema.SchemaError | WebhookError, Exclude<RH | RResolve | Payload['DecodingServices'], HttpRouter.Provided>>;
type VerifyingProtocol<KeyInput, Key, ELoad, RLoad> = Endpoint['protocol'] & {
    loadKey(input: KeyInput): Effect.Effect<Key, ELoad, RLoad>;
    verifyMessage(keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Key>>, input: Parameters<Endpoint['protocol']['verifyMessage']>[1]): ReturnType<Endpoint['protocol']['verifyMessage']>;
    readonly challengeResponse?: ((keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Key>>, headers: Headers.Headers) => Effect.Effect<Option.Option<Headers.Headers>, CryptoError.CryptoError>) | undefined;
};
type MountOptions<Payload extends Schema.Top, EH, RH, A extends AbuseProtectionOptions | undefined> = ReceiverOptions<A> &
    NonNullable<Parameters<Receiver['route']>[2]> & {
        readonly path: HttpRouter.PathInput;
        readonly handle: (delivery: VerifiedDelivery<Payload['Type']>) => Effect.Effect<unknown, EH, RH>;
    };
type Secrets<KeyInput, ESec, RSec> =
    | { readonly secrets: Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>> | Effect.Effect<Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>, ESec, RSec>; readonly resolveSecrets?: undefined }
    | { readonly secrets?: undefined; readonly resolveSecrets: (headers: Headers.Headers) => Effect.Effect<Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>, ESec, RSec> };
interface VerifiedDelivery<A> {
    readonly id: string;
    readonly event: A;
}
type AbuseProtectionOptions = (typeof AbuseProtection)['Encoded'];
interface ReceiverOptions<A extends AbuseProtectionOptions | undefined = AbuseProtectionOptions | undefined> {
    readonly requireContentType?: boolean | undefined;
    readonly abuseProtection?: A;
}
interface ReceiverConfig<EResolve, RResolve> {
    readonly verifySignature: (input: Parameters<Endpoint['protocol']['verifyMessage']>[1]) => Effect.Effect<Effect.Success<ReturnType<Endpoint['protocol']['verifyMessage']>>, EResolve | CryptoError.CryptoError | WebhookError, RResolve>;
    readonly respondChallenge: (headers: Headers.Headers) => Effect.Effect<Option.Option<Headers.Headers>, EResolve | CryptoError.CryptoError, RResolve>;
    readonly digest: Digest.Digest['Service'];
    readonly requireContentType: boolean;
    readonly abuseProtection: (typeof AbuseProtection)['Type'] | undefined;
}

// --- [MODELS] --------------------------------------------------------------------------

const AbuseProtection = Schema.Struct({
    allowedOrigins: Schema.Union([Schema.Literal('*'), Schema.NonEmptyArray(Delivery.Origin)]),
    allowedRate: HttpBinding.AllowedRate.pipe(Schema.toType, Schema.optional),
    requireOriginHeader: Schema.Boolean.pipe(Schema.withDecodingDefault(Effect.succeed(true))),
    callbacks: Egress.pipe(Schema.toType, Schema.optional),
});

// --- [SERVICES] ------------------------------------------------------------------------

class Receiver<S extends Schema.Top = Schema.Top, EResolve = never, RResolve = never> {
    // --- [METRICS]

    static readonly delivery = Delivery.make({
        operation: 'receive',
        span: 'Webhook.verify',
        count: { name: METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, description: 'Number of webhook deliveries received' },
        duration: { name: METRIC_MESSAGING_PROCESS_DURATION, description: 'Duration of webhook verification and decoding in seconds' },
    });

    // --- [CONSTRUCTORS]

    static make<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, ESec = never, RSec = never, A extends AbuseProtectionOptions | undefined = undefined>(
        options: ReceiverOptions<A> & {
            readonly endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload>;
            readonly secrets: Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>> | Effect.Effect<Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>, ESec, RSec>;
            readonly resolveSecrets?: undefined;
        },
    ): Effect.Effect<Receiver<Payload>, Types.NoInfer<ESec> | ELoad | ([A] extends [undefined] ? never : Cause.IllegalArgumentError), Types.NoInfer<RSec> | RLoad | Digest.Digest>;
    static make<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, ESec, RSec, A extends AbuseProtectionOptions | undefined = undefined>(
        options: ReceiverOptions<A> & { readonly endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload>; readonly secrets?: undefined; readonly resolveSecrets: (headers: Headers.Headers) => Effect.Effect<Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>, ESec, RSec> },
    ): Effect.Effect<Receiver<Payload, ESec | ELoad, RSec | RLoad>, [A] extends [undefined] ? never : Cause.IllegalArgumentError, Digest.Digest>;
    static make<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, ESec, RSec>(
        options: ReceiverOptions & { readonly endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload> } & Secrets<KeyInput, ESec, RSec>,
    ): Effect.Effect<Receiver<Payload, ESec | ELoad, RSec | RLoad>, ESec | ELoad | Cause.IllegalArgumentError, RSec | RLoad | Digest.Digest>;
    static make<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, ESec, RSec>({ endpoint, abuseProtection, requireContentType = true, ...options }: ReceiverOptions & { readonly endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload> } & Secrets<KeyInput, ESec, RSec>) {
        return Effect.gen(function* () {
            const checkedAbuseProtection = yield* Option.fromUndefinedOr(abuseProtection).pipe(Option.map(Delivery.decodeOptions(AbuseProtection)), Effect.transposeOption);
            const { protocol } = endpoint;
            const load = (secret: KeyInput) => protocol.loadKey(secret);
            const resolveKeys: (headers: Headers.Headers) => Effect.Effect<Array.NonEmptyReadonlyArray<Key>, ESec | ELoad, RSec | RLoad> =
                options.secrets === undefined ? (headers) => Effect.flatMap(options.resolveSecrets(headers), Effect.forEach(load)) : Function.constant(Effect.succeed(yield* Effect.forEach(Effect.isEffect(options.secrets) ? yield* options.secrets : options.secrets, load)));
            return new Receiver<Payload, ESec | ELoad, RSec | RLoad>(endpoint, {
                verifySignature: (input) => Effect.flatMap(resolveKeys(input.headers), (keys) => protocol.verifyMessage(keys, input)),
                respondChallenge: (headers) => Option.fromUndefinedOr(protocol.challengeResponse).pipe(Option.match({ onNone: () => Effect.succeedNone, onSome: (challenge) => Effect.flatMap(resolveKeys(headers), (keys) => challenge(keys, headers)) })),
                digest: yield* Digest.Digest,
                requireContentType,
                abuseProtection: Option.getOrUndefined(checkedAbuseProtection),
            });
        });
    }

    readonly endpoint: Endpoint<Endpoint['protocol'], S>;
    readonly #config: ReceiverConfig<EResolve, RResolve>;

    private constructor(endpoint: Endpoint<Endpoint['protocol'], S>, config: ReceiverConfig<EResolve, RResolve>) {
        this.endpoint = endpoint;
        this.#config = config;
    }

    // --- [ROUTING]

    static mount<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, EH, RH, ESec = never, RSec = never, A extends AbuseProtectionOptions | undefined = undefined>(
        endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload>,
        options: MountOptions<Payload, EH, RH, A> & {
            readonly secrets: Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>> | Effect.Effect<Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>, ESec, RSec>;
            readonly resolveSecrets?: undefined;
        },
    ): Effect.Effect<MountRoute<Payload, EH, RH, never, never>, ESec | ELoad | ([A] extends [undefined] ? never : Cause.IllegalArgumentError), RSec | RLoad | Digest.Digest>;
    static mount<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, EH, RH, ESec, RSec, A extends AbuseProtectionOptions | undefined = undefined>(
        endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload>,
        options: MountOptions<Payload, EH, RH, A> & { readonly secrets?: undefined; readonly resolveSecrets: (headers: Headers.Headers) => Effect.Effect<Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>, ESec, RSec> },
    ): Effect.Effect<MountRoute<Payload, EH, RH, ESec | ELoad, RSec | RLoad>, [A] extends [undefined] ? never : Cause.IllegalArgumentError, Digest.Digest>;
    static mount<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, EH, RH, ESec = never, RSec = never>(
        endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload>,
        { path, handle, uninterruptible, redactedParams, ...options }: MountOptions<Payload, EH, RH, AbuseProtectionOptions | undefined> & Secrets<KeyInput, ESec, RSec>,
    ) {
        return Effect.map(Receiver.make({ ...options, endpoint }), (receiver) => receiver.route(path, handle, { uninterruptible, redactedParams }));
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
    ): Effect.Effect<HttpServerResponse.HttpServerResponse, E | EResolve | CryptoError.CryptoError | HttpServerError.HttpServerError | Schema.SchemaError | WebhookError, R | RResolve | S['DecodingServices'] | HttpServerRequest.HttpServerRequest> {
        return Effect.gen({ self: this }, function* () {
            const incoming = yield* HttpServerRequest.HttpServerRequest;
            const { abuseProtection, respondChallenge, requireContentType } = this.#config;
            const preflight = abuseProtection !== undefined && incoming.method === 'OPTIONS';
            const origin = Headers.get(incoming.headers, 'webhook-request-origin');
            const allowedOrigin = Option.flatMap(origin, Schema.decodeOption(Delivery.Origin)).pipe(
                Option.filter((domain) => abuseProtection?.allowedOrigins === '*' || abuseProtection?.allowedOrigins.includes(domain) === true),
                Option.map((domain) => (abuseProtection?.allowedOrigins === '*' ? '*' : domain)),
            );
            const contentType = Headers.get(incoming.headers, 'content-type');
            yield* HttpServerResponse.empty({ status: 405, headers: { allow: abuseProtection === undefined ? 'POST' : 'POST, OPTIONS' } }).pipe(Effect.fail, Effect.when(Effect.succeed(incoming.method !== 'POST' && !preflight)));
            yield* Effect.when(WebhookError.of({ _tag: 'DisallowedOrigin', origin }, 'webhook-request-origin')(), Effect.succeed(abuseProtection !== undefined && Option.isNone(allowedOrigin) && (preflight || abuseProtection.requireOriginHeader || Option.isSome(origin))));
            yield* Headers.get(incoming.headers, 'webhook-request-callback').pipe(
                Option.filter((callback) => preflight && !Option.exists(Option.fromUndefinedOr(abuseProtection.callbacks), (policy) => Result.isSuccess(Url.fromString(callback).pipe(Result.flatMap((url) => policy.check(url)))))),
                Option.map((callback) => WebhookError.of({ _tag: 'DisallowedCallback', callback }, 'webhook-request-callback')()),
                Effect.transposeOption,
            );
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
                                            Option.flatMap(Schema.decodeOption(HttpBinding.RequestRate)),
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
                onNone: () => Effect.map(accept({ id: delivery.id, event: delivery.event }), (accepted) => (HttpServerResponse.isHttpServerResponse(accepted) ? accepted : HttpServerResponse.empty())),
            });
            return delivery.queryAuth && Number.between({ minimum: 200, maximum: 299 })(response.status) ? HttpServerResponse.setHeader(response, 'cache-control', 'private') : response;
        }).pipe(Effect.catchIf(HttpServerResponse.isHttpServerResponse, Effect.succeed));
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
