import { Array, Boolean, DateTime, Effect, Function, Match, Number, Option, pipe, Predicate, Record, Result, Schema, Stream } from 'effect';
import { Base64, JsonArray } from 'effect/encoding';
import { ProtobufDescriptor, ProtobufMessage } from 'effect/protobuf';
import { CloudEventError } from '#/error';
import { CloudEvent } from '#/event';

// --- [CONSTANTS] -----------------------------------------------------------------------

const JSON_MEDIA_TYPE = 'application/cloudevents+json';
const JSON_BATCH_MEDIA_TYPE = 'application/cloudevents-batch+json';
const PROTOBUF_MEDIA_TYPE = 'application/cloudevents+protobuf';
const PROTOBUF_BATCH_MEDIA_TYPE = 'application/cloudevents-batch+protobuf';
const PROTO_TIMESTAMP_SECONDS = { minimum: -62_135_596_800, maximum: 253_402_300_799 } as const;
const PROTO_TIMESTAMP_NANOS = { minimum: 0, maximum: 999_999_999 } as const;
const PROTO_OPTIONAL_STANDARD_ATTRIBUTES: ReadonlySet<string> = new Set(['datacontenttype', 'dataschema', 'subject', 'time']);
const utf8Encoder = new TextEncoder();
const utf8Decoder = new TextDecoder('utf-8', { fatal: true });

const { LABEL_OPTIONAL, LABEL_REPEATED } = ProtobufDescriptor.FieldDescriptorProto_Label;
const { TYPE_BOOL, TYPE_BYTES, TYPE_INT32, TYPE_INT64, TYPE_MESSAGE, TYPE_STRING } = ProtobufDescriptor.FieldDescriptorProto_Type;

const protoRegistry = Result.getOrThrow(
    ProtobufDescriptor.make([
        {
            name: 'google/protobuf/timestamp.proto',
            package: 'google.protobuf',
            syntax: 'proto3',
            message_type: [
                {
                    name: 'Timestamp',
                    field: [
                        { name: 'seconds', number: 1, label: LABEL_OPTIONAL, type: TYPE_INT64 },
                        { name: 'nanos', number: 2, label: LABEL_OPTIONAL, type: TYPE_INT32 },
                    ],
                },
            ],
        },
        {
            name: 'google/protobuf/any.proto',
            package: 'google.protobuf',
            syntax: 'proto3',
            message_type: [
                {
                    name: 'Any',
                    field: [
                        { name: 'type_url', number: 1, label: LABEL_OPTIONAL, type: TYPE_STRING },
                        { name: 'value', number: 2, label: LABEL_OPTIONAL, type: TYPE_BYTES },
                    ],
                },
            ],
        },
        {
            name: 'cloudevents.proto',
            package: 'io.cloudevents.v1',
            syntax: 'proto3',
            dependency: ['google/protobuf/any.proto', 'google/protobuf/timestamp.proto'],
            message_type: [
                {
                    name: 'CloudEvent',
                    field: [
                        { name: 'id', number: 1, label: LABEL_OPTIONAL, type: TYPE_STRING },
                        { name: 'source', number: 2, label: LABEL_OPTIONAL, type: TYPE_STRING },
                        { name: 'spec_version', number: 3, label: LABEL_OPTIONAL, type: TYPE_STRING },
                        { name: 'type', number: 4, label: LABEL_OPTIONAL, type: TYPE_STRING },
                        { name: 'attributes', number: 5, label: LABEL_REPEATED, type: TYPE_MESSAGE, type_name: '.io.cloudevents.v1.CloudEvent.AttributesEntry' },
                        { name: 'binary_data', number: 6, label: LABEL_OPTIONAL, type: TYPE_BYTES, oneof_index: 0 },
                        { name: 'text_data', number: 7, label: LABEL_OPTIONAL, type: TYPE_STRING, oneof_index: 0 },
                        { name: 'proto_data', number: 8, label: LABEL_OPTIONAL, type: TYPE_MESSAGE, type_name: '.google.protobuf.Any', oneof_index: 0 },
                    ],
                    oneof_decl: [{ name: 'data' }],
                    nested_type: [
                        {
                            name: 'AttributesEntry',
                            options: { map_entry: true },
                            field: [
                                { name: 'key', number: 1, label: LABEL_OPTIONAL, type: TYPE_STRING },
                                { name: 'value', number: 2, label: LABEL_OPTIONAL, type: TYPE_MESSAGE, type_name: '.io.cloudevents.v1.CloudEvent.CloudEventAttributeValue' },
                            ],
                        },
                        {
                            name: 'CloudEventAttributeValue',
                            oneof_decl: [{ name: 'attr' }],
                            field: [
                                { name: 'ce_boolean', number: 1, label: LABEL_OPTIONAL, type: TYPE_BOOL, oneof_index: 0 },
                                { name: 'ce_integer', number: 2, label: LABEL_OPTIONAL, type: TYPE_INT32, oneof_index: 0 },
                                { name: 'ce_string', number: 3, label: LABEL_OPTIONAL, type: TYPE_STRING, oneof_index: 0 },
                                { name: 'ce_bytes', number: 4, label: LABEL_OPTIONAL, type: TYPE_BYTES, oneof_index: 0 },
                                { name: 'ce_uri', number: 5, label: LABEL_OPTIONAL, type: TYPE_STRING, oneof_index: 0 },
                                { name: 'ce_uri_ref', number: 6, label: LABEL_OPTIONAL, type: TYPE_STRING, oneof_index: 0 },
                                { name: 'ce_timestamp', number: 7, label: LABEL_OPTIONAL, type: TYPE_MESSAGE, type_name: '.google.protobuf.Timestamp', oneof_index: 0 },
                            ],
                        },
                    ],
                },
                {
                    name: 'CloudEventBatch',
                    field: [{ name: 'events', number: 1, label: LABEL_REPEATED, type: TYPE_MESSAGE, type_name: '.io.cloudevents.v1.CloudEvent' }],
                },
            ],
        },
    ]),
);

const requireDescriptor = (name: string) =>
    Option.match(Option.fromUndefinedOr(protoRegistry.getMessage(name)), {
        onSome: Function.identity,
        onNone: () => {
            throw new Error(`Missing embedded protobuf descriptor: ${name}`);
        },
    });
const cloudEventDescriptor = requireDescriptor('io.cloudevents.v1.CloudEvent');
const cloudEventBatchDescriptor = requireDescriptor('io.cloudevents.v1.CloudEventBatch');
const encodeProtoEventMessage = ProtobufMessage.encode(cloudEventDescriptor);
const decodeProtoEventMessage = ProtobufMessage.decode(cloudEventDescriptor);
const encodeProtoBatchMessage = ProtobufMessage.encode(cloudEventBatchDescriptor);
const decodeProtoBatchMessage = ProtobufMessage.decode(cloudEventBatchDescriptor);

// --- [MODELS] --------------------------------------------------------------------------

const JsonText = Schema.fromJsonString(Schema.Unknown);

const ProtoAttr = Schema.TaggedUnion({
    ce_boolean: { value: Schema.Boolean },
    ce_integer: { value: Schema.Finite },
    ce_string: { value: Schema.String },
    ce_bytes: { value: Schema.Uint8Array },
    ce_uri: { value: Schema.String },
    ce_uri_ref: { value: Schema.String },
    ce_timestamp: { value: Schema.Struct({ seconds: Schema.Union([Schema.BigInt, Schema.Finite]), nanos: Schema.Finite }) },
});

const ProtoData = Schema.TaggedUnion({
    binary_data: { value: Schema.Uint8Array },
    text_data: { value: Schema.String },
    proto_data: { value: Schema.Struct({ type_url: Schema.String, value: Schema.Uint8Array }) },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPlainRecord = (value: unknown): value is Record.ReadonlyRecord<string, unknown> => Predicate.isReadonlyObject(value) && !Predicate.isUint8Array(value);
const isProtoAny = Schema.is(Schema.Struct({ typeUrl: Schema.String, value: Schema.Uint8Array }));
const isProtoAttr = Schema.is(ProtoAttr);
const isProtoData = Schema.is(ProtoData);
const decodeJsonText = Schema.decodeResult(JsonText);
const encodeJsonText = Schema.encodeResult(JsonText);

const decodeJsonInput = (input: Uint8Array | string, format: string): Result.Result<unknown, CloudEventError> =>
    pipe(
        Predicate.isString(input) ? Result.succeed(input) : Result.try({ try: () => utf8Decoder.decode(input), catch: CloudEventError.formatError(format, 'invalid UTF-8 byte sequence') }),
        Result.flatMap((text) => Result.mapError(decodeJsonText(text), CloudEventError.formatError(format, 'invalid JSON syntax'))),
    );

const encodeJson = (value: unknown, format: string): Result.Result<string, CloudEventError> => Result.mapError(encodeJsonText(value), CloudEventError.formatError(format, 'failed to serialize JSON'));

const readOptionalStringAttr = (obj: Record.ReadonlyRecord<string, unknown>, name: string): Result.Result<string | undefined, CloudEventError> =>
    Match.value(Record.has(obj, name) ? obj[name] : undefined).pipe(
        Match.when(Predicate.isNullish, () => Result.succeed(undefined)),
        Match.when(Predicate.isString, (text) => Result.succeed(text)),
        Match.orElse(() => Result.fail(CloudEventError.invalidAttribute(name, `attribute ${name} must be a string`)())),
    );

const readRequiredStringAttr = (obj: Record.ReadonlyRecord<string, unknown>, name: string): Result.Result<string, CloudEventError> => Result.flatMap(readOptionalStringAttr(obj, name), (raw) => Result.fromNullishOr(raw, CloudEventError.invalidEnvelope(name, `missing required attribute ${name}`)));

const toJsonObject = (event: CloudEvent): Result.Result<Record.ReadonlyRecord<string, unknown>, CloudEventError> => {
    const base: Record.ReadonlyRecord<string, unknown> = {
        specversion: event.specversion,
        id: event.id,
        source: event.source,
        type: event.type,
        ...(event.datacontenttype === undefined ? {} : { datacontenttype: event.datacontenttype }),
        ...(event.dataschema === undefined ? {} : { dataschema: event.dataschema }),
        ...(event.subject === undefined ? {} : { subject: event.subject }),
        ...(event.time === undefined ? {} : { time: DateTime.formatIso(event.time) }),
        ...Record.map(event.extensions, (value) => Match.value(value).pipe(Match.when(Predicate.isUint8Array, Base64.encode), Match.when(DateTime.isDateTime, DateTime.formatIso), Match.orElse(Function.identity))),
    };
    return Option.match(event.dataOption, {
        onNone: () => Result.succeed(base),
        onSome: (payload) =>
            Match.value(payload).pipe(
                Match.when(Predicate.isUint8Array, (bytes) => Result.succeed({ ...base, data_base64: Base64.encode(bytes) })),
                Match.orElse(() =>
                    Boolean.match(event.datacontenttype === undefined || CloudEvent.isJsonMediaType(event.datacontenttype) || Predicate.isString(payload), {
                        onTrue: () => Result.succeed({ ...base, data: payload }),
                        onFalse: () => Result.fail(CloudEventError.formatError(JSON_MEDIA_TYPE, `non-JSON datacontenttype ${event.datacontenttype} requires string or Uint8Array data`)()),
                    }),
                ),
            ),
    });
};

const decodeJsonExtension = (value: unknown, key: string): Result.Result<CloudEvent['extensions'][string], CloudEventError> =>
    Boolean.match(CloudEvent.isValidAttributeName(key), {
        onFalse: () => Result.fail(CloudEventError.invalidAttribute(key, 'invalid extension attribute name')()),
        onTrue: () =>
            Match.value(value).pipe(
                Match.when(Predicate.isBoolean, (flag) => Result.succeed(flag)),
                Match.when(Predicate.isString, (text) => (CloudEvent.isValidAttributeValue(text) ? Result.succeed(text) : Result.fail(CloudEventError.invalidAttribute(key, 'invalid CloudEvents string value')()))),
                Match.when(Predicate.isNumber, (num) => (CloudEvent.isValidAttributeValue(num) ? Result.succeed(num) : Result.fail(CloudEventError.invalidAttribute(key, 'numeric extension attribute must be a 32-bit signed integer')()))),
                Match.orElse(() => Result.fail(CloudEventError.invalidAttribute(key, 'JSON extension attributes must be boolean, int32 integer, or string')())),
            ),
    });

const fromJsonObject = (input: unknown): Result.Result<CloudEvent, CloudEventError> =>
    Result.gen(function* () {
        const record = yield* Option.liftPredicate(input, isPlainRecord).pipe(Result.fromOption(CloudEventError.invalidEnvelope('event', 'JSON CloudEvent must be an object')));
        const specversion = yield* readRequiredStringAttr(record, 'specversion');
        yield* Boolean.match(specversion === CloudEvent.SPEC_VERSION, {
            onTrue: () => Result.void,
            onFalse: () => Result.fail(CloudEventError.unsupportedSpecVersion(specversion, CloudEvent.SPEC_VERSION)()),
        });
        const { id, source, type, datacontenttype, dataschema, subject, timeRaw } = yield* Result.all({
            id: readRequiredStringAttr(record, 'id'),
            source: readRequiredStringAttr(record, 'source'),
            type: readRequiredStringAttr(record, 'type'),
            datacontenttype: readOptionalStringAttr(record, 'datacontenttype'),
            dataschema: readOptionalStringAttr(record, 'dataschema'),
            subject: readOptionalStringAttr(record, 'subject'),
            timeRaw: readOptionalStringAttr(record, 'time'),
        });
        const time = timeRaw === undefined ? undefined : yield* Result.fromOption(CloudEvent.parseTimestamp(timeRaw), CloudEventError.invalidAttribute('time', 'must be a strict RFC 3339 timestamp'));
        const extensions = yield* pipe(
            record,
            Record.filter((value, key) => !CloudEvent.STANDARD_ATTRIBUTES.has(key) && key !== 'data' && key !== 'data_base64' && value !== null && value !== undefined),
            Record.map(decodeJsonExtension),
            Result.all,
        );
        const hasDataOwn = Record.has(record, 'data');
        const hasBase64Own = Record.has(record, 'data_base64');
        yield* Boolean.match(hasDataOwn && hasBase64Own, {
            onTrue: () => Result.fail(CloudEventError.invalidEnvelope('data', 'data and data_base64 are mutually exclusive')()),
            onFalse: () => Result.void,
        });
        const baseInput = { specversion, id, source, type, datacontenttype, dataschema, subject, time, extensions };
        const rawBase64 = hasBase64Own ? record['data_base64'] : undefined;
        return yield* Option.match(Option.fromNullishOr(rawBase64), {
            onSome: (encoded) =>
                Option.liftPredicate(encoded, Predicate.isString).pipe(
                    Result.fromOption(CloudEventError.invalidEnvelope('data_base64', 'data_base64 must be a base64 string')),
                    Result.flatMap((text) => Result.mapError(Base64.decode(text), CloudEventError.formatError(JSON_MEDIA_TYPE, 'invalid base64 in data_base64', 'data_base64'))),
                    Result.flatMap((data) => CloudEvent.make({ ...baseInput, data })),
                ),
            onNone: () => CloudEvent.make(hasDataOwn && record['data'] !== undefined ? { ...baseInput, data: record['data'] } : baseInput),
        });
    });

const toProtoAttributeValue = (value: CloudEvent['extensions'][string]): Record.ReadonlyRecord<string, unknown> =>
    Match.value(value).pipe(
        Match.when(Predicate.isBoolean, (ce) => ({ attr: { _tag: 'ce_boolean', value: ce } })),
        Match.when(Predicate.isNumber, (ce) => ({ attr: { _tag: 'ce_integer', value: ce } })),
        Match.when(Predicate.isUint8Array, (ce) => ({ attr: { _tag: 'ce_bytes', value: ce } })),
        Match.when(DateTime.isDateTime, (instant) => {
            const seconds = Math.floor(instant.epochMilliseconds / 1000);
            return { attr: { _tag: 'ce_timestamp', value: { seconds: BigInt(seconds), nanos: (instant.epochMilliseconds - seconds * 1000) * 1_000_000 } } };
        }),
        Match.orElse((ce) => ({ attr: { _tag: 'ce_string', value: ce } })),
    );

const decodeProtoAttribute = (entry: unknown, key: string): Result.Result<CloudEvent['extensions'][string], CloudEventError> =>
    Option.liftPredicate(entry, isPlainRecord).pipe(
        Option.map((record) => record['attr']),
        Option.filter(isProtoAttr),
        Result.fromOption(CloudEventError.invalidAttribute(key, 'unsupported or malformed protobuf attribute value')),
        Result.flatMap((attr) =>
            ProtoAttr.matchOrElse(
                attr,
                {
                    ce_uri: ({ value }) => (CloudEvent.isValidUri(value) ? Result.succeed(value) : Result.fail(CloudEventError.invalidAttribute(key, 'must be a valid RFC 3986 absolute URI')())),
                    ce_uri_ref: ({ value }) => (CloudEvent.isValidUriReference(value) ? Result.succeed(value) : Result.fail(CloudEventError.invalidAttribute(key, 'must be a non-empty RFC 3986 URI-reference')())),
                    ce_timestamp: ({ value: { seconds: rawSeconds, nanos } }) => {
                        const seconds = Predicate.isBigInt(rawSeconds) ? globalThis.Number(rawSeconds) : rawSeconds;
                        const valid = globalThis.Number.isSafeInteger(seconds) && Number.between(PROTO_TIMESTAMP_SECONDS)(seconds) && globalThis.Number.isInteger(nanos) && Number.between(PROTO_TIMESTAMP_NANOS)(nanos);
                        return Boolean.match(valid, {
                            onFalse: () => Result.fail(CloudEventError.invalidAttribute(key, 'invalid protobuf Timestamp seconds or nanos')()),
                            onTrue: () => Result.fromOption(DateTime.make(seconds * 1000 + Math.trunc(nanos / 1_000_000)), CloudEventError.invalidAttribute(key, 'protobuf Timestamp out of range')),
                        });
                    },
                },
                ({ value }) => Result.succeed(value),
            ),
        ),
    );

const toProtoEventObject = (event: CloudEvent): Result.Result<Record.ReadonlyRecord<string, unknown>, CloudEventError> => {
    const base: Record.ReadonlyRecord<string, unknown> = {
        id: event.id,
        source: event.source,
        spec_version: event.specversion,
        type: event.type,
        attributes: {
            ...(event.datacontenttype === undefined ? {} : { datacontenttype: toProtoAttributeValue(event.datacontenttype) }),
            ...(event.dataschema === undefined ? {} : { dataschema: { attr: { _tag: 'ce_uri', value: event.dataschema } } }),
            ...(event.subject === undefined ? {} : { subject: toProtoAttributeValue(event.subject) }),
            ...(event.time === undefined ? {} : { time: toProtoAttributeValue(event.time) }),
            ...Record.map(event.extensions, toProtoAttributeValue),
        },
    };
    const contentEssence = event.datacontenttype === undefined ? undefined : CloudEvent.mediaTypeEssence(event.datacontenttype);
    const isProtoContentType = contentEssence === undefined || contentEssence === 'application/protobuf' || contentEssence.endsWith('+protobuf');
    return Option.match(event.dataOption, {
        onNone: () => Result.succeed(base),
        onSome: (payload) =>
            Match.value(payload).pipe(
                Match.when(Predicate.isUint8Array, (bytes) => Result.succeed({ ...base, data: { _tag: 'binary_data', value: bytes } })),
                Match.when(
                    (value: unknown): value is { readonly typeUrl: string; readonly value: Uint8Array } => isProtoContentType && isProtoAny(value),
                    (anyValue) => Result.succeed({ ...base, data: { _tag: 'proto_data', value: { type_url: anyValue.typeUrl, value: anyValue.value } } }),
                ),
                Match.orElse(() =>
                    Boolean.match(event.datacontenttype === undefined || CloudEvent.isJsonMediaType(event.datacontenttype), {
                        onTrue: () => Result.map(encodeJson(payload, PROTOBUF_MEDIA_TYPE), (text) => ({ ...base, data: { _tag: 'text_data', value: text } })),
                        onFalse: () => (Predicate.isString(payload) ? Result.succeed({ ...base, data: { _tag: 'text_data', value: payload } }) : Result.fail(CloudEventError.formatError(PROTOBUF_MEDIA_TYPE, `non-JSON datacontenttype ${event.datacontenttype} requires string or Uint8Array data`)())),
                    }),
                ),
            ),
    });
};

const fromProtoEventObject = (message: unknown): Result.Result<CloudEvent, CloudEventError> =>
    Result.gen(function* () {
        const record = yield* Option.liftPredicate(message, isPlainRecord).pipe(Result.fromOption(CloudEventError.invalidEnvelope('event', 'protobuf CloudEvent must be a message')));
        const specversion = Predicate.isString(record['spec_version']) ? record['spec_version'] : '';
        yield* Boolean.match(specversion === CloudEvent.SPEC_VERSION, {
            onTrue: () => Result.void,
            onFalse: () => Result.fail(CloudEventError.unsupportedSpecVersion(specversion, CloudEvent.SPEC_VERSION)()),
        });
        const id = Predicate.isString(record['id']) ? record['id'] : '';
        const source = Predicate.isString(record['source']) ? record['source'] : '';
        const type = Predicate.isString(record['type']) ? record['type'] : '';
        const rawAttributes = record['attributes'];
        const decodedAttrs = isPlainRecord(rawAttributes) ? yield* Result.all(Record.map(rawAttributes, decodeProtoAttribute)) : Record.empty<string, CloudEvent['extensions'][string]>();
        const { datacontenttype, dataschema, subject } = yield* Result.all({
            datacontenttype: readOptionalStringAttr(decodedAttrs, 'datacontenttype'),
            dataschema: readOptionalStringAttr(decodedAttrs, 'dataschema'),
            subject: readOptionalStringAttr(decodedAttrs, 'subject'),
        });
        const time = yield* Match.value(decodedAttrs['time']).pipe(
            Match.when(Predicate.isUndefined, (): Result.Result<DateTime.Utc | undefined, CloudEventError> => Result.succeed(undefined)),
            Match.when(Predicate.compose(DateTime.isDateTime, DateTime.isUtc), (instant): Result.Result<DateTime.Utc | undefined, CloudEventError> => Result.succeed(instant)),
            Match.when(Predicate.isString, (text): Result.Result<DateTime.Utc | undefined, CloudEventError> => Result.fromOption(CloudEvent.parseTimestamp(text), CloudEventError.invalidAttribute('time', 'must be a strict RFC 3339 timestamp'))),
            Match.orElse((): Result.Result<DateTime.Utc | undefined, CloudEventError> => Result.fail(CloudEventError.invalidAttribute('time', 'must be a timestamp')())),
        );
        const baseInput = {
            specversion,
            id,
            source,
            type,
            datacontenttype,
            dataschema,
            subject,
            time,
            extensions: Record.filter(decodedAttrs, (_, key) => !PROTO_OPTIONAL_STANDARD_ATTRIBUTES.has(key)),
        };
        return yield* Option.match(Option.fromUndefinedOr(record['data']), {
            onNone: () => CloudEvent.make(baseInput),
            onSome: (rawData) =>
                Option.liftPredicate(rawData, isProtoData).pipe(
                    Result.fromOption(CloudEventError.formatError(PROTOBUF_MEDIA_TYPE, 'invalid protobuf data oneof')),
                    Result.flatMap((protoData) =>
                        ProtoData.match(protoData, {
                            binary_data: ({ value }) => Result.succeed<unknown>(value),
                            text_data: ({ value }) => (datacontenttype === undefined || CloudEvent.isJsonMediaType(datacontenttype) ? Result.mapError(decodeJsonText(value), CloudEventError.formatError(PROTOBUF_MEDIA_TYPE, 'invalid JSON syntax')) : Result.succeed<unknown>(value)),
                            proto_data: ({ value: { type_url, value } }) => Result.succeed<unknown>({ typeUrl: type_url, value }),
                        }),
                    ),
                    Result.flatMap((data) => CloudEvent.make({ ...baseInput, data })),
                ),
        });
    });

const mapJsonArrayError = <E>(error: E | JsonArray.JsonArrayError): E | CloudEventError => (JsonArray.isJsonArrayError(error) ? CloudEventError.formatError(JSON_BATCH_MEDIA_TYPE, error.message)(error) : error);

const mapProtoError =
    (format: string) =>
    (error: ProtobufMessage.ProtobufMessageError): CloudEventError =>
        CloudEventError.formatError(format, error.message)(error);

// --- [COMPOSITION] ---------------------------------------------------------------------

const jsonFormat = {
    mediaType: JSON_MEDIA_TYPE,
    batchMediaType: JSON_BATCH_MEDIA_TYPE,

    encodeString: (event: CloudEvent): Result.Result<string, CloudEventError> => Result.flatMap(toJsonObject(event), (record) => encodeJson(record, JSON_MEDIA_TYPE)),

    encode: (event: CloudEvent): Result.Result<Uint8Array, CloudEventError> => Result.map(jsonFormat.encodeString(event), (text) => utf8Encoder.encode(text)),

    decode: (input: Uint8Array | string): Result.Result<CloudEvent, CloudEventError> => Result.flatMap(decodeJsonInput(input, JSON_MEDIA_TYPE), fromJsonObject),

    encodeBatchString: (events: readonly CloudEvent[]): Result.Result<string, CloudEventError> =>
        pipe(
            Result.all(events.map(toJsonObject)),
            Result.flatMap((objects) => encodeJson(objects, JSON_BATCH_MEDIA_TYPE)),
        ),

    encodeBatch: (events: readonly CloudEvent[]): Result.Result<Uint8Array, CloudEventError> => Result.map(jsonFormat.encodeBatchString(events), (text) => utf8Encoder.encode(text)),

    decodeBatch: (input: Uint8Array | string): Result.Result<readonly CloudEvent[], CloudEventError> =>
        decodeJsonInput(input, JSON_BATCH_MEDIA_TYPE).pipe(
            Result.flatMap((parsed) =>
                Option.liftPredicate(parsed, (candidate): candidate is readonly unknown[] => Array.isArray(candidate)).pipe(
                    Result.fromOption(CloudEventError.invalidEnvelope('batch', 'JSON CloudEvents batch must be an array')),
                    Result.flatMap((items) => Result.all(items.map(fromJsonObject))),
                ),
            ),
        ),

    decodeBatchStream: <E, R>(input: Stream.Stream<Uint8Array, E, R>, options?: JsonArray.DecodeOptions): Stream.Stream<CloudEvent, E | CloudEventError, R> =>
        input.pipe(
            Stream.pipeThroughChannel(JsonArray.decode<E>(options)),
            Stream.mapError(mapJsonArrayError),
            Stream.mapEffect((item) => Effect.fromResult(fromJsonObject(item))),
        ),

    decodeBatchStringStream: <E, R>(input: Stream.Stream<string, E, R>, options?: JsonArray.DecodeOptions): Stream.Stream<CloudEvent, E | CloudEventError, R> =>
        input.pipe(
            Stream.pipeThroughChannel(JsonArray.decodeString<E>(options)),
            Stream.mapError(mapJsonArrayError),
            Stream.mapEffect((item) => Effect.fromResult(fromJsonObject(item))),
        ),

    encodeBatchStream: <E, R>(events: Stream.Stream<CloudEvent, E, R>): Stream.Stream<Uint8Array, E | CloudEventError, R> =>
        events.pipe(
            Stream.mapEffect((event) => Effect.fromResult(toJsonObject(event))),
            Stream.pipeThroughChannel(JsonArray.encode<E | CloudEventError>()),
            Stream.mapError(mapJsonArrayError),
        ),

    encodeBatchStringStream: <E, R>(events: Stream.Stream<CloudEvent, E, R>): Stream.Stream<string, E | CloudEventError, R> =>
        events.pipe(
            Stream.mapEffect((event) => Effect.fromResult(toJsonObject(event))),
            Stream.pipeThroughChannel(JsonArray.encodeString<E | CloudEventError>()),
            Stream.mapError(mapJsonArrayError),
        ),
} as const;

const protobufFormat = {
    mediaType: PROTOBUF_MEDIA_TYPE,
    batchMediaType: PROTOBUF_BATCH_MEDIA_TYPE,
    frameType: 'binary',
    descriptors: {
        registry: protoRegistry,
        cloudEvent: cloudEventDescriptor,
        cloudEventBatch: cloudEventBatchDescriptor,
    },

    encode: (event: CloudEvent): Result.Result<Uint8Array, CloudEventError> => Result.flatMap(toProtoEventObject(event), (message) => Result.mapError(encodeProtoEventMessage(message), mapProtoError(PROTOBUF_MEDIA_TYPE))),

    decode: (input: Uint8Array): Result.Result<CloudEvent, CloudEventError> => decodeProtoEventMessage(input).pipe(Result.mapError(mapProtoError(PROTOBUF_MEDIA_TYPE)), Result.flatMap(fromProtoEventObject)),

    encodeBatch: (events: readonly CloudEvent[]): Result.Result<Uint8Array, CloudEventError> =>
        pipe(
            Result.all(events.map(toProtoEventObject)),
            Result.flatMap((messages) => Result.mapError(encodeProtoBatchMessage({ events: messages }), mapProtoError(PROTOBUF_BATCH_MEDIA_TYPE))),
        ),

    decodeBatch: (input: Uint8Array): Result.Result<readonly CloudEvent[], CloudEventError> =>
        decodeProtoBatchMessage(input).pipe(
            Result.mapError(mapProtoError(PROTOBUF_BATCH_MEDIA_TYPE)),
            Result.flatMap((decoded) => (Array.isArray(decoded['events']) ? Result.all(decoded['events'].map(fromProtoEventObject)) : Result.succeed(Array.empty<CloudEvent>()))),
        ),
} as const;

const formatsByMediaType: Record.ReadonlyRecord<string, { readonly format: typeof jsonFormat | typeof protobufFormat; readonly batched: boolean }> = {
    [jsonFormat.mediaType]: { format: jsonFormat, batched: false },
    [jsonFormat.batchMediaType]: { format: jsonFormat, batched: true },
    [protobufFormat.mediaType]: { format: protobufFormat, batched: false },
    [protobufFormat.batchMediaType]: { format: protobufFormat, batched: true },
};

const EventFormat = {
    json: jsonFormat,
    protobuf: protobufFormat,
    byMediaType: (contentType: string) => Record.get(formatsByMediaType, CloudEvent.mediaTypeEssence(contentType)),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { EventFormat };
