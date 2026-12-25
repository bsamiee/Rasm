import { ATTR_MESSAGING_MESSAGE_ID, ATTR_MESSAGING_OPERATION_NAME, ATTR_MESSAGING_SYSTEM_NAME, MESSAGING_OPERATION_TYPE_VALUE_SEND, METRIC_MESSAGING_CLIENT_OPERATION_DURATION, METRIC_MESSAGING_CLIENT_SENT_MESSAGES } from '@opentelemetry/semantic-conventions/incubating';
import { HttpError } from '@rasm/http/errors';
import type { EgressPolicy } from '@rasm/http/policy/egress';
import { OperationMetrics } from '@rasm/telemetry/metrics/operation';
import { type Array, Cause, Context, type Duration, Effect, type Result, type Schema } from 'effect';
import type { CryptoError, SecureRandom } from 'effect/crypto';
import { Base64 } from 'effect/encoding';
import { Headers, HttpBody, HttpClient, type HttpClientError, HttpClientRequest, type HttpClientResponse } from 'effect/http';
import { AbuseProtection } from '#/abuse-protection';
import type { Endpoint } from '#/endpoint';
import type { WebhookError } from '#/errors';
import type { SignatureScheme } from '#/signing/signature-scheme';

// --- [TYPES] ---------------------------------------------------------------------------

type Signer = Effect.Success<ReturnType<SignatureScheme['loadSigner']>>;
type SigningError = Effect.Error<ReturnType<Signer['sign']>>;

interface Destination<K> {
    readonly url: string | URL;
    readonly secrets?: Array.NonEmptyReadonlyArray<K> | undefined;
    readonly headers?: Headers.Input | undefined;
    readonly egress?: EgressPolicy | undefined;
    readonly timeout?: Duration.Input | undefined;
}
interface Outgoing<A> {
    readonly id?: string | undefined;
    readonly event: A;
    readonly headers?: Headers.Input | undefined;
}
interface Message {
    readonly id: string;
    readonly body: Uint8Array;
    readonly headers: Headers.Headers;
}
interface Policy<S extends Schema.Top, K> {
    readonly endpoint: Endpoint<S>;
    readonly signer: Signer;
    readonly loadSigner: (secrets: Array.NonEmptyReadonlyArray<K>) => Effect.Effect<Signer, CryptoError.CryptoError>;
    readonly http: HttpClient.HttpClient;
    readonly random: SecureRandom.SecureRandom['Service'];
    readonly egress: EgressPolicy;
    readonly timeout: Duration.Input;
    readonly origin: string | undefined;
}

const CurrentAttempt = Context.Reference('@rasm/webhooks/sender/CurrentAttempt', {
    defaultValue: () => HttpClient.makeWith((): Effect.Effect<HttpClientResponse.HttpClientResponse, HttpClientError.HttpClientError | SigningError> => Effect.die(new Cause.IllegalArgumentError('the client of a sender sends its deliveries alone')), Effect.succeed),
});

class Sender<S extends Schema.Top = Schema.Top, K = never, E = never, R = never> {
    static readonly metrics = new OperationMetrics({
        name: METRIC_MESSAGING_CLIENT_OPERATION_DURATION,
        boundaries: { min: '5 millis', max: '10 seconds' },
        count: { name: METRIC_MESSAGING_CLIENT_SENT_MESSAGES, unit: '{message}' },
        attributes: { [ATTR_MESSAGING_SYSTEM_NAME]: 'webhook', [ATTR_MESSAGING_OPERATION_NAME]: MESSAGING_OPERATION_TYPE_VALUE_SEND },
    });

    static readonly make = <Payload extends Schema.Top, Key>(policy: Policy<Payload, Key>) =>
        new Sender<Payload, Key, HttpClientError.HttpClientError | SigningError>(
            policy,
            HttpClient.makeWith((request: Effect.Effect<HttpClientRequest.HttpClientRequest>) => Effect.flatMap(Effect.all([CurrentAttempt, request]), ([attempt, outgoing]) => attempt.execute(outgoing)), Effect.succeed),
        );

    readonly #policy: Policy<S, K>;
    readonly #client: HttpClient.HttpClient.With<E, R>;

    private constructor(policy: Policy<S, K>, client: HttpClient.HttpClient.With<E, R>) {
        this.#policy = policy;
        this.#client = client;
    }

    transformClient<E2, R2>(transform: (client: HttpClient.HttpClient.With<E, R>) => HttpClient.HttpClient.With<E2, R2>): Sender<S, K, E2, R2> {
        return new Sender(this.#policy, transform(this.#client));
    }

    // --- [DELIVERY]

    generateId(): Effect.Effect<string, CryptoError.CryptoError> {
        const { endpoint, random } = this.#policy;
        return Effect.map(random.uuidV7(), (uuid) => `${endpoint.idPrefix}${uuid}`);
    }

    sign(request: HttpClientRequest.HttpClientRequest, id: string): Effect.Effect<HttpClientRequest.HttpClientRequest, SigningError> {
        return this.#policy.signer.sign(request, { nonce: id });
    }

    request(destination: Destination<K>, outgoing: Outgoing<S['Type']>): Effect.Effect<HttpClientRequest.HttpClientRequest, SigningError | Schema.SchemaError, S['EncodingServices']> {
        return Effect.gen({ self: this }, function* () {
            const [{ sign }, message] = yield* Effect.all([this.#signer(destination), this.#message(outgoing)]);
            return yield* sign(this.#post(destination, message), { nonce: message.id });
        });
    }

    deliver(destination: Destination<K>, outgoing: Outgoing<S['Type']>): Effect.Effect<HttpClientResponse.HttpClientResponse, E | CryptoError.CryptoError | Schema.SchemaError, R | S['EncodingServices']> {
        return this.#deliver(destination, this.#message(outgoing));
    }

    fanOut<Sub extends Destination<K> & { readonly eventTypes?: readonly string[] | undefined }>(
        subscribers: readonly Sub[],
        outgoing: Outgoing<S['Type']>,
        { concurrency = 8 }: { readonly concurrency?: number | 'unbounded' | undefined } = {},
    ): Effect.Effect<{ readonly id: string; readonly outcomes: readonly { readonly subscriber: Sub; readonly outcome: Result.Result<HttpClientResponse.HttpClientResponse, E | CryptoError.CryptoError> }[] }, CryptoError.CryptoError | Schema.SchemaError, R | S['EncodingServices']> {
        const type = this.#policy.endpoint.eventType?.(outgoing.event, Headers.fromInput(outgoing.headers));
        const matchingSubscribers = subscribers.filter(({ eventTypes }) => eventTypes?.some((name) => name === type) ?? true);
        return Effect.flatMap(this.#message(outgoing), (message) =>
            Effect.forEach(
                matchingSubscribers,
                (subscriber) =>
                    this.#deliver(subscriber, Effect.succeed(message)).pipe(
                        Effect.result,
                        Effect.map((outcome) => ({ subscriber, outcome })),
                    ),
                { concurrency },
            ).pipe(Effect.map((outcomes) => ({ id: message.id, outcomes }))),
        );
    }

    #signer({ secrets }: Destination<K>) {
        return secrets === undefined ? Effect.succeed(this.#policy.signer) : this.#policy.loadSigner(secrets);
    }

    #message({ id, event, headers }: Outgoing<S['Type']>) {
        return Effect.all({ id: id === undefined ? this.generateId() : Effect.succeed(id), content: this.#policy.endpoint.encode(event) }).pipe(Effect.map((message) => ({ id: message.id, body: message.content.body, headers: Headers.merge(Headers.fromInput(headers), Headers.fromInput(message.content.headers)) })));
    }

    #post({ url, headers }: Destination<K>, message: Pick<Message, 'body' | 'headers'>) {
        const { origin } = this.#policy;
        return HttpClientRequest.post(url, { headers: { ...message.headers, ...Headers.fromInput(headers), 'webhook-request-origin': origin }, body: HttpBody.uint8Array(message.body, message.headers['content-type']) });
    }

    #deliver<EMessage, RMessage>(destination: Destination<K>, encodeMessage: Effect.Effect<Message, EMessage, RMessage>) {
        return Effect.gen({ self: this }, function* () {
            const message = yield* encodeMessage;
            yield* Effect.annotateCurrentSpan(ATTR_MESSAGING_MESSAGE_ID, message.id);
            const { sign } = yield* this.#signer(destination);
            return yield* this.#exchange(this.#post(destination, message), destination, (request) => sign(request, { nonce: message.id }));
        }).pipe((delivery) => Sender.metrics.measure(delivery), Effect.withSpan('Sender.deliver', { attributes: Sender.metrics.attributes, kind: 'producer' }, { captureStackTrace: false }));
    }

    #exchange(request: HttpClientRequest.HttpClientRequest, { egress = this.#policy.egress, timeout = this.#policy.timeout }: Destination<K>, sign: (request: HttpClientRequest.HttpClientRequest) => Effect.Effect<HttpClientRequest.HttpClientRequest, SigningError>) {
        const { http } = this.#policy;
        const signing = HttpClient.makeWith((outgoing: Effect.Effect<HttpClientRequest.HttpClientRequest>) => outgoing.pipe(Effect.flatMap(sign), Effect.flatMap(http.execute)), Effect.succeed);
        return Effect.provideService(this.#client.execute(request), CurrentAttempt, egress.client(signing).pipe(HttpClient.timeout(timeout), HttpClient.filterStatusOk));
    }

    // --- [AGREEMENT]

    requestValidation(destination: Destination<K>, { rate, callback }: { readonly rate?: number | undefined; readonly callback?: URL | undefined } = {}): Effect.Effect<Result.Result.Success<ReturnType<typeof AbuseProtection.accept>>, E | WebhookError | Cause.IllegalArgumentError, R> {
        return Effect.gen({ self: this }, function* () {
            const { origin } = this.#policy;
            const requestOrigin = yield* origin === undefined ? new Cause.IllegalArgumentError('a validation request names its origin') : Effect.succeed(origin);
            yield* rate === undefined ? Effect.void : Effect.fromResult(AbuseProtection.checkRate(rate));
            const validationHeaders = { ...Headers.fromInput(destination.headers), 'webhook-request-origin': requestOrigin, 'webhook-request-rate': rate?.toString(), 'webhook-request-callback': callback?.href };
            const { headers } = yield* this.#exchange(HttpClientRequest.options(destination.url, { headers: validationHeaders }), destination, Effect.succeed);
            return yield* Effect.fromResult(AbuseProtection.accept(headers, { origin: requestOrigin, rate }));
        });
    }

    verifyEndpoint(destination: Destination<K>): Effect.Effect<void, E | HttpError | CryptoError.CryptoError | Cause.IllegalArgumentError, R> {
        return Effect.gen({ self: this }, function* () {
            const { sign, verifyChallenge } = yield* this.#signer(destination);
            const verify = yield* verifyChallenge === undefined ? new Cause.IllegalArgumentError('scheme or key defines no challenge') : Effect.succeed(verifyChallenge);
            const [nonce, challenge] = yield* Effect.all([this.generateId(), Effect.map(this.#policy.random.randomBytes(32), Base64.encode)]);
            const request = this.#post(destination, { body: new TextEncoder().encode('{}'), headers: Headers.fromInput({ 'content-type': 'application/json', 'webhook-challenge': challenge }) });
            const { headers } = yield* this.#exchange(request, destination, (outgoing) => sign(outgoing, { nonce }));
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
