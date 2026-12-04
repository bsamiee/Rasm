import { ByteSize, Cause, Data, type DateTime, Duration, Effect, type JsonSchema, Option, Schema, type SchemaAST, SchemaGetter, SchemaIssue, String } from 'effect';
import { type CryptoError, SecureRandom } from 'effect/crypto';
import type { Headers } from 'effect/http';
import type { WebhookError } from '#/error';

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
const jsonBytes = utf8.pipe(Schema.decodeTo(Schema.fromJsonString(Schema.Unknown)));
const decodeJsonBytes = Schema.decodeEffect(jsonBytes);
const encodeJsonBytes = Schema.encodeEffect(jsonBytes);

class Endpoint<
    out P extends {
        readonly signatureHeader: string;
        loadKey(input: never): Effect.Effect<{ readonly canSign: boolean }, unknown, unknown>;
        signMessage(
            keys: readonly never[],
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
            keys: readonly never[],
            input: {
                readonly method: string;
                readonly url: string;
                readonly headers: Headers.Headers;
                readonly body: Uint8Array;
                readonly now: DateTime.Utc;
                readonly tolerance: Duration.Duration;
            },
        ): Effect.Effect<{ readonly id: Option.Option<string> }, CryptoError.CryptoError | WebhookError>;
    } = {
        readonly signatureHeader: string;
        loadKey(input: never): Effect.Effect<{ readonly canSign: boolean }, unknown, unknown>;
        signMessage(
            keys: readonly never[],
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
            keys: readonly never[],
            input: {
                readonly method: string;
                readonly url: string;
                readonly headers: Headers.Headers;
                readonly body: Uint8Array;
                readonly now: DateTime.Utc;
                readonly tolerance: Duration.Duration;
            },
        ): Effect.Effect<{ readonly id: Option.Option<string> }, CryptoError.CryptoError | WebhookError>;
    },
    S extends Schema.Top = Schema.Top,
> extends Data.Class<{
    readonly protocol: P;
    readonly payload: S;
    readonly tolerance: Duration.Duration;
    readonly maxBodySize: ByteSize.ByteSize;
    readonly contentType: string;
    readonly idPrefix: string;
    readonly eventType: ((event: S['Type']) => string) | undefined;
}> {
    static readonly make = <Protocol extends Endpoint['protocol'], Payload extends Schema.Top>(options: {
        readonly protocol: Protocol;
        readonly payload: Payload;
        readonly tolerance?: Duration.Input;
        readonly maxBodySize?: ByteSize.Input;
        readonly contentType?: string;
        readonly idPrefix?: string;
        readonly eventType?: (event: Payload['Type']) => string;
    }) => {
        const tolerance = options.tolerance === undefined ? defaultTolerance : Duration.fromInputUnsafe(options.tolerance);
        if (Duration.isLessThan(tolerance, Duration.zero)) {
            throw new Cause.IllegalArgumentError(`tolerance must be non-negative, received ${Duration.format(tolerance)}`);
        }
        return new Endpoint<Protocol, Payload>({
            protocol: options.protocol,
            payload: options.payload,
            tolerance,
            maxBodySize: options.maxBodySize === undefined ? defaultMaxBodySize : ByteSize.fromInputUnsafe(options.maxBodySize),
            contentType: options.contentType === undefined ? 'application/json' : normalizeContentType(options.contentType),
            idPrefix: options.idPrefix ?? 'msg_',
            eventType: options.eventType,
        });
    };

    asCodec(): Schema.Codec<S['Type'], Uint8Array, S['DecodingServices'], S['EncodingServices']> {
        return utf8.pipe(Schema.decodeTo(this.payload.pipe(Schema.toCodecJson, Schema.fromJsonString)));
    }

    decode(bytes: Uint8Array, options?: SchemaAST.ParseOptions): Effect.Effect<S['Type'], Schema.SchemaError, S['DecodingServices']> {
        return Effect.flatMap(decodeJsonBytes(bytes, options), (parsed) => Schema.decodeUnknownEffect(Schema.toCodecJson(this.payload))(parsed, options));
    }

    encode(event: S['Type'], options?: SchemaAST.ParseOptions): Effect.Effect<Uint8Array, Schema.SchemaError, S['EncodingServices']> {
        return Effect.flatMap(Schema.encodeEffect(Schema.toCodecJson(this.payload))(event, options), (encoded) => encodeJsonBytes(encoded, options));
    }

    eventTypeOf(event: S['Type']): Option.Option<string> {
        return Option.map(Option.fromUndefinedOr(this.eventType), (resolve) => resolve(event));
    }

    matchesContentType(header: string): boolean {
        return mediaTypeEssence(header) === mediaTypeEssence(this.contentType);
    }

    generateId(): Effect.Effect<string, never, SecureRandom.SecureRandom> {
        return Effect.gen({ self: this }, function* () {
            const random = yield* SecureRandom.SecureRandom;
            return `${this.idPrefix}${yield* random.uuidV7()}`;
        });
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

const normalizeContentType = (value: string): string => {
    const trimmed = String.trim(value);
    const semi = trimmed.indexOf(';');
    const essence = String.toLowerCase(String.trim(semi === -1 ? trimmed : trimmed.slice(0, semi)));
    if (!mediaTypePattern.test(essence)) {
        throw new Cause.IllegalArgumentError(`contentType must be a valid media type, received "${value}"`);
    }
    return semi === -1 ? essence : `${essence}${trimmed.slice(semi)}`;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Endpoint };
