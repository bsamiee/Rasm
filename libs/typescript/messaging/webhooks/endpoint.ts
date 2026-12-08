import { HttpSecurityError } from '@rasm/http/errors';
import { type Array, ByteSize, type Cause, Data, DateTime, Duration, Effect, Option, Result, Schema, type SchemaAST, SchemaGetter, SchemaIssue, String } from 'effect';
import { type CryptoError, SecureRandom } from 'effect/crypto';
import type { Headers, HttpClientRequest, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { MIMEType } from 'whatwg-mimetype';

// --- [TYPES] ---------------------------------------------------------------------------

interface Protocol {
    loadKey(input: never): Effect.Effect<{ readonly _tag: 'Signing' | 'Verifying' }, unknown, unknown>;
    sign(keys: Array.NonEmptyReadonlyArray<never>, request: HttpClientRequest.HttpClientRequest, options: { readonly nonce: string }): Effect.Effect<HttpClientRequest.HttpClientRequest, unknown>;
    verify(keys: Array.NonEmptyReadonlyArray<never>, request: HttpServerRequest.HttpServerRequest, tolerance: Duration.Duration): Effect.Effect<{ readonly parameters: { readonly nonce?: string | undefined }; readonly queryAuth?: boolean | undefined }, unknown>;
    readonly challengeResponse?: ((keys: Array.NonEmptyReadonlyArray<never>, headers: Headers.Headers) => Effect.Effect<Option.Option<Headers.Headers>, CryptoError.CryptoError>) | undefined;
    readonly verifyChallengeKeys?: ((keys: Array.NonEmptyReadonlyArray<never>, challenge: string) => Effect.Effect<(response: Headers.Headers) => Effect.Effect<void, HttpSecurityError>, CryptoError.CryptoError | Cause.IllegalArgumentError>) | undefined;
}

interface EndpointFields<P extends Protocol, S extends Schema.Top> {
    readonly protocol: P;
    readonly payload: S;
    readonly tolerance: Duration.Duration;
    readonly maxBodySize: ByteSize.ByteSize;
    readonly contentType: string;
    readonly idPrefix: string;
    readonly eventType: ((event: S['Type']) => string | undefined) | undefined;
    readonly deliveryId: ((event: S['Type']) => string | undefined) | undefined;
    readonly timestamp: ((event: S['Type']) => DateTime.Utc | undefined) | undefined;
    readonly handshake: ((event: S['Type']) => HttpServerResponse.HttpServerResponse | undefined) | undefined;
}

type EndpointOptions<S extends Schema.Top> = { readonly [K in Exclude<keyof EndpointFields<Protocol, S>, 'protocol' | 'payload' | 'maxBodySize'>]?: EndpointFields<Protocol, S>[K] | undefined } & {
    readonly maxBodySize?: ByteSize.Input | undefined;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true });

// --- [MODELS] --------------------------------------------------------------------------

const Settings = Schema.Struct({
    tolerance: Schema.Duration.check(Schema.makeIsGreaterThanOrEqualTo({ order: Duration.Order })(Duration.zero)),
    contentType: Schema.String.check(Schema.makeFilter((value) => MIMEType.parse(value) !== null, { expected: 'an RFC 9110 media type' })),
});

class Endpoint<out P extends Protocol = Protocol, S extends Schema.Top = Schema.Top> extends Data.Class<EndpointFields<P, S>> {
    // --- [CONSTRUCTORS]

    static readonly make = <Proto extends Protocol, Payload extends Schema.Top>({ tolerance = Duration.minutes(5), maxBodySize = ByteSize.mebibytes(1), contentType = 'application/json', idPrefix = 'msg_', ...fields }: EndpointOptions<Payload> & Pick<EndpointFields<Proto, Payload>, 'protocol' | 'payload'>) =>
        Schema.decodeResult(Settings)({ tolerance, contentType }).pipe(
            Result.map(
                (checked) =>
                    new Endpoint<Proto, Payload>({
                        eventType: undefined,
                        deliveryId: undefined,
                        timestamp: undefined,
                        handshake: undefined,
                        ...fields,
                        tolerance: checked.tolerance,
                        maxBodySize: ByteSize.fromInputUnsafe(maxBodySize),
                        contentType: checked.contentType,
                        idPrefix,
                    }),
            ),
            Result.getOrThrow,
        );

    // --- [FRESHNESS]

    static readonly rejectStale = (tolerance: Duration.Duration, subject: string) => (timestamp: Option.Option<DateTime.Utc>) =>
        Effect.flatMap(DateTime.now, (now) =>
            timestamp.pipe(
                Option.map(DateTime.distance(now)),
                Option.map(Duration.abs),
                Option.filter(Duration.isGreaterThan(tolerance)),
                Option.map((skew) => HttpSecurityError.of({ _tag: 'Stale', skew }, subject)),
                Effect.transposeOption,
            ),
        );

    // --- [OPERATIONS]

    readonly #codec = utf8.pipe(Schema.decodeTo(this.payload.pipe(Schema.toCodecJson, Schema.fromJsonString)));
    readonly #essence = Option.fromNullishOr(MIMEType.parse(this.contentType)?.essence);

    with({ tolerance = this.tolerance, maxBodySize = this.maxBodySize, contentType = this.contentType, idPrefix = this.idPrefix, ...callbacks }: EndpointOptions<S>) {
        return Endpoint.make({ ...this, ...callbacks, tolerance, maxBodySize, contentType, idPrefix });
    }

    asCodec(): Schema.Codec<S['Type'], Uint8Array, S['DecodingServices'], S['EncodingServices']> {
        return this.#codec;
    }

    decode(bytes: Uint8Array, options?: SchemaAST.ParseOptions) {
        return Schema.decodeEffect(this.#codec)(bytes, options);
    }

    encode(event: S['Type'], options?: SchemaAST.ParseOptions) {
        return Schema.encodeEffect(this.#codec)(event, options);
    }

    eventTypeOf(event: S['Type']) {
        return Option.filter(Option.fromUndefinedOr(this.eventType?.(event)), String.isNonEmpty);
    }

    deliveryIdOf(event: S['Type']) {
        return Option.filter(Option.fromUndefinedOr(this.deliveryId?.(event)), String.isNonEmpty);
    }

    timestampOf(event: S['Type']) {
        return Option.fromUndefinedOr(this.timestamp?.(event));
    }

    handshakeOf(event: S['Type']) {
        return Option.fromUndefinedOr(this.handshake?.(event));
    }

    matchesContentType(header: string) {
        return Option.exists(this.#essence, (essence) => essence === MIMEType.parse(header)?.essence);
    }

    generateId() {
        return SecureRandom.SecureRandom.pipe(
            Effect.flatMap((random) => random.uuidV7()),
            Effect.map((uuid) => `${this.idPrefix}${uuid}`),
        );
    }

    jsonSchema(options?: Schema.ToJsonSchemaOptions) {
        return Schema.toJsonSchemaDocument(this.payload, options);
    }
}

const utf8 = Schema.Uint8Array.pipe(
    Schema.decodeTo(Schema.String, {
        decode: SchemaGetter.transformEffect((bytes, options) => Effect.try({ try: () => decoder.decode(bytes), catch: () => new SchemaIssue.InvalidValue({ expected: 'UTF-8 byte sequence' }, bytes, options) })),
        encode: SchemaGetter.transform((text) => encoder.encode(text)),
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Endpoint };
