import { ATTR_MESSAGING_OPERATION_NAME, ATTR_MESSAGING_SYSTEM_NAME, MESSAGING_OPERATION_TYPE_VALUE_RECEIVE, METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, METRIC_MESSAGING_PROCESS_DURATION } from '@opentelemetry/semantic-conventions/incubating';
import { HttpBinding } from '@rasm/cloudevents/bindings/http';
import { HttpError } from '@rasm/http/errors';
import { CacheControl } from '@rasm/http/message/cache-control';
import { Egress } from '@rasm/http/policy/egress';
import { OperationMetrics } from '@rasm/telemetry/metrics/operation';
import { Array, type Duration, Effect, Function, type Layer, Metric, Number, Option, Order, Predicate, Result, Schema, type Scope, String, type Types } from 'effect';
import { type CryptoError, Digest } from 'effect/crypto';
import { Headers, HttpEffect, type HttpMiddleware, HttpRouter, type HttpServerError, HttpServerRequest, HttpServerResponse, Url } from 'effect/http';
import type { Endpoint } from '#/endpoint';
import { WebhookError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const privateCacheControl = CacheControl.make({ private: true }).header;

// --- [TYPES] ---------------------------------------------------------------------------

type Protocol = Endpoint['protocol'];
type Keys<P extends Protocol> = Parameters<P['loadVerifier']>[0];
type Loading<P extends Protocol> = ReturnType<P['loadVerifier']>;
type VerifyError<P extends Protocol> = Effect.Error<ReturnType<Effect.Success<Loading<P>>['verify']>>;
type Verified = Effect.Success<ReturnType<Effect.Success<Loading<Protocol>>['verify']>>;
type Verifier<EVerify> = Omit<Effect.Success<Loading<Protocol>>, 'verify'> & { readonly verify: (request: HttpServerRequest.HttpServerRequest, options: { readonly tolerance: Duration.Duration }) => Effect.Effect<Verified, EVerify> };
type MountRoute<Payload extends Schema.Top, EH, RH, E, R> = HttpRouter.Route<EH | E | WebhookError | HttpError | CryptoError.CryptoError | HttpServerError.HttpServerError | Schema.SchemaError, Exclude<RH | R | Payload['DecodingServices'], HttpRouter.Provided>>;
type MountOptions<Payload extends Schema.Top, EH, RH, A extends AbuseProtectionOptions | undefined> = ReceiverOptions<A> & NonNullable<Parameters<Receiver['route']>[2]> & { readonly path: HttpRouter.PathInput; readonly handle: (delivery: VerifiedDelivery<Payload['Type']>) => Effect.Effect<unknown, EH, RH> };
interface StatedSecrets<Held, ESec, RSec> {
    readonly secrets: Held | Effect.Effect<Held, ESec, RSec>;
    readonly resolveSecrets?: undefined;
}
interface ResolvedSecrets<Held, ESec, RSec> {
    readonly secrets?: undefined;
    readonly resolveSecrets: (headers: Headers.Headers) => Effect.Effect<Held, ESec, RSec>;
}
interface VerifiedDelivery<A> {
    readonly id: string;
    readonly event: A;
}
type AbuseProtectionOptions = (typeof AbuseProtection)['Encoded'];
interface ReceiverOptions<A extends AbuseProtectionOptions | undefined = AbuseProtectionOptions | undefined> {
    readonly requireContentType?: boolean | undefined;
    readonly abuseProtection?: A;
}
interface ReceiverConfig<E, R> {
    readonly verifySignature: (request: HttpServerRequest.HttpServerRequest) => Effect.Effect<Verified, E, R>;
    readonly respondChallenge: (headers: Headers.Headers) => Effect.Effect<Option.Option<Headers.Headers>, E | CryptoError.CryptoError, R>;
    readonly digest: Digest.Digest['Service'];
    readonly requireContentType: boolean;
    readonly abuseProtection: (typeof AbuseProtection)['Type'] | undefined;
}

const AbuseProtection = Schema.Struct({
    allowedOrigins: Schema.Union([Schema.Literal('*'), Schema.NonEmptyArray(HttpBinding.Origin)]),
    allowedRate: HttpBinding.AllowedRate.pipe(Schema.toType, Schema.optional),
    requireOriginHeader: Schema.Boolean.pipe(Schema.withDecodingDefault(Effect.succeed(true))),
    callbacks: Egress.pipe(Schema.toType, Schema.optional),
});

class Receiver<S extends Schema.Top = Schema.Top, E = never, R = never> {
    static readonly metrics = new OperationMetrics({
        name: METRIC_MESSAGING_PROCESS_DURATION,
        boundaries: { min: '5 millis', max: '10 seconds' },
        count: Metric.counter(METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, { incremental: true, attributes: { unit: '{message}' } }),
        attributes: { [ATTR_MESSAGING_SYSTEM_NAME]: 'webhook', [ATTR_MESSAGING_OPERATION_NAME]: MESSAGING_OPERATION_TYPE_VALUE_RECEIVE },
    });

    static make<P extends Protocol, Payload extends Schema.Top, ESec = never, RSec = never, A extends AbuseProtectionOptions | undefined = undefined>(
        options: ReceiverOptions<A> & { readonly endpoint: Endpoint<P, Payload> } & StatedSecrets<Keys<P>, ESec, RSec>,
    ): Effect.Effect<Receiver<Payload, VerifyError<P>>, Types.NoInfer<ESec> | Effect.Error<Loading<P>> | ([A] extends [undefined] ? never : Schema.SchemaError), Types.NoInfer<RSec> | Effect.Services<Loading<P>> | Digest.Digest>;
    static make<P extends Protocol, Payload extends Schema.Top, ESec, RSec, A extends AbuseProtectionOptions | undefined = undefined>(
        options: ReceiverOptions<A> & { readonly endpoint: Endpoint<P, Payload> } & ResolvedSecrets<Keys<P>, ESec, RSec>,
    ): Effect.Effect<Receiver<Payload, ESec | Effect.Error<Loading<P>> | VerifyError<P>, RSec | Effect.Services<Loading<P>>>, [A] extends [undefined] ? never : Schema.SchemaError, Digest.Digest>;
    static make<P extends Protocol, Payload extends Schema.Top, ESec, RSec>(
        options: ReceiverOptions & { readonly endpoint: Endpoint<P, Payload> } & (StatedSecrets<Keys<P>, ESec, RSec> | ResolvedSecrets<Keys<P>, ESec, RSec>),
    ): Effect.Effect<Receiver<Payload, ESec | Effect.Error<Loading<P>> | VerifyError<P>, RSec | Effect.Services<Loading<P>>>, ESec | Effect.Error<Loading<P>> | Schema.SchemaError, RSec | Effect.Services<Loading<P>> | Digest.Digest>;
    static make<Held, ELoad, RLoad, EVerify, Payload extends Schema.Top, ESec, RSec>({
        endpoint,
        abuseProtection,
        requireContentType = true,
        ...options
    }: ReceiverOptions & { readonly endpoint: Endpoint<Protocol & { loadVerifier(keys: Held): Effect.Effect<Verifier<EVerify>, ELoad, RLoad> }, Payload> } & (StatedSecrets<Held, ESec, RSec> | ResolvedSecrets<Held, ESec, RSec>)) {
        return Effect.gen(function* () {
            const checkedAbuseProtection = yield* Option.fromUndefinedOr(abuseProtection).pipe(Option.map(decodeAbuseProtection), Effect.transposeOption);
            const { protocol } = endpoint;
            const resolveVerifier: (headers: Headers.Headers) => Effect.Effect<Verifier<EVerify>, ESec | ELoad, RSec | RLoad> =
                options.resolveSecrets === undefined ? Function.constant(Effect.succeed(yield* protocol.loadVerifier(Effect.isEffect(options.secrets) ? yield* options.secrets : options.secrets))) : (headers) => Effect.flatMap(options.resolveSecrets(headers), (keys) => protocol.loadVerifier(keys));
            return new Receiver<Payload, ESec | ELoad | EVerify, RSec | RLoad>(endpoint, {
                verifySignature: (request) => Effect.flatMap(resolveVerifier(request.headers), ({ verify }) => verify(request, { tolerance: endpoint.tolerance })),
                respondChallenge: (headers) => Effect.flatMap(resolveVerifier(headers), ({ answerChallenge }) => answerChallenge?.(headers) ?? Effect.succeedNone),
                digest: yield* Digest.Digest,
                requireContentType,
                abuseProtection: Option.getOrUndefined(checkedAbuseProtection),
            });
        });
    }

    readonly endpoint: Endpoint<Endpoint['protocol'], S>;
    readonly #config: ReceiverConfig<E, R>;

    private constructor(endpoint: Endpoint<Endpoint['protocol'], S>, config: ReceiverConfig<E, R>) {
        this.endpoint = endpoint;
        this.#config = config;
    }

    // --- [ROUTING]

    static mount<P extends Protocol, Payload extends Schema.Top, EH, RH, ESec = never, RSec = never, A extends AbuseProtectionOptions | undefined = undefined>(
        endpoint: Endpoint<P, Payload>,
        options: MountOptions<Payload, EH, RH, A> & StatedSecrets<Keys<P>, ESec, RSec>,
    ): Effect.Effect<MountRoute<Payload, EH, RH, VerifyError<P>, never>, ESec | Effect.Error<Loading<P>> | ([A] extends [undefined] ? never : Schema.SchemaError), RSec | Effect.Services<Loading<P>> | Digest.Digest>;
    static mount<P extends Protocol, Payload extends Schema.Top, EH, RH, ESec, RSec, A extends AbuseProtectionOptions | undefined = undefined>(
        endpoint: Endpoint<P, Payload>,
        options: MountOptions<Payload, EH, RH, A> & ResolvedSecrets<Keys<P>, ESec, RSec>,
    ): Effect.Effect<MountRoute<Payload, EH, RH, ESec | Effect.Error<Loading<P>> | VerifyError<P>, RSec | Effect.Services<Loading<P>>>, [A] extends [undefined] ? never : Schema.SchemaError, Digest.Digest>;
    static mount<P extends Protocol, Payload extends Schema.Top, EH, RH, ESec = never, RSec = never>(
        endpoint: Endpoint<P, Payload>,
        { path, handle, uninterruptible, redactedParams, ...options }: MountOptions<Payload, EH, RH, AbuseProtectionOptions | undefined> & (StatedSecrets<Keys<P>, ESec, RSec> | ResolvedSecrets<Keys<P>, ESec, RSec>),
    ) {
        return Effect.map(Receiver.make({ ...options, endpoint }), (receiver) => receiver.route(path, handle, { uninterruptible, redactedParams }));
    }

    static layerRouter<const Mounts extends readonly unknown[]>(
        mounts: Mounts & { readonly [I in keyof Mounts]: Mounts[I] extends Effect.Effect<HttpRouter.Route<infer ERoute, infer RRoute>, infer EBuild, infer RBuild> ? Effect.Effect<HttpRouter.Route<ERoute, RRoute>, EBuild, RBuild> : never },
        options?: Parameters<typeof HttpRouter.addAll>[1],
    ): [Mounts[number]] extends [never]
        ? Layer.Layer<never, never, HttpRouter.HttpRouter>
        : Mounts[number] extends Effect.Effect<HttpRouter.Route<infer ERoute, infer RRoute>, infer EBuild, infer RBuild>
          ? Layer.Layer<never, EBuild, HttpRouter.HttpRouter | Exclude<RBuild, Scope.Scope> | HttpRouter.Request.From<'Requires', Exclude<RRoute, HttpRouter.Provided>> | HttpRouter.Request.From<'Error', ERoute>>
          : never;
    static layerRouter<ERoute, RRoute, EBuild, RBuild>(mounts: readonly Effect.Effect<HttpRouter.Route<ERoute, RRoute>, EBuild, RBuild>[], options?: Parameters<typeof HttpRouter.addAll>[1]) {
        return HttpRouter.addAll(Effect.all(mounts), options);
    }

    route<A, EAccept, RAccept>(path: HttpRouter.PathInput, accept: (delivery: VerifiedDelivery<S['Type']>) => Effect.Effect<A, EAccept, RAccept>, options?: Parameters<typeof HttpRouter.route>[3]) {
        return HttpRouter.route(this.#config.abuseProtection === undefined ? 'POST' : '*', path, this.receive(accept), options);
    }

    toWebHandler<A, EAccept, RAccept>(accept: (delivery: VerifiedDelivery<S['Type']>) => Effect.Effect<A, EAccept, RAccept>, options?: { readonly middleware?: HttpMiddleware.HttpMiddleware | undefined }) {
        type Provided = Exclude<RAccept | R | S['DecodingServices'], HttpServerRequest.HttpServerRequest | Scope.Scope>;
        return Effect.map(Effect.context<Provided>(), (context) => HttpEffect.toWebHandlerWith<Provided, RAccept | R | S['DecodingServices'] | HttpServerRequest.HttpServerRequest, never>(context)(this.receive(accept), options?.middleware));
    }

    // --- [DELIVERY]

    verify(request: HttpServerRequest.HttpServerRequest) {
        return Receiver.metrics
            .measure(
                Effect.gen({ self: this }, function* () {
                    const body = new Uint8Array(yield* Effect.provideService(request.arrayBuffer, HttpServerRequest.MaxBodySize, this.endpoint.maxBodySize));
                    const verified = yield* this.#config.verifySignature(request);
                    const event = yield* this.endpoint.decode(body);
                    yield* HttpError.rejectStale('event', this.endpoint.tolerance, { issued: this.endpoint.timestampOf(event) });
                    const id = yield* Option.fromUndefinedOr(verified.parameters.nonce).pipe(
                        Option.filter(String.isNonEmpty),
                        Option.orElse(() => this.endpoint.deliveryIdOf(event)),
                        Option.match({ onNone: () => this.#config.digest.digestHex(Digest.sha256, body), onSome: Effect.succeed }),
                    );
                    return { id, event, queryAuth: verified.queryAuth === true };
                }),
            )
            .pipe(Effect.withSpan('Webhook.verify', { attributes: Receiver.metrics.attributes }, { captureStackTrace: false }));
    }

    receive<A, EAccept, RAccept>(
        accept: (delivery: VerifiedDelivery<S['Type']>) => Effect.Effect<A, EAccept, RAccept>,
    ): Effect.Effect<HttpServerResponse.HttpServerResponse, EAccept | E | WebhookError | HttpError | CryptoError.CryptoError | HttpServerError.HttpServerError | Schema.SchemaError, RAccept | R | S['DecodingServices'] | HttpServerRequest.HttpServerRequest> {
        return Effect.gen({ self: this }, function* () {
            const [incoming, validation] = yield* Effect.all([HttpServerRequest.HttpServerRequest, HttpServerRequest.schemaHeaders(HttpBinding.ValidationRequest)]);
            const { abuseProtection, respondChallenge } = this.#config;
            const preflight = abuseProtection !== undefined && incoming.method === 'OPTIONS';
            const methodResponse = incoming.method !== 'POST' && !preflight ? Option.some(HttpServerResponse.empty({ status: 405, headers: { allow: abuseProtection === undefined ? 'POST' : 'POST, OPTIONS' } })) : Option.none<HttpServerResponse.HttpServerResponse>();
            const origin = Option.fromUndefinedOr(validation['webhook-request-origin']);
            const allowedOrigin = Option.flatMap(origin, decodeOrigin).pipe(
                Option.filter((domain) => abuseProtection?.allowedOrigins === '*' || abuseProtection?.allowedOrigins.includes(domain) === true),
                Option.map((domain) => (abuseProtection?.allowedOrigins === '*' ? '*' : domain)),
            );
            yield* Option.firstSomeOf([
                Option.liftPredicate(origin, (sent) => Option.isNone(methodResponse) && abuseProtection !== undefined && Option.isNone(allowedOrigin) && (preflight || abuseProtection.requireOriginHeader || Option.isSome(sent))).pipe(
                    Option.map((sent) => WebhookError.of({ _tag: 'DisallowedOrigin', origin: sent }, 'webhook-request-origin')),
                ),
                Option.fromUndefinedOr(validation['webhook-request-callback']).pipe(
                    Option.filter((callback) => Option.isNone(methodResponse) && preflight && !Option.exists(Option.fromUndefinedOr(abuseProtection.callbacks), (policy) => Result.isSuccess(Url.fromString(callback).pipe(Result.flatMap((url) => policy.check(url)))))),
                    Option.map((callback) => WebhookError.of({ _tag: 'DisallowedCallback', callback }, 'webhook-request-callback')),
                ),
            ]).pipe(Effect.transposeOption);
            const preflightResponse = Option.isSome(methodResponse)
                ? methodResponse
                : yield* (preflight ? allowedOrigin : Option.none()).pipe(
                      Option.map((allowed) =>
                          encodeValidationResponse({
                              allow: ['POST', 'OPTIONS'],
                              'webhook-allowed-origin': allowed,
                              'webhook-allowed-rate': Function.pipe(
                                  Array.getSomes([Option.fromUndefinedOr(abuseProtection?.allowedRate === '*' ? undefined : validation['webhook-request-rate']), Option.liftPredicate(abuseProtection?.allowedRate, Predicate.isNumber)]),
                                  Array.match({ onEmpty: () => '*' as const, onNonEmpty: Array.min(Order.Number) }),
                              ),
                          }).pipe(
                              Effect.orDie,
                              Effect.map((allowance) => HttpServerResponse.empty({ status: 200, headers: allowance })),
                          ),
                      ),
                      Effect.transposeOption,
                  );
            const challengeResponse = Option.isSome(preflightResponse)
                ? preflightResponse
                : yield* Headers.get(incoming.headers, 'webhook-challenge').pipe(
                      Option.filter(String.isNonEmpty),
                      Option.map(() => respondChallenge(incoming.headers)),
                      Effect.transposeOption,
                      Effect.map(Option.flatten),
                      Effect.map(Option.map((headers) => HttpServerResponse.empty({ status: 204, headers }))),
                  );
            return yield* Option.match(challengeResponse, { onSome: Effect.succeed, onNone: () => this.#deliver(incoming, accept) });
        });
    }

    #deliver<A, EAccept, RAccept>(incoming: HttpServerRequest.HttpServerRequest, accept: (delivery: VerifiedDelivery<S['Type']>) => Effect.Effect<A, EAccept, RAccept>) {
        return Effect.gen({ self: this }, function* () {
            yield* Headers.get(incoming.headers, 'content-type').pipe(
                Result.liftPredicate(
                    (received) => !this.#config.requireContentType || Option.exists(received, (value) => this.endpoint.matchesContentType(value)),
                    (received) => WebhookError.of({ _tag: 'UnsupportedMediaType', received, expected: this.endpoint.contentType }, 'content-type'),
                ),
                Effect.fromResult,
            );
            const delivery = yield* this.verify(incoming);
            const response = yield* Option.match(this.endpoint.handshakeOf(delivery.event), { onSome: Effect.succeed, onNone: () => Effect.map(accept({ id: delivery.id, event: delivery.event }), (accepted) => (HttpServerResponse.isHttpServerResponse(accepted) ? accepted : HttpServerResponse.empty())) });
            return delivery.queryAuth && Number.between({ minimum: 200, maximum: 299 })(response.status) ? HttpServerResponse.setHeader(response, 'cache-control', privateCacheControl) : response;
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeAbuseProtection = Schema.decodeEffect(AbuseProtection);
const decodeOrigin = Schema.decodeOption(HttpBinding.Origin);
const encodeValidationResponse = Schema.encodeEffect(HttpBinding.ValidationResponse);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Receiver, type VerifiedDelivery };
