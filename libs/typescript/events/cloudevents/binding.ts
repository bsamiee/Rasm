import { Array, Boolean, DateTime, Function, Match, Option, pipe, Predicate, Record, Result, Schema, String } from 'effect';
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
    readonly headers: Record.ReadonlyRecord<string, V>;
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
} as const satisfies Record.ReadonlyRecord<string, BindingConfig>;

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
    return Match.value(trimmed).pipe(
        Match.when(
            (candidate) => !candidate.isWellFormed(),
            () => Result.fail(CloudEventError.invalidAttribute(attribute, 'malformed UTF-16 sequence')()),
        ),
        Match.when(
            (candidate) => candidate.startsWith('"') && !QUOTED_STRING_PATTERN.test(candidate),
            () => Result.fail(CloudEventError.invalidAttribute(attribute, 'invalid quoted-string header value')()),
        ),
        Match.orElse((candidate) => {
            const text = candidate.startsWith('"') ? candidate.slice(1, -1).replaceAll(QUOTED_PAIR_PATTERN, '$<char>') : candidate;
            return Match.value(text).pipe(
                Match.when(
                    (unescaped) => INVALID_PERCENT_PATTERN.test(unescaped),
                    () => Result.fail(CloudEventError.invalidAttribute(attribute, 'invalid percent-encoding sequence')()),
                ),
                Match.when(
                    (unescaped) => !unescaped.includes('%'),
                    (unescaped) => Result.succeed(unescaped),
                ),
                Match.orElse((unescaped) =>
                    Result.try({
                        try: () => unescaped.replaceAll(PERCENT_RUN_PATTERN, (run) => utf8PercentDecoder.decode(Result.getOrThrow(Hex.decode(run.replaceAll('%', ''))))),
                        catch: CloudEventError.invalidAttribute(attribute, 'invalid UTF-8 sequence after percent-decoding'),
                    }),
                ),
            );
        }),
    );
};

const normalizeKey = (key: string, config: BindingConfig): string => (config.caseInsensitiveKeys === false ? key : String.toLowerCase(key));

const normalizedPrefixes = (config: BindingConfig): readonly string[] => {
    const prefixes = config.acceptPrefixes === undefined ? [config.prefix] : [config.prefix, ...config.acceptPrefixes];
    return prefixes.map((prefix) => normalizeKey(prefix, config));
};

const findHeaderValue = (headers: Record.ReadonlyRecord<string, unknown>, targetKey: string, config: BindingConfig): Option.Option<unknown> =>
    Boolean.match(String.isNonEmpty(targetKey), {
        onFalse: Option.none,
        onTrue: () =>
            Boolean.match(config.caseInsensitiveKeys === false, {
                onTrue: () => Option.filter(Record.get(headers, targetKey), Predicate.isNotUndefined),
                onFalse: () => {
                    const wanted = String.toLowerCase(targetKey);
                    return Option.map(
                        Record.findFirst(headers, (value, key) => value !== undefined && String.toLowerCase(key) === wanted),
                        ([, value]) => value,
                    );
                },
            }),
    });

const matchPrefix = (key: string, prefixes: readonly string[], config: BindingConfig): Option.Option<string> => {
    const normalized = normalizeKey(key, config);
    return Option.map(
        Array.findFirst(prefixes, (prefix) => normalized.startsWith(prefix)),
        (prefix) => normalized.slice(prefix.length),
    );
};

const detectMode = (headers: Record.ReadonlyRecord<string, unknown>, config: BindingConfig): 'binary' | 'structured' | 'batched' | 'unknown' => {
    const fallback = () => {
        const prefixes = normalizedPrefixes(config);
        return Record.some(headers, (value, key) => value !== undefined && Option.exists(matchPrefix(key, prefixes, config), (attr) => attr === 'specversion')) ? ('binary' as const) : ('unknown' as const);
    };
    return findHeaderValue(headers, config.contentTypeKey, config).pipe(
        Option.filter(Predicate.isString),
        Option.map(CloudEvent.mediaTypeEssence),
        Option.match({
            onNone: fallback,
            onSome: (essence) =>
                Match.value(essence).pipe(
                    Match.when(
                        (value) => value.startsWith(BATCHED_PREFIX) && value.length > BATCHED_PREFIX.length,
                        () => 'batched' as const,
                    ),
                    Match.when(
                        (value) => value.startsWith(STRUCTURED_PREFIX) && value.length > STRUCTURED_PREFIX.length,
                        () => 'structured' as const,
                    ),
                    Match.orElse(fallback),
                ),
        }),
    );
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

const decodeStringHeader = (attribute: string, raw: unknown, config: BindingConfig): Result.Result<string, CloudEventError> =>
    Match.value(raw).pipe(
        Match.when(Predicate.isString, (text) => (config.percentEncode ? percentDecode(text, attribute) : Result.succeed(text))),
        Match.orElse(() => Result.fail(CloudEventError.invalidAttribute(attribute, 'header value must be a string')())),
    );

const deserializeAttributeValue = (attribute: string, raw: unknown, config: BindingConfig): Result.Result<AttributeValue, CloudEventError> =>
    Match.value(raw).pipe(
        Match.when(Predicate.isString, (text) => (config.percentEncode ? percentDecode(text, attribute) : Result.succeed(text))),
        Match.when(
            (candidate: unknown): candidate is AttributeValue => config.allowNativeValues === true && CloudEvent.isValidAttributeValue(candidate),
            (nativeValue) => Result.succeed(nativeValue),
        ),
        Match.orElse(() => Result.fail(CloudEventError.invalidAttribute(attribute, 'unsupported header attribute value type')())),
    );

const encodeBinaryPayload = (payload: unknown, datacontenttype: string | undefined): Result.Result<{ readonly bytes: Uint8Array; readonly inferredContentType: Option.Option<string> }, CloudEventError> =>
    Match.value(payload).pipe(
        Match.when(Predicate.isUint8Array, (bytes) => Result.succeed({ bytes, inferredContentType: datacontenttype === undefined ? Option.some('application/octet-stream') : Option.none<string>() })),
        Match.when(
            () => datacontenttype === undefined || CloudEvent.isJsonMediaType(datacontenttype),
            (value) =>
                pipe(
                    encodeJsonText(value),
                    Result.mapError(CloudEventError.formatError('binary', 'failed to serialize JSON data')),
                    Result.map((json) => ({
                        bytes: utf8Encoder.encode(json),
                        inferredContentType: datacontenttype === undefined ? Option.some('application/json') : Option.none(),
                    })),
                ),
        ),
        Match.when(Predicate.isString, (text) => Result.succeed({ bytes: utf8Encoder.encode(text), inferredContentType: Option.none<string>() })),
        Match.orElse(() => Result.fail(CloudEventError.formatError('binary', `non-JSON datacontenttype ${datacontenttype} requires string or Uint8Array data`)())),
    );

const buildBinaryMessage = <V>(config: BindingConfig, event: CloudEvent, encodeAttribute: (value: AttributeValue) => V, encodeContentType: (contentType: string) => V): Result.Result<EncodedBinaryMessage<V>, CloudEventError> =>
    event.dataOption.pipe(
        Result.transposeMapOption((payload) => encodeBinaryPayload(payload, event.datacontenttype)),
        Result.map((encoded) => {
            const body = Option.map(encoded, ({ bytes }) => bytes);
            const inferredContentType = Option.flatMap(encoded, ({ inferredContentType: inferred }) => inferred);
            const effectiveContentType = event.datacontenttype ?? Option.getOrUndefined(inferredContentType);
            const prefixed = (name: string) => `${config.prefix}${name}`;
            const contentTypeHeader: Record.ReadonlyRecord<string, V> = Match.value({ effectiveContentType, mapToPrefix: config.mapDataContentTypeToPrefix, hasContentTypeKey: String.isNonEmpty(config.contentTypeKey) }).pipe(
                Match.when({ effectiveContentType: Match.string, mapToPrefix: true }, ({ effectiveContentType: mediaType }) => ({ [prefixed('datacontenttype')]: encodeAttribute(mediaType) })),
                Match.when({ effectiveContentType: Match.string, hasContentTypeKey: true }, ({ effectiveContentType: mediaType }) => ({ [config.contentTypeKey]: encodeContentType(mediaType) })),
                Match.orElse(() => ({})),
            );
            const headers: Record.ReadonlyRecord<string, V> = {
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
        }),
    );

const encodeBinary = (config: BindingConfig, event: CloudEvent): Result.Result<EncodedBinaryMessage<string>, CloudEventError> => buildBinaryMessage(config, event, (value) => serializeAttributeToString(value, config), Function.identity);

const encodeBinaryNative = (config: BindingConfig, event: CloudEvent): Result.Result<EncodedBinaryMessage<AttributeValue>, CloudEventError> => (config.allowNativeValues === true ? buildBinaryMessage<AttributeValue>(config, event, Function.identity, Function.identity) : encodeBinary(config, event));

const decodeBinaryPayload = (bytes: Uint8Array, datacontenttype: string | undefined): Result.Result<unknown, CloudEventError> =>
    Match.value(datacontenttype).pipe(
        Match.when(undefined, () => Result.try(() => utf8Decoder.decode(bytes)).pipe(Result.flatMap(decodeJsonText), Result.getOrElse(Function.constant(bytes)), Result.succeed)),
        Match.when(CloudEvent.isJsonMediaType, () =>
            pipe(
                Result.try({
                    try: () => utf8Decoder.decode(bytes),
                    catch: CloudEventError.formatError('binary', 'invalid UTF-8 JSON binary payload'),
                }),
                Result.flatMap((text) => Result.mapError(decodeJsonText(text), CloudEventError.formatError('binary', 'failed to decode JSON binary payload'))),
            ),
        ),
        Match.when(
            (mediaType) => TEXT_MEDIA_TYPE_PATTERN.test(CloudEvent.mediaTypeEssence(mediaType)),
            () =>
                Result.try({
                    try: () => utf8Decoder.decode(bytes),
                    catch: CloudEventError.formatError('binary', 'invalid UTF-8 text payload'),
                }),
        ),
        Match.orElse(() => Result.succeed<unknown>(bytes)),
    );

const decodeBinary = (config: BindingConfig, headers: Record.ReadonlyRecord<string, unknown>, body?: Uint8Array): Result.Result<CloudEvent, CloudEventError> =>
    Result.gen(function* () {
        const prefixes = normalizedPrefixes(config);
        const normalizedContentTypeKey = String.isNonEmpty(config.contentTypeKey) ? normalizeKey(config.contentTypeKey, config) : undefined;
        const matchedAttrs = new Map(
            Array.filterMap(Record.toEntries(headers), ([key, raw]) =>
                raw === undefined
                    ? Result.failVoid
                    : matchPrefix(key, prefixes, config).pipe(
                          Option.filter((attr) => !(normalizedContentTypeKey === normalizeKey(key, config) && attr !== 'datacontenttype')),
                          Option.map((attr) => [attr, raw] as const),
                          Result.fromOption(Function.constVoid),
                      ),
            ),
        );

        const decodeOptional = (name: string) => Result.transposeMapOption(Option.fromUndefinedOr(matchedAttrs.get(name)), (raw) => decodeStringHeader(name, raw, config));
        const decodeRequired = (name: string) => decodeOptional(name).pipe(Result.flatMap(Result.fromOption(CloudEventError.invalidEnvelope(name, `missing required ${config.prefix}${name} header`))));

        yield* Boolean.match(matchedAttrs.has('datacontenttype') && !config.mapDataContentTypeToPrefix, {
            onTrue: () => Result.fail(CloudEventError.invalidAttribute('datacontenttype', `${config.prefix}datacontenttype is forbidden; use ${config.contentTypeKey}`)()),
            onFalse: () => Result.void,
        });
        const prefixedDataContentType = Option.getOrUndefined(yield* decodeOptional('datacontenttype'));

        const specversion = yield* decodeRequired('specversion');
        yield* Boolean.match(specversion === CloudEvent.SPEC_VERSION, {
            onTrue: () => Result.void,
            onFalse: () => Result.fail(CloudEventError.unsupportedSpecVersion(specversion, CloudEvent.SPEC_VERSION)()),
        });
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

        const payload = yield* Option.fromUndefinedOr(body).pipe(
            Option.filter((bytes) => bytes.byteLength > 0),
            Result.transposeMapOption((bytes) => decodeBinaryPayload(bytes, datacontenttype)),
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
            ...Record.getSomes({ data: payload }),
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
