import { type Array, ByteSize, Cause, Data, type DateTime, Duration, Effect, Option, Schema, type SchemaAST, SchemaGetter, SchemaIssue, String } from 'effect';
import { type CryptoError, SecureRandom } from 'effect/crypto';
import type { Headers, HttpServerResponse } from 'effect/http';
import type { WebhookError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface MessageInput {
    readonly method: string;
    readonly url: string;
    readonly headers: Headers.Headers;
    readonly body: Uint8Array;
    readonly now: DateTime.Utc;
}

interface WebhookProtocol {
    readonly signatureHeader: string;
    loadKey(input: never): Effect.Effect<{ readonly canSign: boolean }, unknown, unknown>;
    signMessage(keys: Array.NonEmptyReadonlyArray<never>, input: MessageInput & { readonly id: string }): Effect.Effect<Headers.Headers, unknown>;
    verifyMessage(keys: Array.NonEmptyReadonlyArray<never>, input: MessageInput & { readonly tolerance: Duration.Duration }): Effect.Effect<{ readonly id: Option.Option<string>; readonly queryAuth?: boolean | undefined }, CryptoError.CryptoError | WebhookError>;
    readonly challengeResponse?: ((keys: Array.NonEmptyReadonlyArray<never>, headers: Headers.Headers) => Effect.Effect<Option.Option<Headers.Headers>, CryptoError.CryptoError>) | undefined;
    readonly verifyChallengeKeys?: ((keys: Array.NonEmptyReadonlyArray<never>, challenge: string, header: string) => Effect.Effect<void, CryptoError.CryptoError | Cause.IllegalArgumentError | WebhookError>) | undefined;
}

interface EndpointFields<P extends WebhookProtocol, S extends Schema.Top> {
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

type EndpointOptions<S extends Schema.Top> = {
    readonly [K in Exclude<keyof EndpointFields<WebhookProtocol, S>, 'protocol' | 'payload' | 'tolerance' | 'maxBodySize'>]?: EndpointFields<WebhookProtocol, S>[K] | undefined;
} & {
    readonly tolerance?: Duration.Input | undefined;
    readonly maxBodySize?: ByteSize.Input | undefined;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true });
const mediaTypePattern = /^[!#$%&'*+\-.^_`|~0-9a-z]+\/[!#$%&'*+\-.^_`|~0-9a-z]+$/u;

// --- [MODELS] --------------------------------------------------------------------------

const utf8 = Schema.Uint8Array.pipe(
    Schema.decodeTo(Schema.String, {
        decode: SchemaGetter.transformEffect((bytes, options) => Effect.try({ try: () => decoder.decode(bytes), catch: () => new SchemaIssue.InvalidValue({ expected: 'a valid UTF-8 byte sequence' }, bytes, options) })),
        encode: SchemaGetter.transform((text) => encoder.encode(text)),
    }),
);

class Endpoint<out P extends WebhookProtocol = WebhookProtocol, S extends Schema.Top = Schema.Top> extends Data.Class<EndpointFields<P, S>> {
    // --- [CONSTRUCTORS]

    static readonly make = <Protocol extends WebhookProtocol, Payload extends Schema.Top>(options: EndpointOptions<Payload> & Pick<EndpointFields<Protocol, Payload>, 'protocol' | 'payload'>) => {
        const tolerance = options.tolerance === undefined ? Duration.minutes(5) : Duration.fromInputUnsafe(options.tolerance);
        if (Duration.isLessThan(tolerance, Duration.zero)) {
            throw new Cause.IllegalArgumentError(`tolerance must be non-negative, received ${Duration.format(tolerance)}`);
        }
        const trimmed = String.trim(options.contentType ?? 'application/json');
        const essence = mediaTypeEssence(trimmed);
        if (!mediaTypePattern.test(essence)) {
            throw new Cause.IllegalArgumentError(`contentType must be a valid media type, received "${options.contentType}"`);
        }
        const semi = trimmed.indexOf(';');
        const contentType = semi === -1 ? essence : `${essence}${trimmed.slice(semi)}`;
        const maxBodySize = options.maxBodySize === undefined ? ByteSize.mebibytes(1) : ByteSize.fromInputUnsafe(options.maxBodySize);
        const { protocol, payload, idPrefix = 'msg_', eventType, deliveryId, timestamp, handshake } = options;
        return new Endpoint<Protocol, Payload>({ protocol, payload, tolerance, maxBodySize, contentType, idPrefix, eventType, deliveryId, timestamp, handshake });
    };

    // --- [INSTANCE]

    readonly #codec = utf8.pipe(Schema.decodeTo(this.payload.pipe(Schema.toCodecJson, Schema.fromJsonString)));
    readonly #decode = Schema.decodeEffect(this.#codec);
    readonly #encode = Schema.encodeEffect(this.#codec);
    readonly #mediaType = mediaTypeEssence(this.contentType);

    with(overrides: EndpointOptions<S>) {
        const { tolerance, maxBodySize, contentType, idPrefix, ...callbacks } = overrides;
        return Endpoint.make({
            ...this,
            ...callbacks,
            tolerance: tolerance ?? this.tolerance,
            maxBodySize: maxBodySize === undefined ? this.maxBodySize : ByteSize.fromInputUnsafe(maxBodySize),
            contentType: contentType ?? this.contentType,
            idPrefix: idPrefix ?? this.idPrefix,
        });
    }

    asCodec(): Schema.Codec<S['Type'], Uint8Array, S['DecodingServices'], S['EncodingServices']> {
        return this.#codec;
    }

    decode(bytes: Uint8Array, options?: SchemaAST.ParseOptions) {
        return this.#decode(bytes, options);
    }

    encode(event: S['Type'], options?: SchemaAST.ParseOptions) {
        return this.#encode(event, options);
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
        return mediaTypeEssence(header) === this.#mediaType;
    }

    generateId() {
        return Effect.serviceOption(SecureRandom.SecureRandom).pipe(
            Effect.flatMap(Option.match({ onSome: (service) => service.uuidV7(), onNone: () => Effect.sync(() => SecureRandom.uuidV7Unsafe()) })),
            Effect.map((uuid) => `${this.idPrefix}${uuid}`),
        );
    }

    jsonSchema(options?: Schema.ToJsonSchemaOptions) {
        return Schema.toJsonSchemaDocument(this.payload, options);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const mediaTypeEssence = (value: string) => String.toLowerCase(String.trim(String.split(value, ';')[0]));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Endpoint };
