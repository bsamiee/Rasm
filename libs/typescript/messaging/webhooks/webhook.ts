import { Array, type Cause, DateTime, Duration, Effect, Option, type Redacted, type Schedule, Schema, SchemaGetter, SchemaIssue } from 'effect';
import { type CryptoError, Digest } from 'effect/crypto';
import { type Headers, HttpClient, type HttpClientError, HttpClientRequest, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { PersistedQueue } from 'effect/persistence';
import { WebhookError } from '#/error';
import type { Scheme } from '#/scheme';

// --- [TYPES] ---------------------------------------------------------------------------

interface Delivery<A> {
    readonly id: string;
    readonly event: A;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true });

// --- [MODELS] --------------------------------------------------------------------------

const utf8 = Schema.Uint8Array.pipe(
    Schema.decodeTo(Schema.String, {
        decode: SchemaGetter.transformEffect((bytes, options) => Effect.try({ try: () => decoder.decode(bytes), catch: () => new SchemaIssue.InvalidValue({ expected: 'a valid UTF-8 byte sequence' }, bytes, options) })),
        encode: SchemaGetter.transform((text) => encoder.encode(text)),
    }),
);

// --- [SERVICES] ------------------------------------------------------------------------

class Webhook<S extends Schema.Top, ESign = CryptoError.CryptoError | Cause.IllegalArgumentError> {
    // --- [CONSTRUCTION]

    static readonly make = Effect.fn('Webhook.make')(function* <Payload extends Schema.Top, ESecret, EKey, R>({
        scheme,
        payload,
        secrets,
        tolerance = '5 minutes',
    }: {
        readonly scheme: Scheme<ESecret, EKey, R>;
        readonly payload: Payload;
        readonly secrets: Array.NonEmptyReadonlyArray<Redacted.Redacted>;
        readonly tolerance?: Duration.Input | undefined;
    }) {
        const [keys, digest] = yield* Effect.all([Effect.forEach(secrets, (secret) => scheme.loadKey(secret)), Digest.Digest]);
        return new Webhook(scheme, payload, Duration.fromInputUnsafe(tolerance), keys, digest);
    });

    readonly #scheme: Scheme<unknown, ESign, unknown>;
    readonly #payload: S;
    readonly #tolerance: Duration.Duration;
    readonly #keys: readonly Effect.Success<ReturnType<Scheme<unknown, ESign, unknown>['loadKey']>>[];
    readonly #digest: Effect.Success<typeof Digest.Digest>;
    readonly #codec: Schema.Codec<S['Type'], Uint8Array, S['DecodingServices'], S['EncodingServices']>;

    private constructor(scheme: Scheme<unknown, ESign, unknown>, payload: S, tolerance: Duration.Duration, keys: readonly Effect.Success<ReturnType<Scheme<unknown, ESign, unknown>['loadKey']>>[], digest: Effect.Success<typeof Digest.Digest>) {
        this.#scheme = scheme;
        this.#payload = payload;
        this.#tolerance = tolerance;
        this.#keys = keys;
        this.#digest = digest;
        this.#codec = utf8.pipe(Schema.decodeTo(payload.pipe(Schema.toCodecJson, Schema.fromJsonString)));
    }

    // --- [INBOUND]

    readonly verify = Effect.fn('Webhook.verify')({ self: this }, function* (this: Webhook<S, ESign>, headers: Headers.Headers, body: Uint8Array): Effect.fn.Return<Delivery<S['Type']>, CryptoError.CryptoError | Schema.SchemaError | WebhookError, S['DecodingServices']> {
        const [parsed, now] = yield* Effect.all([Effect.fromResult(this.#scheme.parse(headers, body)), DateTime.now]);
        const candidates = Array.filter(Array.cartesian(this.#keys, parsed.signatures), ([key, { label }]) => key.label === label);
        const matched = yield* Effect.findFirst(candidates, ([key, { bytes }]) => key.verify(bytes, parsed.content));
        yield* Effect.fromOption(matched, WebhookError.of({ _tag: 'Mismatch' }, this.#scheme.signatureHeader));
        yield* parsed.timestamp.pipe(
            Option.map((signed) => Duration.abs(DateTime.distance(now, signed))),
            Option.filter(Duration.isGreaterThan(this.#tolerance)),
            Option.map((skew) => WebhookError.of({ _tag: 'Stale', skew }, this.#scheme.signatureHeader)()),
            Effect.transposeOption,
        );
        const event = yield* Schema.decodeEffect(this.#codec)(body);
        const id = yield* Option.match(parsed.id, { onSome: Effect.succeed, onNone: () => this.#digest.digestHex(Digest.sha256, body) });
        return { id, event };
    });

    receive<E, R>(accept: (delivery: Delivery<S['Type']>) => Effect.Effect<unknown, E, R>) {
        return Effect.gen({ self: this }, function* () {
            const incoming = yield* HttpServerRequest.HttpServerRequest;
            yield* accept(yield* this.verify(incoming.headers, new Uint8Array(yield* incoming.arrayBuffer)));
            return HttpServerResponse.empty();
        });
    }

    // --- [OUTBOUND]

    sign(id: string, body: Uint8Array) {
        return Effect.gen({ self: this }, function* () {
            const timestamp = yield* DateTime.now;
            const content = this.#scheme.signingInput(id, timestamp, body);
            const raw = yield* Effect.forEach(this.#keys, (key) => key.sign(content));
            return this.#scheme.formatHeaders(
                id,
                timestamp,
                Array.zipWith(this.#keys, raw, ({ label }, bytes) => ({ label, bytes })),
            );
        });
    }

    request(url: string | URL, { id, event }: Delivery<S['Type']>) {
        return Effect.gen({ self: this }, function* () {
            const body = yield* Schema.encodeEffect(this.#codec)(event);
            return yield* this.#signRequest(HttpClientRequest.post(url).pipe(HttpClientRequest.bodyUint8Array(body, 'application/json')), id, body);
        });
    }

    deliver<B = never, ES = never, R = never>(url: string | URL, { id, event }: Delivery<S['Type']>, schedule?: Schedule.Schedule<B, HttpClientError.HttpClientError, ES, R>) {
        return Effect.gen({ self: this }, function* () {
            const [client, body] = yield* Effect.all([HttpClient.HttpClient, Schema.encodeEffect(this.#codec)(event)]);
            const outgoing = HttpClientRequest.post(url).pipe(HttpClientRequest.bodyUint8Array(body, 'application/json'));
            const sign = HttpClient.mapRequestEffect((request) => this.#signRequest(request, id, body));
            const filtered = HttpClient.filterStatusOk(client);
            return yield* schedule === undefined ? sign(filtered).execute(outgoing) : sign(HttpClient.retryTransient(filtered, { retryOn: 'errors-only', schedule })).execute(outgoing);
        });
    }

    #signRequest(outgoing: HttpClientRequest.HttpClientRequest, id: string, body: Uint8Array) {
        return Effect.map(this.sign(id, body), (headers) => HttpClientRequest.setHeaders(outgoing, headers));
    }

    // --- [QUEUE]

    queue<E, R>(options: Omit<Parameters<typeof PersistedQueue.make>[0], 'schema'>, handle: (delivery: Delivery<S['Type']>, attempts: number) => Effect.Effect<unknown, E, R>) {
        return Effect.gen({ self: this }, function* () {
            const queue = yield* PersistedQueue.make({ ...options, schema: this.#payload });
            yield* queue.take((event, { id, attempts }) => handle({ id, event }, attempts)).pipe(Effect.ignoreCause({ log: 'Warn', message: `${options.name}: webhook queue work failed` }), Effect.forever, Effect.forkScoped);
            return ({ id, event }: Delivery<S['Type']>, offer?: Omit<NonNullable<Parameters<PersistedQueue.PersistedQueue<never>['offer']>[1]>, 'id'>) => queue.offer(event, { ...offer, id });
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Webhook };
