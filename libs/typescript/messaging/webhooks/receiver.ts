import { ATTR_MESSAGING_OPERATION_NAME, ATTR_MESSAGING_SYSTEM_NAME, MESSAGING_OPERATION_TYPE_VALUE_RECEIVE, METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, METRIC_MESSAGING_PROCESS_DURATION } from '@opentelemetry/semantic-conventions/incubating';
import { HttpError } from '@rasm/http/errors';
import { CacheControl } from '@rasm/http/message/cache-control';
import { OperationMetrics } from '@rasm/telemetry/metrics/operation';
import { Data, Effect, Metric, Number, Option, Record, Schema, String } from 'effect';
import { type CryptoError, Digest } from 'effect/crypto';
import { Headers, type HttpServerError, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { MIMEType } from 'whatwg-mimetype';
import type { AbuseProtection } from '#/abuse-protection';
import type { Endpoint } from '#/endpoint';
import { WebhookError } from '#/errors';
import type { SignatureScheme } from '#/signing/signature-scheme';

// --- [VALUES] --------------------------------------------------------------------------

const privateCacheControl = CacheControl.make({ private: true }).header;

// --- [TYPES] ---------------------------------------------------------------------------

type Refusal = HttpError | CryptoError.CryptoError | HttpServerError.HttpServerError | Schema.SchemaError;
type Delivery<A> = { readonly id: string; readonly type: Option.Option<string>; readonly event: A; readonly credentialInUrl: boolean };

class Receiver<S extends Schema.Top = Schema.Top, out E = never, out R = never> extends Data.Class<{
    readonly endpoint: Endpoint<S>;
    readonly verifier: (request: HttpServerRequest.HttpServerRequest) => Effect.Effect<Effect.Success<ReturnType<SignatureScheme['loadVerifier']>>, E | CryptoError.CryptoError, R>;
    readonly digest: Digest.Digest['Service'];
    readonly requireContentType: boolean;
    readonly abuseProtection?: AbuseProtection | undefined;
}> {
    static readonly metrics = new OperationMetrics({
        name: METRIC_MESSAGING_PROCESS_DURATION,
        boundaries: { min: '5 millis', max: '10 seconds' },
        count: Metric.counter(METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, { incremental: true, attributes: { unit: '{message}' } }),
        attributes: { [ATTR_MESSAGING_SYSTEM_NAME]: 'webhook', [ATTR_MESSAGING_OPERATION_NAME]: MESSAGING_OPERATION_TYPE_VALUE_RECEIVE },
    });

    readonly #decode = Schema.decodeEffect(this.endpoint.codec());

    verify(request: HttpServerRequest.HttpServerRequest): Effect.Effect<Delivery<S['Type']>, E | Refusal, R | S['DecodingServices']> {
        return Effect.gen({ self: this }, function* () {
            const { tolerance, maxBodySize, eventType, deliveryId, timestamp } = this.endpoint;
            const body = new Uint8Array(yield* Effect.provideService(request.arrayBuffer, HttpServerRequest.MaxBodySize, maxBodySize));
            const { verify } = yield* this.verifier(request);
            const { parameters, credentialInUrl = false } = yield* verify(request, { tolerance });
            const event = yield* this.#decode(body);
            yield* HttpError.rejectStale('event', tolerance, { issued: Option.fromUndefinedOr(timestamp?.(event)) });
            const id = Option.fromUndefinedOr(parameters.nonce).pipe(
                Option.filter(String.isNonEmpty),
                Option.orElse(() => stated(deliveryId?.(event, request.headers))),
            );
            return { id: yield* Option.match(id, { onNone: () => this.digest.digestHex(Digest.sha256, body), onSome: Effect.succeed }), type: stated(eventType?.(event, request.headers)), event, credentialInUrl };
        }).pipe((delivery) => Receiver.metrics.measure(delivery), Effect.withSpan('Receiver.verify', { attributes: Receiver.metrics.attributes }, { captureStackTrace: false }));
    }

    receive<A, EHandle, RHandle>(handle: (delivery: Delivery<S['Type']>) => Effect.Effect<A, EHandle, RHandle>): Effect.Effect<HttpServerResponse.HttpServerResponse, E | EHandle | Refusal | WebhookError, R | RHandle | S['DecodingServices'] | HttpServerRequest.HttpServerRequest> {
        const { abuseProtection } = this;
        const answers: Record.ReadonlyRecord<string, (request: HttpServerRequest.HttpServerRequest) => Effect.Effect<HttpServerResponse.HttpServerResponse, E | EHandle | Refusal | WebhookError, R | RHandle | S['DecodingServices']>> = {
            POST: (request) => this.#answer(request, handle),
            ...(abuseProtection && { OPTIONS: ({ headers }) => Effect.map(Effect.fromResult(abuseProtection.grant(headers, Record.keys(answers))), (granted) => HttpServerResponse.empty({ status: 200, headers: granted })) }),
        };
        return Effect.flatMap(HttpServerRequest.HttpServerRequest, (request) => Option.match(Record.get(answers, request.method), { onNone: () => Effect.succeed(HttpServerResponse.empty({ status: 405, headers: { allow: Record.keys(answers).join(', ') } })), onSome: (answer) => answer(request) }));
    }

    #answer<A, EHandle, RHandle>(request: HttpServerRequest.HttpServerRequest, handle: (delivery: Delivery<S['Type']>) => Effect.Effect<A, EHandle, RHandle>) {
        return Effect.gen({ self: this }, function* () {
            const { headers } = request;
            yield* this.abuseProtection === undefined ? Effect.void : Effect.fromResult(this.abuseProtection.admit(headers));
            const answered = yield* stated(headers['webhook-challenge']).pipe(
                Option.map((challenge) => Effect.flatMap(this.verifier(request), ({ answerChallenge }) => (answerChallenge === undefined ? Effect.succeedNone : Effect.asSome(answerChallenge(challenge))))),
                Effect.transposeOption,
                Effect.map(Option.flatten),
            );
            return yield* Option.match(answered, { onNone: () => this.#deliver(request, handle), onSome: (answer) => Effect.succeed(HttpServerResponse.empty({ status: 204, headers: { 'webhook-challenge-response': answer } })) });
        });
    }

    #deliver<A, EHandle, RHandle>(request: HttpServerRequest.HttpServerRequest, handle: (delivery: Delivery<S['Type']>) => Effect.Effect<A, EHandle, RHandle>) {
        return Effect.gen({ self: this }, function* () {
            const { contentType, handshake } = this.endpoint;
            const received = Headers.get(request.headers, 'content-type');
            const isAccepted = !this.requireContentType || Option.exists(received, (sent) => MIMEType.parse(sent)?.essence === MIMEType.parse(contentType)?.essence);
            const delivery = yield* isAccepted ? this.verify(request) : WebhookError.of({ _tag: 'UnsupportedMediaType', received, expected: contentType }, 'content-type');
            const handled = handshake?.(delivery.event) ?? (yield* handle(delivery));
            const response = HttpServerResponse.isHttpServerResponse(handled) ? handled : HttpServerResponse.empty();
            return delivery.credentialInUrl && Number.between(response.status, { minimum: 200, maximum: 299 }) ? HttpServerResponse.setHeader(response, 'cache-control', privateCacheControl) : response;
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const stated = (text: string | undefined) => Option.liftPredicate(text, (held): held is string => held !== undefined && held !== '');

// --- [EXPORTS] -------------------------------------------------------------------------

export { Receiver };
