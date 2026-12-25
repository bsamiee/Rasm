import { EgressPolicy } from '@rasm/http/policy/egress';
import { type Array, ByteSize, Cause, Data, type DateTime, Duration, Effect, Function, Option, Predicate, Result, Schema, SchemaGetter, SchemaIssue, SchemaTransformation } from 'effect';
import { type CryptoError, Digest, SecureRandom } from 'effect/crypto';
import { Headers, HttpBody, HttpClient, type HttpClientError, HttpRouter, type HttpServerRequest, type HttpServerResponse, UrlParams } from 'effect/http';
import { MIMEType } from 'whatwg-mimetype';
import { AbuseProtection } from '#/abuse-protection';
import { Receiver } from '#/receiver';
import { Sender } from '#/sender';
import type { SignatureScheme } from '#/signing/signature-scheme';

// --- [VALUES] --------------------------------------------------------------------------

const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true });

// --- [TYPES] ---------------------------------------------------------------------------

interface Definition<S extends Schema.Top, K, R> {
    readonly scheme: SignatureScheme<K, R>;
    readonly payload: S;
    readonly contentType: string;
    readonly binding?:
        | {
              readonly accepts: (headers: Headers.Headers) => boolean;
              readonly decode: (message: { readonly headers: Headers.Headers; readonly body: Uint8Array }) => Result.Result<S['Type'], Schema.SchemaError>;
              readonly encode: (event: S['Type']) => Result.Result<{ readonly headers: Headers.Input; readonly body: Uint8Array }, Schema.SchemaError>;
          }
        | undefined;
    readonly tolerance: Duration.Duration;
    readonly maxBodySize: ByteSize.ByteSize;
    readonly idPrefix: string;
    readonly eventType?: ((event: S['Type'], headers: Headers.Headers) => string | undefined) | undefined;
    readonly deliveryId?: ((event: S['Type'], headers: Headers.Headers) => string | undefined) | undefined;
    readonly timestamp?: ((event: S['Type']) => DateTime.Utc | undefined) | undefined;
    readonly handshake?: ((event: S['Type']) => HttpServerResponse.HttpServerResponse | undefined) | undefined;
}
interface ReceiverOptions<K, E, R, EOpen, ROpen> {
    readonly secrets: Array.NonEmptyReadonlyArray<K> | Effect.Effect<Array.NonEmptyReadonlyArray<K>, EOpen, ROpen> | ((request: HttpServerRequest.HttpServerRequest) => Effect.Effect<Array.NonEmptyReadonlyArray<K>, E, R>);
    readonly requireContentType?: boolean | undefined;
    readonly abuseProtection?: ConstructorParameters<typeof AbuseProtection>[0] | undefined;
}

const Text = Schema.Uint8Array.pipe(
    Schema.decodeTo(Schema.String, { decode: SchemaGetter.transformEffect((bytes, options) => Effect.try({ try: () => decoder.decode(bytes), catch: () => new SchemaIssue.InvalidValue({ expected: 'UTF-8 byte sequence' }, bytes, options) })), encode: SchemaGetter.transform((text) => encoder.encode(text)) }),
);
const Form = Text.pipe(
    Schema.decodeTo(Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.NonEmptyArray(Schema.String)])), SchemaTransformation.transform({ decode: (text: string) => UrlParams.toReadonlyRecord(UrlParams.fromInput(new URLSearchParams(text))), encode: (fields) => UrlParams.toString(fields) })),
);

class Endpoint<S extends Schema.Top = Schema.Top, K = never, out R = unknown> extends Data.Class<Definition<S, K, R>> {
    static readonly make = <Payload extends Schema.Top, Key, Services>({
        contentType = 'application/json',
        tolerance = '5 minutes',
        maxBodySize = '1 MiB',
        idPrefix = 'msg_',
        ...fields
    }: Omit<Definition<Payload, Key, Services>, 'contentType' | 'tolerance' | 'maxBodySize' | 'idPrefix'> & { readonly contentType?: string | undefined; readonly tolerance?: Duration.Input | undefined; readonly maxBodySize?: ByteSize.Input | undefined; readonly idPrefix?: string | undefined }) =>
        new Endpoint<Payload, Key, Services>({
            ...fields,
            contentType,
            tolerance: Result.getOrThrow(Result.liftPredicate(Duration.fromInputUnsafe(tolerance), Predicate.not(Duration.isNegative), () => new Cause.IllegalArgumentError('tolerance must not be negative'))),
            maxBodySize: ByteSize.fromInputUnsafe(maxBodySize),
            idPrefix,
        });

    declare readonly Delivery: Effect.Success<ReturnType<Receiver<S>['verify']>>;

    readonly #mediaType = new MIMEType(this.contentType).essence;

    readonly #codec: Schema.Codec<S['Type'], Uint8Array, S['DecodingServices'], S['EncodingServices']> =
        this.#mediaType === HttpBody.urlParams(UrlParams.empty).contentType ? Form.pipe(Schema.decodeTo(Schema.toCodecStringTree(this.payload))) : Text.pipe(Schema.decodeTo(this.payload.pipe(Schema.toCodecJson, Schema.fromJsonString)));

    readonly #decode = Schema.decodeEffect(this.#codec);
    readonly #encode = Schema.encodeEffect(this.#codec);

    codec() {
        return this.#codec;
    }

    accepts(headers: Headers.Headers): boolean {
        return this.binding?.accepts(headers) ?? Option.exists(Headers.get(headers, 'content-type'), (contentType) => MIMEType.parse(contentType)?.essence === this.#mediaType);
    }

    decode(headers: Headers.Headers, body: Uint8Array): Effect.Effect<S['Type'], Schema.SchemaError, S['DecodingServices']> {
        return this.binding === undefined ? this.#decode(body) : Effect.fromResult(this.binding.decode({ headers, body }));
    }

    encode(event: S['Type']): Effect.Effect<{ readonly headers: Headers.Input; readonly body: Uint8Array }, Schema.SchemaError, S['EncodingServices']> {
        return this.binding === undefined ? Effect.map(this.#encode(event), (body) => ({ headers: { 'content-type': this.contentType }, body })) : Effect.fromResult(this.binding.encode(event));
    }

    // --- [RECEIVING]

    receiver<E = never, RSecrets = never, EOpen = never, ROpen = never>({
        secrets,
        requireContentType = true,
        abuseProtection,
    }: ReceiverOptions<K, E, RSecrets, EOpen, ROpen>): Effect.Effect<Receiver<S, E, RSecrets>, NoInfer<EOpen> | CryptoError.CryptoError | Cause.IllegalArgumentError, NoInfer<ROpen> | R | Digest.Digest> {
        return Effect.gen({ self: this }, function* () {
            const [context, digest] = yield* Effect.all([Effect.context<R>(), Digest.Digest]);
            const loadVerifier = (keys: Array.NonEmptyReadonlyArray<K>) => Effect.provideContext(this.scheme.loadVerifier(keys), context);
            const keySource = Effect.isEffect(secrets) ? yield* secrets : secrets;
            const verifier = Predicate.isFunction(keySource) ? (request: HttpServerRequest.HttpServerRequest) => Effect.flatMap(keySource(request), loadVerifier) : Function.constant(Effect.succeed(yield* loadVerifier(keySource)));
            const protection = abuseProtection && (yield* Effect.fromResult(AbuseProtection.make(abuseProtection)));
            return new Receiver<S, E, RSecrets>({ endpoint: this, verifier, digest, requireContentType, abuseProtection: protection });
        });
    }

    layerReceiver<A, EHandle, RHandle, E = never, RSecrets = never, EOpen = never, ROpen = never>({
        path,
        handle,
        uninterruptible,
        redactedParams,
        ...options
    }: ReceiverOptions<K, E, RSecrets, EOpen, ROpen> & NonNullable<Parameters<typeof HttpRouter.route>[3]> & { readonly path: HttpRouter.PathInput; readonly handle: (delivery: Endpoint<S>['Delivery']) => Effect.Effect<A, EHandle, RHandle> }) {
        return HttpRouter.addAll(Effect.map(this.receiver(options), (receiver) => [HttpRouter.route('*', path, receiver.receive(handle), { uninterruptible, redactedParams })]));
    }

    // --- [SENDING]

    sender<E = never, ROpen = never>({
        secrets,
        egress = EgressPolicy.publicOnly,
        timeout = '30 seconds',
        origin,
    }: {
        readonly secrets: Array.NonEmptyReadonlyArray<K> | Effect.Effect<Array.NonEmptyReadonlyArray<K>, E, ROpen>;
        readonly egress?: EgressPolicy | undefined;
        readonly timeout?: Duration.Input | undefined;
        readonly origin?: string | undefined;
    }): Effect.Effect<Sender<S, K, HttpClientError.HttpClientError | CryptoError.CryptoError | Cause.IllegalArgumentError>, NoInfer<E> | CryptoError.CryptoError | Cause.IllegalArgumentError, NoInfer<ROpen> | R | HttpClient.HttpClient | SecureRandom.SecureRandom> {
        return Effect.gen({ self: this }, function* () {
            const [context, http, random] = yield* Effect.all([Effect.context<R>(), HttpClient.HttpClient, SecureRandom.SecureRandom]);
            const loadSigner = (keys: Array.NonEmptyReadonlyArray<K>) => Effect.provideContext(this.scheme.loadSigner(keys), context);
            yield* Duration.isPositive(Duration.fromInputUnsafe(timeout)) ? Effect.void : new Cause.IllegalArgumentError('timeout must be longer than zero');
            return Sender.make({ endpoint: this, signer: yield* loadSigner(Effect.isEffect(secrets) ? yield* secrets : secrets), loadSigner, http, random, egress, timeout, origin: origin === undefined ? undefined : yield* Effect.fromResult(AbuseProtection.parseOrigin(origin)) });
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Endpoint };
