import { ATTR_MESSAGING_MESSAGE_ID, ATTR_MESSAGING_OPERATION_NAME, ATTR_MESSAGING_SYSTEM_NAME, MESSAGING_OPERATION_TYPE_VALUE_PROCESS, METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, METRIC_MESSAGING_PROCESS_DURATION } from '@opentelemetry/semantic-conventions/incubating';
import { HttpError } from '@rasm/http/errors';
import { CacheControl } from '@rasm/http/message/cache-control';
import { OperationMetrics } from '@rasm/telemetry/metrics/operation';
import { Brand, Effect, Number, Option, Record, type Schema, String } from 'effect';
import { type CryptoError, Digest } from 'effect/crypto';
import { Headers, HttpServerRequest, HttpServerResponse } from 'effect/http';
import type { AbuseProtection } from '#/abuse-protection';
import type { Endpoint } from '#/endpoint';
import { WebhookError } from '#/errors';
import type { SignatureScheme } from '#/signing/signature-scheme';

// --- [VALUES] --------------------------------------------------------------------------

const privateCacheControl = CacheControl.make({ private: true }).header;

// --- [TYPES] ---------------------------------------------------------------------------

type Verifier = Effect.Success<ReturnType<SignatureScheme['loadVerifier']>>;
type Refusal = Effect.Error<ReturnType<Verifier['verify']>> | Schema.SchemaError;

type Unsigned = Brand.Branded<string, 'Unsigned'>;

interface Delivery<A> {
    readonly id: string;
    readonly providerId: Option.Option<Unsigned>;
    readonly type: Option.Option<string>;
    readonly event: A;
    readonly credentialInUrl: boolean;
}

interface Policy<S extends Schema.Top, E, R> {
    readonly endpoint: Endpoint<S>;
    readonly verifier: (request: HttpServerRequest.HttpServerRequest) => Effect.Effect<Verifier, E | CryptoError.CryptoError, R>;
    readonly digest: Digest.Digest['Service'];
    readonly requireContentType: boolean;
    readonly abuseProtection?: AbuseProtection | undefined;
}

class Receiver<S extends Schema.Top = Schema.Top, out E = never, out R = never> {
    static readonly metrics = new OperationMetrics({
        name: METRIC_MESSAGING_PROCESS_DURATION,
        boundaries: { min: '5 millis', max: '10 seconds' },
        count: { name: METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, unit: '{message}' },
        attributes: { [ATTR_MESSAGING_SYSTEM_NAME]: 'webhook', [ATTR_MESSAGING_OPERATION_NAME]: MESSAGING_OPERATION_TYPE_VALUE_PROCESS },
    });

    readonly #policy: Policy<S, E, R>;

    constructor(policy: Policy<S, E, R>) {
        this.#policy = policy;
    }

    verify(request: HttpServerRequest.HttpServerRequest): Effect.Effect<Delivery<S['Type']>, E | Refusal, R | S['DecodingServices']> {
        return this.#verify(request);
    }

    #verify(request: HttpServerRequest.HttpServerRequest, loaded?: Verifier) {
        return Effect.gen({ self: this }, function* () {
            const { digest, verifier } = this.#policy;
            const { tolerance, maxBodySize, eventType, deliveryId, timestamp } = this.#policy.endpoint;
            const body = new Uint8Array(yield* Effect.provideService(request.arrayBuffer, HttpServerRequest.MaxBodySize, maxBodySize));
            const { verify } = loaded ?? (yield* verifier(request));
            const { parameters, signedContent = body, unsignedId, credentialInUrl = false } = yield* verify(request, { tolerance });
            const event = yield* this.#policy.endpoint.decode(request.headers, body);
            yield* HttpError.rejectStale('event', tolerance, { issued: Option.fromUndefinedOr(timestamp?.(event)) });
            const messageId = Option.orElse(filterNonEmpty(parameters.nonce), () => filterNonEmpty(deliveryId?.(event, request.headers)));
            const id = yield* Option.match(messageId, { onNone: () => digest.digestHex(Digest.sha256, signedContent), onSome: Effect.succeed });
            yield* Effect.annotateCurrentSpan(ATTR_MESSAGING_MESSAGE_ID, id);
            return { id, providerId: Option.map(filterNonEmpty(unsignedId), Brand.nominal<Unsigned>()), type: filterNonEmpty(eventType?.(event, request.headers)), event, credentialInUrl };
        }).pipe(Effect.withSpan('Receiver.verify', { attributes: Receiver.metrics.attributes }, { captureStackTrace: false }));
    }

    receive<A, EHandle, RHandle>(handle: (delivery: Delivery<S['Type']>) => Effect.Effect<A, EHandle, RHandle>): Effect.Effect<HttpServerResponse.HttpServerResponse, E | EHandle | Refusal | WebhookError, R | RHandle | S['DecodingServices'] | HttpServerRequest.HttpServerRequest> {
        const { abuseProtection } = this.#policy;
        const responders: Record.ReadonlyRecord<string, (request: HttpServerRequest.HttpServerRequest) => Effect.Effect<HttpServerResponse.HttpServerResponse, E | EHandle | Refusal | WebhookError, R | RHandle | S['DecodingServices']>> = {
            POST: Effect.fnUntraced({ self: this }, function* (request: HttpServerRequest.HttpServerRequest) {
                yield* abuseProtection === undefined ? Effect.void : Effect.fromResult(abuseProtection.admit(request.headers));
                const challenge = Option.getOrUndefined(filterNonEmpty(request.headers['webhook-challenge']));
                const verifier = challenge === undefined ? undefined : yield* this.#policy.verifier(request);
                return yield* challenge !== undefined && verifier?.answerChallenge !== undefined ? Effect.map(verifier.answerChallenge(challenge), (answer) => HttpServerResponse.empty({ headers: { 'webhook-challenge-response': answer } })) : this.#process(request, handle, verifier);
            }),
            ...(abuseProtection && { OPTIONS: ({ headers }) => Effect.map(Effect.fromResult(abuseProtection.grant(headers, Record.keys(responders))), (responseHeaders) => HttpServerResponse.empty({ status: 200, headers: responseHeaders })) }),
        };
        return Effect.flatMap(HttpServerRequest.HttpServerRequest, (request) => Option.match(Record.get(responders, request.method), { onNone: () => Effect.succeed(HttpServerResponse.empty({ status: 405, headers: { allow: Record.keys(responders).join(', ') } })), onSome: (respond) => respond(request) }));
    }

    #process<A, EHandle, RHandle>(request: HttpServerRequest.HttpServerRequest, handle: (delivery: Delivery<S['Type']>) => Effect.Effect<A, EHandle, RHandle>, verifier: Verifier | undefined) {
        return Effect.gen({ self: this }, function* () {
            const { requireContentType, endpoint } = this.#policy;
            const delivery = yield* !requireContentType || endpoint.accepts(request.headers) ? this.#verify(request, verifier) : WebhookError.of({ _tag: 'UnsupportedMediaType', contentType: Headers.get(request.headers, 'content-type'), expected: endpoint.contentType }, 'content-type');
            const result = endpoint.handshake?.(delivery.event) ?? (yield* handle(delivery));
            const response = HttpServerResponse.isHttpServerResponse(result) ? result : HttpServerResponse.empty();
            return delivery.credentialInUrl && Number.between(response.status, { minimum: 200, maximum: 299 }) ? HttpServerResponse.setHeader(response, 'cache-control', privateCacheControl) : response;
        }).pipe((processing) => Receiver.metrics.measure(processing), Effect.withSpan('Receiver.receive', { attributes: Receiver.metrics.attributes, kind: 'consumer' }, { captureStackTrace: false }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const filterNonEmpty = (text: string | undefined) => Option.filter(Option.fromUndefinedOr(text), String.isNonEmpty);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Receiver };
