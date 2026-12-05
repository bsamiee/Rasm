import { type Array, ByteSize, Cause, Data, type DateTime, Duration, Effect, type JsonSchema, Option, Schema, type SchemaAST, SchemaGetter, SchemaIssue, String } from 'effect';
import { type CryptoError, SecureRandom } from 'effect/crypto';
import type { Headers } from 'effect/http';
import type { WebhookError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface WebhookProtocol {
    readonly signatureHeader: string;
    loadKey(input: never): Effect.Effect<{ readonly canSign: boolean }, unknown, unknown>;
    signMessage(
        keys: Array.NonEmptyReadonlyArray<never>,
        input: {
            readonly id: string;
            readonly method: string;
            readonly url: string;
            readonly headers: Headers.Headers;
            readonly body: Uint8Array;
            readonly now: DateTime.Utc;
        },
    ): Effect.Effect<Headers.Headers, unknown>;
    verifyMessage(
        keys: Array.NonEmptyReadonlyArray<never>,
        input: {
            readonly method: string;
            readonly url: string;
            readonly headers: Headers.Headers;
            readonly body: Uint8Array;
            readonly now: DateTime.Utc;
            readonly tolerance: Duration.Duration;
        },
    ): Effect.Effect<{ readonly id: Option.Option<string> }, CryptoError.CryptoError | WebhookError>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true });
const defaultTolerance = Duration.minutes(5);
const defaultMaxBodySize = ByteSize.mebibytes(1);
const mediaTypePattern = /^[!#$%&'*+\-.^_`|~0-9a-z]+\/[!#$%&'*+\-.^_`|~0-9a-z]+$/u;

// --- [MODELS] --------------------------------------------------------------------------

const utf8 = Schema.Uint8Array.pipe(
    Schema.decodeTo(Schema.String, {
        decode: SchemaGetter.transformEffect((bytes, options) => Effect.try({ try: () => decoder.decode(bytes), catch: () => new SchemaIssue.InvalidValue({ expected: 'a valid UTF-8 byte sequence' }, bytes, options) })),
        encode: SchemaGetter.transform((text) => encoder.encode(text)),
    }),
);

class Endpoint<out P extends WebhookProtocol = WebhookProtocol, S extends Schema.Top = Schema.Top> extends Data.Class<{
    readonly protocol: P;
    readonly payload: S;
    readonly tolerance: Duration.Duration;
    readonly maxBodySize: ByteSize.ByteSize;
    readonly contentType: string;
    readonly idPrefix: string;
    readonly eventType: ((event: S['Type']) => string) | undefined;
}> {
    // --- [CONSTRUCTORS]

    static readonly make = <Protocol extends WebhookProtocol, Payload extends Schema.Top>(options: {
        readonly protocol: Protocol;
        readonly payload: Payload;
        readonly tolerance?: Duration.Input | undefined;
        readonly maxBodySize?: ByteSize.Input | undefined;
        readonly contentType?: string | undefined;
        readonly idPrefix?: string | undefined;
        readonly eventType?: ((event: Payload['Type']) => string) | undefined;
    }) => {
        const tolerance = options.tolerance === undefined ? defaultTolerance : Duration.fromInputUnsafe(options.tolerance);
        if (Duration.isLessThan(tolerance, Duration.zero)) {
            throw new Cause.IllegalArgumentError(`tolerance must be non-negative, received ${Duration.format(tolerance)}`);
        }
        const trimmed = options.contentType === undefined ? undefined : String.trim(options.contentType);
        const essence = trimmed === undefined ? 'application/json' : mediaTypeEssence(trimmed);
        if (trimmed !== undefined && !mediaTypePattern.test(essence)) {
            throw new Cause.IllegalArgumentError(`contentType must be a valid media type, received "${options.contentType}"`);
        }
        const semi = trimmed === undefined ? -1 : trimmed.indexOf(';');
        const contentType = trimmed === undefined || semi === -1 ? essence : `${essence}${trimmed.slice(semi)}`;
        return new Endpoint<Protocol, Payload>({
            protocol: options.protocol,
            payload: options.payload,
            tolerance,
            maxBodySize: options.maxBodySize === undefined ? defaultMaxBodySize : ByteSize.fromInputUnsafe(options.maxBodySize),
            contentType,
            idPrefix: options.idPrefix ?? 'msg_',
            eventType: options.eventType,
        });
    };

    // --- [INSTANCE]

    readonly #codec = utf8.pipe(Schema.decodeTo(this.payload.pipe(Schema.toCodecJson, Schema.fromJsonString)));
    readonly #decode = Schema.decodeEffect(this.#codec);
    readonly #encode = Schema.encodeEffect(this.#codec);
    readonly #mediaType = mediaTypeEssence(this.contentType);

    asCodec(): Schema.Codec<S['Type'], Uint8Array, S['DecodingServices'], S['EncodingServices']> {
        return this.#codec;
    }

    decode(bytes: Uint8Array, options?: SchemaAST.ParseOptions): Effect.Effect<S['Type'], Schema.SchemaError, S['DecodingServices']> {
        return this.#decode(bytes, options);
    }

    encode(event: S['Type'], options?: SchemaAST.ParseOptions): Effect.Effect<Uint8Array, Schema.SchemaError, S['EncodingServices']> {
        return this.#encode(event, options);
    }

    eventTypeOf(event: S['Type']): Option.Option<string> {
        return this.eventType === undefined ? Option.none() : Option.some(this.eventType(event));
    }

    matchesContentType(header: string): boolean {
        return mediaTypeEssence(header) === this.#mediaType;
    }

    generateId(): Effect.Effect<string, never, SecureRandom.SecureRandom> {
        return Effect.flatMap(SecureRandom.SecureRandom, (random) => Effect.map(random.uuidV7(), (uuid) => `${this.idPrefix}${uuid}`));
    }

    jsonSchema(options?: Schema.ToJsonSchemaOptions): JsonSchema.Document<'draft-2020-12'> {
        return Schema.toJsonSchemaDocument(this.payload, options);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const mediaTypeEssence = (value: string): string => {
    const semi = value.indexOf(';');
    return String.toLowerCase(String.trim(semi === -1 ? value : value.slice(0, semi)));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Endpoint };
