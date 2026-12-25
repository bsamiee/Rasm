import { ATTR_MESSAGING_OPERATION_NAME, ATTR_MESSAGING_SYSTEM_NAME, MESSAGING_OPERATION_TYPE_VALUE_SEND, METRIC_MESSAGING_CLIENT_OPERATION_DURATION, METRIC_MESSAGING_CLIENT_SENT_MESSAGES } from '@opentelemetry/semantic-conventions/incubating';
import { HttpError } from '@rasm/http/errors';
import { Egress } from '@rasm/http/policy/egress';
import { OperationMetrics } from '@rasm/telemetry/metrics/operation';
import { type Array, Cause, Context, Data, type Duration, Effect, Metric, Option, type Result, Schema } from 'effect';
import type { CryptoError, SecureRandom } from 'effect/crypto';
import { Base64 } from 'effect/encoding';
import { Headers, HttpBody, HttpClient, type HttpClientError, HttpClientRequest, type HttpClientResponse, type HttpMethod } from 'effect/http';
import { AbuseProtection } from '#/abuse-protection';
import type { Endpoint } from '#/endpoint';
import type { WebhookError } from '#/errors';
import type { SignatureScheme } from '#/signing/signature-scheme';

// --- [TYPES] ---------------------------------------------------------------------------

type Signer = Effect.Success<ReturnType<SignatureScheme['loadSigner']>>;
type SigningError = Effect.Error<ReturnType<Signer['sign']>>;
type Outgoing<A> = { readonly id?: string | undefined; readonly event: A; readonly headers?: Headers.Input | undefined };

const CurrentSignature = Context.Reference<(request: HttpClientRequest.HttpClientRequest) => Effect.Effect<HttpClientRequest.HttpClientRequest, SigningError>>('@rasm/webhooks/sender/CurrentSignature', { defaultValue: () => Effect.succeed });

class Sender<S extends Schema.Top = Schema.Top, K = never, E = never, R = never> extends Data.Class<{
    readonly endpoint: Endpoint<S>;
    readonly signer: Signer;
    readonly loadSigner: (secrets: Array.NonEmptyReadonlyArray<K>) => Effect.Effect<Signer, CryptoError.CryptoError>;
    readonly client: HttpClient.HttpClient.With<E, R>;
    readonly random: SecureRandom.SecureRandom['Service'];
    readonly origin: Option.Option<string>;
}> {
    static readonly metrics = new OperationMetrics({
        name: METRIC_MESSAGING_CLIENT_OPERATION_DURATION,
        boundaries: { min: '5 millis', max: '10 seconds' },
        count: Metric.counter(METRIC_MESSAGING_CLIENT_SENT_MESSAGES, { incremental: true, attributes: { unit: '{message}' } }),
        attributes: { [ATTR_MESSAGING_SYSTEM_NAME]: 'webhook', [ATTR_MESSAGING_OPERATION_NAME]: MESSAGING_OPERATION_TYPE_VALUE_SEND },
    });

    static readonly signing = (http: HttpClient.HttpClient, egress: Egress, timeout: Duration.Input): HttpClient.HttpClient.With<HttpClientError.HttpClientError | SigningError> => {
        const hop = new Egress({ ...egress, redirects: 0 }).client(http);
        const attempt = HttpClient.makeWith(
            (request: Effect.Effect<HttpClientRequest.HttpClientRequest>) =>
                Effect.all([CurrentSignature, request]).pipe(
                    Effect.flatMap(([sign, outgoing]) => sign(outgoing)),
                    Effect.flatMap(hop.execute),
                ),
            Effect.succeed,
        );
        return (egress.redirects > 0 ? HttpClient.followRedirects(attempt, egress.redirects) : attempt).pipe(HttpClient.timeout(timeout), HttpClient.filterStatusOk);
    };

    transformClient<E2, R2>(transform: (client: HttpClient.HttpClient.With<E, R>) => HttpClient.HttpClient.With<E2, R2>): Sender<S, K, E2, R2> {
        return new Sender({ ...this, client: transform(this.client) });
    }

    // --- [DELIVERY]

    readonly #encode = Schema.encodeEffect(this.endpoint.codec());
    readonly #id = Effect.map(this.random.uuidV7(), (uuid) => `${this.endpoint.idPrefix}${uuid}`);

    #post(url: string | URL, body: Uint8Array, headers?: Headers.Input) {
        return HttpClientRequest.post(url, { body: HttpBody.uint8Array(body, this.endpoint.contentType) }).pipe(HttpClientRequest.setHeaders({ ...Headers.fromInput(headers), 'webhook-request-origin': Option.getOrUndefined(this.origin) }));
    }

    #send(request: HttpClientRequest.HttpClientRequest, id: string) {
        return Effect.provideService(this.client.execute(request), CurrentSignature, (outgoing) => this.signer.sign(outgoing, { nonce: id }));
    }

    sign(request: HttpClientRequest.HttpClientRequest, id: string): Effect.Effect<HttpClientRequest.HttpClientRequest, SigningError> {
        return this.signer.sign(request, { nonce: id });
    }

    request(url: string | URL, { id, event, headers }: Outgoing<S['Type']>): Effect.Effect<HttpClientRequest.HttpClientRequest, SigningError | Schema.SchemaError, S['EncodingServices']> {
        return Effect.gen({ self: this }, function* () {
            return yield* this.sign(this.#post(url, yield* this.#encode(event), headers), id ?? (yield* this.#id));
        });
    }

    deliver(url: string | URL, { id, event, headers }: Outgoing<S['Type']>): Effect.Effect<HttpClientResponse.HttpClientResponse, E | CryptoError.CryptoError | Schema.SchemaError, R | S['EncodingServices']> {
        return Effect.gen({ self: this }, function* () {
            return yield* this.#send(this.#post(url, yield* this.#encode(event), headers), id ?? (yield* this.#id));
        }).pipe((delivery) => Sender.metrics.measure(delivery), Effect.withSpan('Sender.deliver', { attributes: Sender.metrics.attributes }, { captureStackTrace: false }));
    }

    fanOut<Sub extends { readonly url: string | URL; readonly eventTypes?: readonly string[] | undefined; readonly secrets?: Array.NonEmptyReadonlyArray<K> | undefined }>(
        subscribers: readonly Sub[],
        delivery: Outgoing<S['Type']>,
        { concurrency = 8 }: { readonly concurrency?: number | 'unbounded' | undefined } = {},
    ): Effect.Effect<readonly { readonly subscriber: Sub; readonly outcome: Result.Result<HttpClientResponse.HttpClientResponse, E | CryptoError.CryptoError | Schema.SchemaError> }[], never, R | S['EncodingServices']> {
        const type = this.endpoint.eventType?.(delivery.event, Headers.fromInput(delivery.headers));
        return Effect.forEach(
            subscribers.filter(({ eventTypes }) => eventTypes === undefined || (type !== undefined && eventTypes.includes(type))),
            (subscriber) =>
                (subscriber.secrets === undefined ? Effect.succeed(this.signer) : this.loadSigner(subscriber.secrets)).pipe(
                    Effect.flatMap((signer) => new Sender({ ...this, signer }).deliver(subscriber.url, delivery)),
                    Effect.result,
                    Effect.map((outcome) => ({ subscriber, outcome })),
                ),
            { concurrency },
        );
    }

    // --- [AGREEMENT]

    requestValidation(
        url: string | URL,
        { rate, callback }: { readonly rate?: number | undefined; readonly callback?: URL | undefined } = {},
    ): Effect.Effect<{ readonly allowedOrigin: string; readonly allowedRate: Option.Option<number>; readonly allow: Option.Option<readonly HttpMethod.HttpMethod[]> }, E | WebhookError | Cause.IllegalArgumentError, R> {
        return Effect.gen({ self: this }, function* () {
            const origin = yield* Effect.fromOption(this.origin, () => new Cause.IllegalArgumentError('a validation request names its origin'));
            const { headers } = yield* this.client.execute(HttpClientRequest.options(url, { headers: { 'webhook-request-origin': origin, 'webhook-request-rate': rate?.toString(), 'webhook-request-callback': callback?.href } }));
            return yield* Effect.fromResult(AbuseProtection.accept(headers, { origin, rate }));
        });
    }

    verifyEndpoint(url: string | URL): Effect.Effect<void, E | HttpError | CryptoError.CryptoError | Cause.IllegalArgumentError, R> {
        return Effect.gen({ self: this }, function* () {
            const { verifyChallenge } = this.signer;
            const verify = yield* verifyChallenge === undefined ? new Cause.IllegalArgumentError('scheme or key defines no challenge') : Effect.succeed(verifyChallenge);
            const challenge = Base64.encode(yield* this.random.randomBytes(32));
            const { headers } = yield* this.#send(this.#post(url, new TextEncoder().encode('{}'), { 'webhook-challenge': challenge }), yield* this.#id);
            const answer = yield* Effect.fromOption(Headers.get(headers, 'webhook-challenge-response'), () => HttpError.of({ _tag: 'Unsigned' }, 'webhook-challenge-response'));
            yield* Effect.filterOrFail(
                verify(challenge, answer),
                (isValid) => isValid,
                () => HttpError.of({ _tag: 'Mismatch' }, 'webhook-challenge-response'),
            );
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sender };
