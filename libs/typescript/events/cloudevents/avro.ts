import avsc from 'avsc';
import { DateTime, Match, Option, pipe, Predicate, Record, Result, Schema } from 'effect';
import { CloudEventError } from '#/error';
import { CloudEvent } from '#/event';

// --- [TYPES] ---------------------------------------------------------------------------

type AvscBytes = unknown extends Parameters<avsc.Type['fromBuffer']>[0] ? Uint8Array : Parameters<avsc.Type['fromBuffer']>[0];

// --- [CONSTANTS] -----------------------------------------------------------------------

const AVRO_MEDIA_TYPE = 'application/cloudevents+avro';
const utf8Encoder = new TextEncoder();
const utf8Decoder = new TextDecoder('utf-8', { fatal: true });

const AVRO_CLOUD_EVENT_SCHEMA = {
    namespace: 'io.cloudevents',
    type: 'record',
    name: 'AvroCloudEvent',
    version: '1.0',
    doc: 'Avro Event Format for CloudEvents',
    fields: [
        {
            name: 'attribute',
            type: {
                type: 'map',
                values: ['null', 'boolean', 'int', 'string', 'bytes'],
            },
        },
        {
            name: 'data',
            type: [
                'bytes',
                'null',
                'boolean',
                {
                    type: 'map',
                    values: [
                        'null',
                        'boolean',
                        {
                            type: 'record',
                            name: 'AvroCloudEventData',
                            doc: 'Representation of a JSON Value',
                            fields: [
                                {
                                    name: 'value',
                                    type: {
                                        type: 'map',
                                        values: ['null', 'boolean', { type: 'map', values: 'AvroCloudEventData' }, { type: 'array', items: 'AvroCloudEventData' }, 'double', 'string'],
                                    },
                                },
                            ],
                        },
                        'double',
                        'string',
                    ],
                },
                {
                    type: 'array',
                    items: 'AvroCloudEventData',
                },
                'double',
                'string',
            ],
        },
    ],
} as const satisfies avsc.schema.RecordType & { readonly version: string };

const bytesType = avsc.Type.forSchema('bytes');
const eventType = avsc.Type.forSchema(AVRO_CLOUD_EVENT_SCHEMA, { omitRecordMethods: true });

// --- [OPERATIONS] ----------------------------------------------------------------------

const JsonText = Schema.fromJsonString(Schema.Unknown);
const decodeJsonText = Schema.decodeResult(JsonText);
const encodeJsonText = Schema.encodeResult(JsonText);

const isAvscBuffer = (value: unknown): value is AvscBytes => bytesType.isValid(value);

const isPlainObject = (value: unknown): value is Readonly<Record<string, unknown>> => Predicate.isObject(value) && (Object.getPrototypeOf(value) === Object.prototype || Object.getPrototypeOf(value) === null);

const isAvroJsonPrimitive = (value: unknown): value is null | boolean | number | string => value === null || Predicate.isBoolean(value) || Predicate.isString(value) || (Predicate.isNumber(value) && Number.isFinite(value));

const toAvscBuffer = (bytes: Uint8Array): Result.Result<AvscBytes, CloudEventError> => {
    if (isAvscBuffer(bytes)) {
        return Result.succeed(bytes);
    }
    const cloned: unknown = bytesType.clone({ type: 'Buffer', data: [...bytes] }, { coerceBuffers: true });
    return isAvscBuffer(cloned) ? Result.succeed(cloned) : Result.fail(CloudEventError.formatError(AVRO_MEDIA_TYPE, 'Avro byte buffer coercion failed')());
};

const tryEncodeDataRecord = (value: unknown): Option.Option<{ readonly value: Readonly<Record<string, unknown>> }> => {
    if (!isPlainObject(value)) {
        return Option.none();
    }
    return pipe(
        value,
        Record.map((entry): Option.Option<unknown> => {
            if (isAvroJsonPrimitive(entry)) {
                return Option.some(entry);
            }
            if (Array.isArray(entry)) {
                return Option.all(entry.map(tryEncodeDataRecord));
            }
            return isPlainObject(entry) ? Option.all(Record.map(entry, tryEncodeDataRecord)) : Option.none();
        }),
        Option.all,
        Option.map((entries) => ({ value: entries })),
    );
};

const encodedData = (data: unknown, inferredJson = false): { readonly data: unknown; readonly inferredJson: boolean } => ({ data, inferredJson });

const encodeJsonFallback = (value: unknown, datacontenttype: string | undefined): Result.Result<{ readonly data: unknown; readonly inferredJson: boolean }, CloudEventError> => {
    if (datacontenttype !== undefined && !CloudEvent.isJsonMediaType(datacontenttype)) {
        return Result.fail(CloudEventError.formatError(AVRO_MEDIA_TYPE, 'unsupported Avro payload shape')());
    }
    return pipe(
        encodeJsonText(value),
        Result.mapError(CloudEventError.formatError(AVRO_MEDIA_TYPE, 'failed to serialize payload as JSON')),
        Result.flatMap((json) => toAvscBuffer(utf8Encoder.encode(json))),
        Result.map((data) => encodedData(data, datacontenttype === undefined)),
    );
};

const unwrapDataRecord = (record: unknown): unknown => {
    if (!Predicate.isObject(record) || !Predicate.isObject(record['value'])) {
        return record;
    }
    return Record.map(record['value'], (entry) => {
        if (Array.isArray(entry)) {
            return entry.map(unwrapDataRecord);
        }
        return Predicate.isObject(entry) ? Record.map(entry, unwrapDataRecord) : entry;
    });
};

const readOptionalString = (attrs: Readonly<Record<string, unknown>>, name: string): Result.Result<string | undefined, CloudEventError> => {
    const raw = Object.hasOwn(attrs, name) ? attrs[name] : undefined;
    if (raw === undefined || raw === null) {
        return Result.succeed(undefined);
    }
    return Predicate.isString(raw) ? Result.succeed(raw) : Result.fail(CloudEventError.invalidAttribute(name, `attribute ${name} must be a string`)());
};

const readRequiredString = (attrs: Readonly<Record<string, unknown>>, name: string): Result.Result<string, CloudEventError> => Result.flatMap(readOptionalString(attrs, name), (raw) => Result.fromNullishOr(raw, CloudEventError.invalidEnvelope(name, `missing required attribute ${name}`)));

const encodeEvent = (event: CloudEvent): Result.Result<Uint8Array, CloudEventError> =>
    Result.gen(function* () {
        const encodedExtensions = yield* Result.all(
            Record.map(event.extensions, (value): Result.Result<unknown, CloudEventError> => {
                if (Predicate.isUint8Array(value)) {
                    return toAvscBuffer(value);
                }
                return Result.succeed(DateTime.isDateTime(value) ? DateTime.formatIso(value) : value);
            }),
        );
        const { data, inferredJson } = event.hasData
            ? yield* Match.value(event.data).pipe(
                  Match.when(isAvroJsonPrimitive, (value) => Result.succeed(encodedData(value))),
                  Match.when(Predicate.isNumber, () => Result.fail(CloudEventError.formatError(AVRO_MEDIA_TYPE, 'non-finite number cannot be encoded in Avro')())),
                  Match.when(Predicate.isUint8Array, (bytes) => Result.map(toAvscBuffer(bytes), (buf) => encodedData(buf))),
                  Match.when(Array.isArray, (items) =>
                      pipe(
                          items.map(tryEncodeDataRecord),
                          Option.all,
                          Option.match({
                              onSome: (records) => Result.succeed(encodedData(records)),
                              onNone: () => encodeJsonFallback(items, event.datacontenttype),
                          }),
                      ),
                  ),
                  Match.when(isPlainObject, (record) =>
                      pipe(
                          record,
                          Record.map((entry) => (isAvroJsonPrimitive(entry) ? Option.some(entry) : tryEncodeDataRecord(entry))),
                          Option.all,
                          Option.match({
                              onSome: (entries) => Result.succeed(encodedData(entries)),
                              onNone: () => encodeJsonFallback(record, event.datacontenttype),
                          }),
                      ),
                  ),
                  Match.when(Predicate.isObject, (object) => encodeJsonFallback(object, event.datacontenttype)),
                  Match.orElse(() => Result.fail(CloudEventError.formatError(AVRO_MEDIA_TYPE, 'unsupported Avro payload shape')())),
              )
            : encodedData(null);
        const effectiveDataContentType = event.datacontenttype ?? (inferredJson ? 'application/json' : undefined);
        const attribute: Readonly<Record<string, unknown>> = {
            ...encodedExtensions,
            specversion: event.specversion,
            id: event.id,
            source: event.source,
            type: event.type,
            ...(effectiveDataContentType === undefined ? {} : { datacontenttype: effectiveDataContentType }),
            ...(event.dataschema === undefined ? {} : { dataschema: event.dataschema }),
            ...(event.subject === undefined ? {} : { subject: event.subject }),
            ...(event.time === undefined ? {} : { time: DateTime.formatIso(event.time) }),
        };
        const encoded = yield* Result.try({
            try: (): unknown => eventType.toBuffer({ attribute, data }),
            catch: CloudEventError.formatError(AVRO_MEDIA_TYPE, 'Avro encode failed'),
        });
        if (!Predicate.isUint8Array(encoded)) {
            return yield* Result.fail(CloudEventError.formatError(AVRO_MEDIA_TYPE, 'Avro encoder did not return bytes')());
        }
        return new Uint8Array(encoded.buffer, encoded.byteOffset, encoded.byteLength);
    });

const decodeEvent = (input: Uint8Array): Result.Result<CloudEvent, CloudEventError> =>
    Result.gen(function* () {
        const buffer = yield* toAvscBuffer(input);
        const decoded = yield* Result.try({
            try: (): unknown => eventType.fromBuffer(buffer),
            catch: CloudEventError.formatError(AVRO_MEDIA_TYPE, 'Avro decode failed'),
        });
        if (!Predicate.isObject(decoded) || !Predicate.isObject(decoded['attribute'])) {
            return yield* Result.fail(CloudEventError.invalidEnvelope('avro', 'decoded Avro record missing attribute map')());
        }
        const attrs = decoded['attribute'];
        const specversion = yield* readRequiredString(attrs, 'specversion');
        if (specversion !== CloudEvent.SPEC_VERSION) {
            return yield* Result.fail(CloudEventError.unsupportedSpecVersion(specversion, CloudEvent.SPEC_VERSION)());
        }
        const { id, source, type, datacontenttype, dataschema, subject, rawTime } = yield* Result.all({
            id: readRequiredString(attrs, 'id'),
            source: readRequiredString(attrs, 'source'),
            type: readRequiredString(attrs, 'type'),
            datacontenttype: readOptionalString(attrs, 'datacontenttype'),
            dataschema: readOptionalString(attrs, 'dataschema'),
            subject: readOptionalString(attrs, 'subject'),
            rawTime: readOptionalString(attrs, 'time'),
        });
        const time = rawTime === undefined ? undefined : yield* Result.fromOption(CloudEvent.parseTimestamp(rawTime), CloudEventError.invalidAttribute('time', 'must be a strict RFC 3339 timestamp'));
        const extensions = yield* pipe(
            attrs,
            Record.filter((value, key) => !CloudEvent.STANDARD_ATTRIBUTES.has(key) && value !== null && value !== undefined),
            Record.map((raw, key) => {
                const value = Predicate.isUint8Array(raw) ? new Uint8Array(raw) : raw;
                return CloudEvent.isValidAttributeValue(value) ? Result.succeed(value) : Result.fail(CloudEventError.invalidAttribute(key, 'invalid CloudEvents attribute value in Avro record')());
            }),
            Result.all,
        );
        const data: Option.Option<unknown> = Match.value(decoded['data']).pipe(
            Match.when(Predicate.isNullish, Option.none),
            Match.when(Predicate.isUint8Array, (raw) => {
                const bytes = new Uint8Array(raw);
                if (datacontenttype === undefined || !CloudEvent.isJsonMediaType(datacontenttype)) {
                    return Option.some(bytes);
                }
                const parsed = pipe(
                    Result.try(() => utf8Decoder.decode(bytes)),
                    Result.flatMap(decodeJsonText),
                );
                return Option.some(Result.getOrElse(parsed, () => bytes));
            }),
            Match.when(Array.isArray, (items) => Option.some(items.map(unwrapDataRecord))),
            Match.when(Predicate.isObject, (record) => Option.some(Record.map(record, (entry) => (Predicate.isObject(entry) ? unwrapDataRecord(entry) : entry)))),
            Match.orElse(Option.some),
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
            ...(Option.isSome(data) ? { data: data.value } : {}),
        });
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const AvroFormat = {
    mediaType: AVRO_MEDIA_TYPE,
    frameType: 'binary',
    schema: AVRO_CLOUD_EVENT_SCHEMA,
    encode: encodeEvent,
    decode: decodeEvent,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { AvroFormat };
