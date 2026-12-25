import { ATTR_MESSAGING_MESSAGE_ID, ATTR_MESSAGING_OPERATION_NAME, ATTR_MESSAGING_SYSTEM_NAME, MESSAGING_OPERATION_TYPE_VALUE_PROCESS, METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, METRIC_MESSAGING_PROCESS_DURATION } from '@opentelemetry/semantic-conventions/incubating';
import { HttpError } from '@rasm/http/errors';
import { CacheControl } from '@rasm/http/message/cache-control';
import { OperationMetrics } from '@rasm/telemetry/metrics/operation';
import { Brand, Effect, Metric, Number, Option, Record, Schema, String } from 'effect';
import { type CryptoError, Digest } from 'effect/crypto';
import { Headers, type HttpServerError, HttpServerRequest, HttpServerResponse } from 'effect/http';
import type { JoseError } from 'effect/jose';
import { MIMEType } from 'whatwg-mimetype';
import type { AbuseProtection } from '#/abuse-protection';
import type { Endpoint } from '#/endpoint';
import { WebhookError } from '#/errors';
import type { SignatureScheme } from '#/signing/signature-scheme';

// --- [VALUES] --------------------------------------------------------------------------

const privateCacheControl = CacheControl.make({ private: true }).header;

// --- [TYPES] ---------------------------------------------------------------------------

type Refusal = HttpError | CryptoError.CryptoError | HttpServerError.HttpServerError | JoseError.JoseError | Schema.SchemaError;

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
    readonly verifier: (request: HttpServerRequest.HttpServerRequest) => Effect.Effect<Effect.Success<ReturnType<SignatureScheme['loadVerifier']>>, E | CryptoError.CryptoError, R>;
    readonly digest: Digest.Digest['Service'];
    readonly requireContentType: boolean;
    readonly abuseProtection?: AbuseProtection | undefined;
}

class Receiver<S extends Schema.Top = Schema.Top, out E = never, out R = never> {
    static readonly metrics = new OperationMetrics({
        name: METRIC_MESSAGING_PROCESS_DURATION,
        boundaries: { min: '5 millis', max: '10 seconds' },
        count: Metric.counter(METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, { incremental: true, attributes: { unit: '{message}' } }),
        attributes: { [ATTR_MESSAGING_SYSTEM_NAME]: 'webhook', [ATTR_MESSAGING_OPERATION_NAME]: MESSAGING_OPERATION_TYPE_VALUE_PROCESS },
    });

    readonly #policy: Policy<S, E, R>;
    readonly #mediaType: string;
    readonly #decode: ReturnType<typeof Schema.decodeEffect<ReturnType<Endpoint<S>['codec']>>>;

    constructor(policy: Policy<S, E, R>) {
        this.#policy = policy;
        this.#mediaType = new MIMEType(policy.endpoint.contentType).essence;
        this.#decode = Schema.decodeEffect(policy.endpoint.codec());
    }

    verify(request: HttpServerRequest.HttpServerRequest): Effect.Effect<Delivery<S['Type']>, E | Refusal, R | S['DecodingServices']> {
        return Effect.gen({ self: this }, function* () {
            const { digest, verifier } = this.#policy;
            const { tolerance, maxBodySize, eventType, deliveryId, timestamp } = this.#policy.endpoint;
            const body = new Uint8Array(yield* Effect.provideService(request.arrayBuffer, HttpServerRequest.MaxBodySize, maxBodySize));
            const { verify } = yield* verifier(request);
            const { parameters, covered = body, unsignedId, credentialInUrl = false } = yield* verify(request, { tolerance });
            const event = yield* this.#decode(body);
            yield* HttpError.rejectStale('event', tolerance, { issued: Option.fromUndefinedOr(timestamp?.(event)) });
            const stated = Option.orElse(present(parameters.nonce), () => present(deliveryId?.(event, request.headers)));
            const id = yield* Option.match(stated, { onNone: () => digest.digestHex(Digest.sha256, covered), onSome: Effect.succeed });
            yield* Effect.annotateCurrentSpan(ATTR_MESSAGING_MESSAGE_ID, id);
            return { id, providerId: Option.map(present(unsignedId), Brand.nominal<Unsigned>()), type: present(eventType?.(event, request.headers)), event, credentialInUrl };
        }).pipe(Effect.withSpan('Receiver.verify', { attributes: Receiver.metrics.attributes }, { captureStackTrace: false }));
    }

    receive<A, EHandle, RHandle>(handle: (delivery: Delivery<S['Type']>) => Effect.Effect<A, EHandle, RHandle>): Effect.Effect<HttpServerResponse.HttpServerResponse, E | EHandle | Refusal | WebhookError, R | RHandle | S['DecodingServices'] | HttpServerRequest.HttpServerRequest> {
        const { abuseProtection } = this.#policy;
        const answers: Record.ReadonlyRecord<string, (request: HttpServerRequest.HttpServerRequest) => Effect.Effect<HttpServerResponse.HttpServerResponse, E | EHandle | Refusal | WebhookError, R | RHandle | S['DecodingServices']>> = {
            POST: (request) => this.#answer(request, handle),
            ...(abuseProtection && { OPTIONS: ({ headers }) => Effect.map(Effect.fromResult(abuseProtection.grant(headers, Record.keys(answers))), (granted) => HttpServerResponse.empty({ status: 200, headers: granted })) }),
        };
        return Effect.flatMap(HttpServerRequest.HttpServerRequest, (request) => Option.match(Record.get(answers, request.method), { onNone: () => Effect.succeed(HttpServerResponse.empty({ status: 405, headers: { allow: Record.keys(answers).join(', ') } })), onSome: (answer) => answer(request) }));
    }

    #answer<A, EHandle, RHandle>(request: HttpServerRequest.HttpServerRequest, handle: (delivery: Delivery<S['Type']>) => Effect.Effect<A, EHandle, RHandle>) {
        return Effect.gen({ self: this }, function* () {
            const { abuseProtection, verifier } = this.#policy;
            yield* abuseProtection === undefined ? Effect.void : Effect.fromResult(abuseProtection.admit(request.headers));
            const answered = yield* present(request.headers['webhook-challenge']).pipe(
                Option.map((challenge) => Effect.flatMap(verifier(request), ({ answerChallenge = () => Effect.undefined }) => answerChallenge(challenge))),
                Effect.transposeOption,
                Effect.map(Option.flatMapNullishOr((answer) => answer)),
            );
            return yield* Option.match(answered, { onNone: () => this.#process(request, handle), onSome: (answer) => Effect.succeed(HttpServerResponse.empty({ headers: { 'webhook-challenge-response': answer } })) });
        });
    }

    #process<A, EHandle, RHandle>(request: HttpServerRequest.HttpServerRequest, handle: (delivery: Delivery<S['Type']>) => Effect.Effect<A, EHandle, RHandle>) {
        return Effect.gen({ self: this }, function* () {
            const { requireContentType, endpoint } = this.#policy;
            const received = Headers.get(request.headers, 'content-type');
            const isAccepted = !requireContentType || Option.exists(received, (sent) => MIMEType.parse(sent)?.essence === this.#mediaType);
            const delivery = yield* isAccepted ? this.verify(request) : WebhookError.of({ _tag: 'UnsupportedMediaType', received, expected: endpoint.contentType }, 'content-type');
            const handled = endpoint.handshake?.(delivery.event) ?? (yield* handle(delivery));
            const response = HttpServerResponse.isHttpServerResponse(handled) ? handled : HttpServerResponse.empty();
            return delivery.credentialInUrl && Number.between(response.status, { minimum: 200, maximum: 299 }) ? HttpServerResponse.setHeader(response, 'cache-control', privateCacheControl) : response;
        }).pipe((processing) => Receiver.metrics.measure(processing), Effect.withSpan('Receiver.receive', { attributes: Receiver.metrics.attributes, kind: 'consumer' }, { captureStackTrace: false }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const present = (text: string | undefined) => Option.filter(Option.fromUndefinedOr(text), String.isNonEmpty);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Receiver };
