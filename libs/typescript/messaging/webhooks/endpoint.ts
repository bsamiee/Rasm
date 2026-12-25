import { EgressPolicy } from '@rasm/http/policy/egress';
import { type Array, ByteSize, type Cause, Data, type DateTime, Duration, Effect, Function, Predicate, Schema, SchemaGetter, SchemaIssue, SchemaTransformation } from 'effect';
import { type CryptoError, Digest, SecureRandom } from 'effect/crypto';
import { type Headers, HttpClient, type HttpClientError, HttpRouter, type HttpServerRequest, type HttpServerResponse, UrlParams } from 'effect/http';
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
    readonly tolerance: Duration.Duration;
    readonly maxBodySize: ByteSize.ByteSize;
    readonly idPrefix: string;
    readonly eventType?: ((event: S['Type'], headers: Headers.Headers) => string | undefined) | undefined;
    readonly deliveryId?: ((event: S['Type'], headers: Headers.Headers) => string | undefined) | undefined;
    readonly timestamp?: ((event: S['Type']) => DateTime.Utc | undefined) | undefined;
    readonly handshake?: ((event: S['Type']) => HttpServerResponse.HttpServerResponse | undefined) | undefined;
}
interface ReceiverOptions<K, E, R> {
    readonly secrets: Array.NonEmptyReadonlyArray<K> | ((request: HttpServerRequest.HttpServerRequest) => Effect.Effect<Array.NonEmptyReadonlyArray<K>, E, R>);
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
        new Endpoint<Payload, Key, Services>({ ...fields, contentType, tolerance: Duration.fromInputUnsafe(tolerance), maxBodySize: ByteSize.fromInputUnsafe(maxBodySize), idPrefix });

    readonly #codec: Schema.Codec<S['Type'], Uint8Array, S['DecodingServices'], S['EncodingServices']> =
        new MIMEType(this.contentType).essence === 'application/x-www-form-urlencoded' ? Form.pipe(Schema.decodeTo(Schema.toCodecStringTree(this.payload))) : Text.pipe(Schema.decodeTo(this.payload.pipe(Schema.toCodecJson, Schema.fromJsonString)));

    codec() {
        return this.#codec;
    }

    // --- [RECEIVING]

    receiver<E = never, RSecrets = never>({ secrets, requireContentType = true, abuseProtection }: ReceiverOptions<K, E, RSecrets>): Effect.Effect<Receiver<S, E, RSecrets>, CryptoError.CryptoError, R | Digest.Digest> {
        return Effect.gen({ self: this }, function* () {
            const [context, digest] = yield* Effect.all([Effect.context<R>(), Digest.Digest]);
            const load = (keys: Array.NonEmptyReadonlyArray<K>) => Effect.provideContext(this.scheme.loadVerifier(keys), context);
            const verifier = Predicate.isFunction(secrets) ? (request: HttpServerRequest.HttpServerRequest) => Effect.flatMap(secrets(request), load) : Function.constant(Effect.succeed(yield* load(secrets)));
            return new Receiver<S, E, RSecrets>({ endpoint: this, verifier, digest, requireContentType, abuseProtection: abuseProtection && new AbuseProtection(abuseProtection) });
        });
    }

    layerReceiver<A, EHandle, RHandle, E = never, RSecrets = never>({
        path,
        handle,
        uninterruptible,
        redactedParams,
        ...options
    }: ReceiverOptions<K, E, RSecrets> & NonNullable<Parameters<typeof HttpRouter.route>[3]> & { readonly path: HttpRouter.PathInput; readonly handle: (delivery: Effect.Success<ReturnType<Receiver<S>['verify']>>) => Effect.Effect<A, EHandle, RHandle> }) {
        return HttpRouter.addAll(Effect.map(this.receiver(options), (receiver) => [HttpRouter.route('*', path, receiver.receive(handle), { uninterruptible, redactedParams })]));
    }

    // --- [SENDING]

    sender({
        secrets,
        egress = EgressPolicy.publicOnly,
        timeout = '30 seconds',
        origin,
    }: {
        readonly secrets: Array.NonEmptyReadonlyArray<K>;
        readonly egress?: EgressPolicy | undefined;
        readonly timeout?: Duration.Input | undefined;
        readonly origin?: string | undefined;
    }): Effect.Effect<Sender<S, K, HttpClientError.HttpClientError | CryptoError.CryptoError | Cause.IllegalArgumentError>, CryptoError.CryptoError | Cause.IllegalArgumentError, R | HttpClient.HttpClient | SecureRandom.SecureRandom> {
        return Effect.gen({ self: this }, function* () {
            const [context, http, random] = yield* Effect.all([Effect.context<R>(), HttpClient.HttpClient, SecureRandom.SecureRandom]);
            const loadSigner = (keys: Array.NonEmptyReadonlyArray<K>) => Effect.provideContext(this.scheme.loadSigner(keys), context);
            return Sender.make({ endpoint: this, signer: yield* loadSigner(secrets), loadSigner, http, random, egress, timeout, origin: origin === undefined ? undefined : yield* Effect.fromResult(AbuseProtection.parseOrigin(origin)) });
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Endpoint };
