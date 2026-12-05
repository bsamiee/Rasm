import { Array, DateTime, Function, Match, Option, pipe, Predicate, Record, Result, Schema, String } from 'effect';
import { Base64, Hex } from 'effect/encoding';
import { CloudEventError } from '#/error';
import { CloudEvent } from '#/event';

// --- [TYPES] ---------------------------------------------------------------------------

type AttributeValue = CloudEvent['extensions'][string];

interface BindingConfig {
    readonly prefix: string;
    readonly contentTypeKey: string;
    readonly percentEncode: boolean;
    readonly mapDataContentTypeToPrefix: boolean;
    readonly acceptPrefixes?: readonly string[] | undefined;
    readonly allowNativeValues?: boolean | undefined;
    readonly caseInsensitiveKeys?: boolean | undefined;
}

interface EncodedBinaryMessage<V = string> {
    readonly headers: Readonly<Record<string, V>>;
    readonly body: Option.Option<Uint8Array>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONFIGS = {
    http: {
        prefix: 'ce-',
        contentTypeKey: 'content-type',
        percentEncode: true,
        mapDataContentTypeToPrefix: false,
        caseInsensitiveKeys: true,
    },
    kafka: {
        prefix: 'ce_',
        contentTypeKey: 'content-type',
        percentEncode: false,
        mapDataContentTypeToPrefix: false,
        caseInsensitiveKeys: false,
    },
    nats: {
        prefix: 'ce-',
        contentTypeKey: 'content-type',
        percentEncode: false,
        mapDataContentTypeToPrefix: true,
        caseInsensitiveKeys: true,
    },
    mqtt5: {
        prefix: '',
        contentTypeKey: 'content-type',
        percentEncode: false,
        mapDataContentTypeToPrefix: false,
        caseInsensitiveKeys: false,
    },
    amqp: {
        prefix: 'cloudEvents_',
        acceptPrefixes: ['cloudEvents:'],
        contentTypeKey: 'content-type',
        percentEncode: false,
        mapDataContentTypeToPrefix: false,
        allowNativeValues: true,
        caseInsensitiveKeys: false,
    },
} as const satisfies Record<string, BindingConfig>;

const STRUCTURED_PREFIX = 'application/cloudevents+';
const BATCHED_PREFIX = 'application/cloudevents-batch+';
const PERCENT_UNSAFE_PATTERN = /[^!#$&-~]+/gu;
const HEX_PAIR_PATTERN = /../gu;
const HTTP_OWS_EDGE_PATTERN = /^[ \t]+|[ \t]+$/gu;
const QUOTED_STRING_PATTERN = /^"(?:[\t\u0020\u0021\u0023-\u005B\u005D-\u007E\u{80}-\u{10FFFF}]|\\[\t\u0020-\u007E\u{80}-\u{10FFFF}])*"$/u;
const QUOTED_PAIR_PATTERN = /\\(?<char>.)/gsu;
const INVALID_PERCENT_PATTERN = /%(?![0-9A-Fa-f]{2})/u;
const PERCENT_RUN_PATTERN = /(?:%[0-9A-Fa-f]{2})+/gu;
const TEXT_MEDIA_TYPE_PATTERN = /^(?:text\/|application\/xml$|[^/]+\/[^/]+\+xml$)/u;
const utf8Encoder = new TextEncoder();
const utf8Decoder = new TextDecoder('utf-8', { fatal: true });
const utf8PercentDecoder = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });

// --- [OPERATIONS] ----------------------------------------------------------------------

const JsonText = Schema.fromJsonString(Schema.Unknown);
const decodeJsonText = Schema.decodeResult(JsonText);
const encodeJsonText = Schema.encodeResult(JsonText);

const percentEncode = (value: string): string => value.replaceAll(PERCENT_UNSAFE_PATTERN, (segment) => String.toUpperCase(Hex.encode(segment)).replaceAll(HEX_PAIR_PATTERN, '%$&'));

const percentDecode = (value: string, attribute = 'header'): Result.Result<string, CloudEventError> => {
    const trimmed = value.replaceAll(HTTP_OWS_EDGE_PATTERN, '');
    if (!trimmed.isWellFormed()) {
        return Result.fail(CloudEventError.invalidAttribute(attribute, 'malformed UTF-16 sequence')());
    }
    if (trimmed.startsWith('"') && !QUOTED_STRING_PATTERN.test(trimmed)) {
        return Result.fail(CloudEventError.invalidAttribute(attribute, 'invalid quoted-string header value')());
    }
    const text = trimmed.startsWith('"') ? trimmed.slice(1, -1).replaceAll(QUOTED_PAIR_PATTERN, '$<char>') : trimmed;
    if (INVALID_PERCENT_PATTERN.test(text)) {
        return Result.fail(CloudEventError.invalidAttribute(attribute, 'invalid percent-encoding sequence')());
    }
    if (!text.includes('%')) {
        return Result.succeed(text);
    }
    return Result.try({
        try: () => text.replaceAll(PERCENT_RUN_PATTERN, (run) => utf8PercentDecoder.decode(Result.getOrThrow(Hex.decode(run.replaceAll('%', ''))))),
        catch: CloudEventError.invalidAttribute(attribute, 'invalid UTF-8 sequence after percent-decoding'),
    });
};

const normalizeKey = (key: string, config: BindingConfig): string => (config.caseInsensitiveKeys === false ? key : String.toLowerCase(key));

const normalizedPrefixes = (config: BindingConfig): readonly string[] => {
    const prefixes = config.acceptPrefixes === undefined ? [config.prefix] : [config.prefix, ...config.acceptPrefixes];
    return prefixes.map((prefix) => normalizeKey(prefix, config));
};

const findHeaderValue = (headers: Readonly<Record<string, unknown>>, targetKey: string, config: BindingConfig): Option.Option<unknown> => {
    if (!String.isNonEmpty(targetKey)) {
        return Option.none();
    }
    if (config.caseInsensitiveKeys === false) {
        return Option.filter(Record.get(headers, targetKey), Predicate.isNotUndefined);
    }
    const wanted = String.toLowerCase(targetKey);
    return Option.map(
        Record.findFirst(headers, (value, key) => value !== undefined && String.toLowerCase(key) === wanted),
        ([, value]) => value,
    );
};

const matchPrefix = (key: string, prefixes: readonly string[], config: BindingConfig): Option.Option<string> => {
    const normalized = normalizeKey(key, config);
    return Option.map(
        Array.findFirst(prefixes, (prefix) => normalized.startsWith(prefix)),
        (prefix) => normalized.slice(prefix.length),
    );
};

const detectMode = (headers: Readonly<Record<string, unknown>>, config: BindingConfig): 'binary' | 'structured' | 'batched' | 'unknown' => {
    const essence = findHeaderValue(headers, config.contentTypeKey, config).pipe(Option.filter(Predicate.isString), Option.map(CloudEvent.mediaTypeEssence), Option.getOrUndefined);
    if (essence !== undefined && essence.startsWith(BATCHED_PREFIX) && essence.length > BATCHED_PREFIX.length) {
        return 'batched';
    }
    if (essence !== undefined && essence.startsWith(STRUCTURED_PREFIX) && essence.length > STRUCTURED_PREFIX.length) {
        return 'structured';
    }
    const prefixes = normalizedPrefixes(config);
    return Record.some(headers, (value, key) => value !== undefined && Option.exists(matchPrefix(key, prefixes, config), (attr) => attr === 'specversion')) ? 'binary' : 'unknown';
};

const serializeAttributeToString = (value: AttributeValue, config: BindingConfig): string => {
    const raw = Match.value(value).pipe(
        Match.when(Predicate.isBoolean, (flag) => (flag ? 'true' : 'false')),
        Match.when(Predicate.isNumber, (num) => `${num}`),
        Match.when(Predicate.isUint8Array, Base64.encode),
        Match.when(Predicate.isString, (text) => text),
        Match.orElse(DateTime.formatIso),
    );
    return config.percentEncode ? percentEncode(raw) : raw;
};

const decodeStringHeader = (attribute: string, raw: unknown, config: BindingConfig): Result.Result<string, CloudEventError> => {
    if (!Predicate.isString(raw)) {
        return Result.fail(CloudEventError.invalidAttribute(attribute, 'header value must be a string')());
    }
    return config.percentEncode ? percentDecode(raw, attribute) : Result.succeed(raw);
};

const deserializeAttributeValue = (attribute: string, raw: unknown, config: BindingConfig): Result.Result<AttributeValue, CloudEventError> => {
    if (Predicate.isString(raw)) {
        return config.percentEncode ? percentDecode(raw, attribute) : Result.succeed(raw);
    }
    if (config.allowNativeValues === true && CloudEvent.isValidAttributeValue(raw)) {
        return Result.succeed(raw);
    }
    return Result.fail(CloudEventError.invalidAttribute(attribute, 'unsupported header attribute value type')());
};

const buildBinaryMessage = <V>(config: BindingConfig, event: CloudEvent, encodeAttribute: (value: AttributeValue) => V, encodeContentType: (contentType: string) => V): Result.Result<EncodedBinaryMessage<V>, CloudEventError> => {
    const encodedPayload = Result.transposeMapOption(event.dataOption, (payload) => {
        if (Predicate.isUint8Array(payload)) {
            return Result.succeed({
                bytes: payload,
                inferredContentType: event.datacontenttype === undefined ? Option.some('application/octet-stream') : Option.none<string>(),
            });
        }
        if (event.datacontenttype === undefined || CloudEvent.isJsonMediaType(event.datacontenttype)) {
            return pipe(
                encodeJsonText(payload),
                Result.mapError(CloudEventError.formatError('binary', 'failed to serialize JSON data')),
                Result.map((json) => ({
                    bytes: utf8Encoder.encode(json),
                    inferredContentType: event.datacontenttype === undefined ? Option.some('application/json') : Option.none(),
                })),
            );
        }
        if (Predicate.isString(payload)) {
            return Result.succeed({ bytes: utf8Encoder.encode(payload), inferredContentType: Option.none<string>() });
        }
        return Result.fail(CloudEventError.formatError('binary', `non-JSON datacontenttype ${event.datacontenttype} requires string or Uint8Array data`)());
    });

    return Result.map(encodedPayload, (encoded) => {
        const body = Option.map(encoded, ({ bytes }) => bytes);
        const inferredContentType = Option.flatMap(encoded, ({ inferredContentType: inferred }) => inferred);
        const effectiveContentType = event.datacontenttype ?? Option.getOrUndefined(inferredContentType);
        const prefixed = (name: string) => `${config.prefix}${name}`;
        const contentTypeHeader: Readonly<Record<string, V>> = Match.value({ effectiveContentType, mapToPrefix: config.mapDataContentTypeToPrefix, hasContentTypeKey: String.isNonEmpty(config.contentTypeKey) }).pipe(
            Match.when({ effectiveContentType: Match.string, mapToPrefix: true }, ({ effectiveContentType: mediaType }) => ({ [prefixed('datacontenttype')]: encodeAttribute(mediaType) })),
            Match.when({ effectiveContentType: Match.string, hasContentTypeKey: true }, ({ effectiveContentType: mediaType }) => ({ [config.contentTypeKey]: encodeContentType(mediaType) })),
            Match.orElse(() => ({})),
        );
        const headers: Readonly<Record<string, V>> = {
            [prefixed('specversion')]: encodeAttribute(event.specversion),
            [prefixed('id')]: encodeAttribute(event.id),
            [prefixed('source')]: encodeAttribute(event.source),
            [prefixed('type')]: encodeAttribute(event.type),
            ...contentTypeHeader,
            ...(event.dataschema === undefined ? {} : { [prefixed('dataschema')]: encodeAttribute(event.dataschema) }),
            ...(event.subject === undefined ? {} : { [prefixed('subject')]: encodeAttribute(event.subject) }),
            ...(event.time === undefined ? {} : { [prefixed('time')]: encodeAttribute(event.time) }),
            ...Record.mapEntries(event.extensions, (value, key) => [prefixed(key), encodeAttribute(value)]),
        };
        return { headers, body };
    });
};

const encodeBinary = (config: BindingConfig, event: CloudEvent): Result.Result<EncodedBinaryMessage<string>, CloudEventError> => buildBinaryMessage(config, event, (value) => serializeAttributeToString(value, config), Function.identity);

const encodeBinaryNative = (config: BindingConfig, event: CloudEvent): Result.Result<EncodedBinaryMessage<AttributeValue>, CloudEventError> => (config.allowNativeValues === true ? buildBinaryMessage<AttributeValue>(config, event, Function.identity, Function.identity) : encodeBinary(config, event));

const decodeBinary = (config: BindingConfig, headers: Readonly<Record<string, unknown>>, body?: Uint8Array): Result.Result<CloudEvent, CloudEventError> =>
    Result.gen(function* () {
        const prefixes = normalizedPrefixes(config);
        const normalizedContentTypeKey = String.isNonEmpty(config.contentTypeKey) ? normalizeKey(config.contentTypeKey, config) : undefined;
        const matchedAttrs = new Map(
            Record.toEntries(headers).flatMap(([key, raw]) => {
                if (raw === undefined) {
                    return [];
                }
                const attr = matchPrefix(key, prefixes, config);
                if (Option.isNone(attr)) {
                    return [];
                }
                if (normalizedContentTypeKey === normalizeKey(key, config) && attr.value !== 'datacontenttype') {
                    return [];
                }
                return [[attr.value, raw] as const];
            }),
        );

        const decodeRequired = (name: string) => Result.flatMap(Result.fromOption(Option.fromUndefinedOr(matchedAttrs.get(name)), CloudEventError.invalidEnvelope(name, `missing required ${config.prefix}${name} header`)), (raw) => decodeStringHeader(name, raw, config));
        const decodeOptional = (name: string) => Result.transposeMapOption(Option.fromUndefinedOr(matchedAttrs.get(name)), (raw) => decodeStringHeader(name, raw, config));

        if (matchedAttrs.has('datacontenttype') && !config.mapDataContentTypeToPrefix) {
            return yield* Result.fail(CloudEventError.invalidAttribute('datacontenttype', `${config.prefix}datacontenttype is forbidden; use ${config.contentTypeKey}`)());
        }
        const prefixedDataContentType = Option.getOrUndefined(yield* decodeOptional('datacontenttype'));

        const specversion = yield* decodeRequired('specversion');
        if (specversion !== CloudEvent.SPEC_VERSION) {
            return yield* Result.fail(CloudEventError.unsupportedSpecVersion(specversion, CloudEvent.SPEC_VERSION)());
        }
        const id = yield* decodeRequired('id');
        const source = yield* decodeRequired('source');
        const type = yield* decodeRequired('type');
        const dataschema = Option.getOrUndefined(yield* decodeOptional('dataschema'));
        const subject = Option.getOrUndefined(yield* decodeOptional('subject'));

        const rawTime = matchedAttrs.get('time');
        const nativeTime = config.allowNativeValues === true && DateTime.isDateTime(rawTime) && DateTime.isUtc(rawTime) ? rawTime : undefined;
        const timeText = rawTime !== undefined && nativeTime === undefined ? yield* decodeStringHeader('time', rawTime, config) : undefined;
        const parsedTime = timeText === undefined ? undefined : yield* Result.fromOption(CloudEvent.parseTimestamp(timeText), CloudEventError.invalidAttribute('time', 'must be a strict RFC 3339 timestamp'));
        const time = nativeTime ?? parsedTime;

        const extensionEntries = yield* Result.all(
            matchedAttrs
                .entries()
                .filter(([name]) => !CloudEvent.STANDARD_ATTRIBUTES.has(name))
                .map(([name, raw]) => Result.map(deserializeAttributeValue(name, raw, config), (value) => [name, value] as const)),
        );
        const extensions = Record.fromEntries(extensionEntries);

        const headerDataContentType = findHeaderValue(headers, config.contentTypeKey, config).pipe(Option.filter(Predicate.isString), Option.map(String.trim), Option.filter(String.isNonEmpty), Option.getOrUndefined);
        const datacontenttype = prefixedDataContentType ?? headerDataContentType;

        const payload = yield* Result.transposeMapOption(
            Option.filter(Option.fromUndefinedOr(body), (bytes) => bytes.byteLength > 0),
            (bytes) => {
                if (datacontenttype === undefined) {
                    const parsed = pipe(
                        Result.try(() => utf8Decoder.decode(bytes)),
                        Result.flatMap(decodeJsonText),
                    );
                    return Result.succeed<unknown>(Result.getOrElse(parsed, () => bytes));
                }
                if (CloudEvent.isJsonMediaType(datacontenttype)) {
                    return pipe(
                        Result.try({
                            try: () => utf8Decoder.decode(bytes),
                            catch: CloudEventError.formatError('binary', 'invalid UTF-8 JSON binary payload'),
                        }),
                        Result.flatMap((text) => Result.mapError(decodeJsonText(text), CloudEventError.formatError('binary', 'failed to decode JSON binary payload'))),
                    );
                }
                if (TEXT_MEDIA_TYPE_PATTERN.test(CloudEvent.mediaTypeEssence(datacontenttype))) {
                    return Result.try({
                        try: () => utf8Decoder.decode(bytes),
                        catch: CloudEventError.formatError('binary', 'invalid UTF-8 text payload'),
                    });
                }
                return Result.succeed<unknown>(bytes);
            },
        );

        return yield* CloudEvent.make({
            specversion,
            id,
            source,
            type,
            datacontenttype,
            dataschema,
            subject,
            time,
            extensions,
            ...(Option.isSome(payload) ? { data: payload.value } : {}),
        });
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const ProtocolBinding = {
    configs: CONFIGS,
    percentEncode,
    percentDecode,
    detectMode,
    serializeAttributeToString,
    deserializeAttributeValue,
    encodeBinary,
    encodeBinaryNative,
    decodeBinary,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProtocolBinding };
