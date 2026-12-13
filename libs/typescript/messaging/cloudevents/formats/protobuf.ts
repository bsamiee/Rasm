import { DateTime, Function, Match, Option, Predicate, Record, Result, Schema, SchemaTransformation, Struct } from 'effect';
import { ProtobufDescriptor, ProtobufDescriptorProto, ProtobufMessage } from 'effect/protobuf';
import { CloudEvent } from '#/event';
import { EventFormat } from '#/format';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { LABEL_OPTIONAL, LABEL_REPEATED } = ProtobufDescriptor.FieldDescriptorProto_Label;
const { TYPE_BOOL, TYPE_BYTES, TYPE_INT32, TYPE_INT64, TYPE_MESSAGE, TYPE_STRING } = ProtobufDescriptor.FieldDescriptorProto_Type;
const numbered = (...fields: readonly Omit<ProtobufDescriptorProto.FieldDescriptorProto, 'number'>[]): readonly ProtobufDescriptorProto.FieldDescriptorProto[] => fields.map((field, index) => ({ label: LABEL_OPTIONAL, ...field, number: index + 1 }));

// --- [MODELS] --------------------------------------------------------------------------

const ProtoTimestamp = Schema.Struct({ seconds: Schema.Int.check(Schema.isBetween({ minimum: -62_135_596_800, maximum: 253_402_300_799 })), nanos: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 999_999_999 })) }).pipe(
    Schema.decodeTo(
        Schema.DateTimeUtc,
        SchemaTransformation.transform({
            decode: ({ seconds, nanos }) => DateTime.makeUnsafe(seconds * 1000 + Math.trunc(nanos / 1_000_000)),
            encode: (instant) => {
                const seconds = Math.floor(DateTime.toEpochMillis(instant) / 1000);
                return { seconds, nanos: (DateTime.toEpochMillis(instant) - seconds * 1000) * 1_000_000 };
            },
        }),
    ),
);
const ProtoValue = Schema.TaggedUnion({
    ce_boolean: { value: Schema.Boolean },
    ce_integer: { value: CloudEvent.Integer },
    ce_string: { value: CloudEvent.String },
    ce_bytes: { value: Schema.Uint8Array },
    ce_uri: { value: CloudEvent.Uri },
    ce_uri_ref: { value: CloudEvent.UriReference },
    ce_timestamp: { value: ProtoTimestamp },
});
const ProtoAny = Schema.Struct({ typeUrl: Schema.String, value: Schema.Uint8Array }).pipe(Schema.encodeKeys({ typeUrl: 'type_url' }));
const ProtoData = Schema.TaggedUnion({
    binary_data: { value: Schema.Uint8Array },
    text_data: { value: Schema.String },
    proto_data: { value: ProtoAny },
});
const ProtoEvent = Schema.Struct({
    id: Schema.String,
    source: Schema.String,
    spec_version: Schema.String,
    type: Schema.String,
    attributes: Schema.Record(Schema.String, Schema.Struct({ attr: ProtoValue })),
    data: Schema.optionalKey(ProtoData),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const isProtoAny = Schema.is(ProtoAny);
const encodeJson = Schema.encodeUnknownResult(CloudEvent.JsonText);
const decodeString = Schema.decodeUnknownResult(Schema.String);
const encodeEvent = Schema.encodeResult(ProtoEvent);
const decodeEvent = Schema.decodeUnknownResult(ProtoEvent);
const decodeJson = Schema.decodeResult(CloudEvent.JsonText);

const toProtoEvent = (event: CloudEvent): Result.Result<object, Schema.SchemaError> =>
    Result.transposeMapOption(event.data, (value) =>
        Match.value({ data: value, mediaType: event.mediaType }).pipe(
            Match.when({ data: Predicate.isUint8Array }, ({ data }) => Result.succeed(ProtoData.cases.binary_data.make({ value: data }))),
            Match.when({ data: isProtoAny, mediaType: Match.is('Protobuf', 'Unspecified') }, ({ data }) => Result.succeed(ProtoData.cases.proto_data.make({ value: data }))),
            Match.when({ mediaType: Match.is('Json', 'Unspecified') }, ({ data }) => Result.map(encodeJson(data), (text) => ProtoData.cases.text_data.make({ value: text }))),
            Match.orElse(({ data }) => Result.map(decodeString(data), (text) => ProtoData.cases.text_data.make({ value: text }))),
        ),
    ).pipe(
        Result.flatMap((data) =>
            encodeEvent({
                id: event.id,
                source: event.source,
                spec_version: event.specversion,
                type: event.type,
                attributes: {
                    ...Record.map(Struct.omit(event.attributes, ['specversion', 'id', 'source', 'type']), (attribute) => ({
                        attr: Match.value(attribute).pipe(
                            Match.when(Predicate.isBoolean, (flag) => ProtoValue.cases.ce_boolean.make({ value: flag })),
                            Match.when(Predicate.isNumber, (integer) => ProtoValue.cases.ce_integer.make({ value: integer })),
                            Match.when(Predicate.isUint8Array, (bytes) => ProtoValue.cases.ce_bytes.make({ value: bytes })),
                            Match.when(DateTime.isDateTime, (instant) => ProtoValue.cases.ce_timestamp.make({ value: instant })),
                            Match.orElse((text) => ProtoValue.cases.ce_string.make({ value: text })),
                        ),
                    })),
                    ...Record.getSomes({ dataschema: Option.map(Option.fromUndefinedOr(event.dataschema), (uri) => ({ attr: ProtoValue.cases.ce_uri.make({ value: uri }) })) }),
                },
                ...Record.getSomes({ data }),
            }),
        ),
    );

const fromProtoEvent = (message: unknown): Result.Result<CloudEvent, unknown> =>
    Result.gen(function* () {
        const { attributes, data, spec_version, ...context } = yield* decodeEvent(message);
        const values = Record.map(attributes, ({ attr }) => attr.value);
        const mediaType = CloudEvent.MediaType.of(Record.get(values, 'datacontenttype').pipe(Option.filter(Predicate.isString), Option.getOrUndefined));
        const json = mediaType === 'Json' || mediaType === 'Unspecified';
        const payload = yield* Result.transposeMapOption(
            Option.fromUndefinedOr(data),
            ProtoData.match({
                binary_data: ({ value }) => Result.succeed<unknown>(value),
                text_data: ({ value }) => (json ? decodeJson(value) : Result.succeed<unknown>(value)),
                proto_data: ({ value }) => Result.succeed<unknown>(value),
            }),
        );
        return yield* CloudEvent.fromAttributes({ ...values, ...context, specversion: spec_version }, payload);
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const registry = Result.getOrThrow(
    ProtobufDescriptor.make([
        {
            name: 'google/protobuf/timestamp.proto',
            package: 'google.protobuf',
            syntax: 'proto3',
            message_type: [{ name: 'Timestamp', field: numbered({ name: 'seconds', type: TYPE_INT64, options: { jstype: ProtobufDescriptorProto.FieldOptions_JSType.JS_NUMBER } }, { name: 'nanos', type: TYPE_INT32 }) }],
        },
        {
            name: 'google/protobuf/any.proto',
            package: 'google.protobuf',
            syntax: 'proto3',
            message_type: [{ name: 'Any', field: numbered({ name: 'type_url', type: TYPE_STRING }, { name: 'value', type: TYPE_BYTES }) }],
        },
        {
            name: 'cloudevents.proto',
            package: 'io.cloudevents.v1',
            syntax: 'proto3',
            dependency: ['google/protobuf/any.proto', 'google/protobuf/timestamp.proto'],
            message_type: [
                {
                    name: 'CloudEvent',
                    field: numbered(
                        { name: 'id', type: TYPE_STRING },
                        { name: 'source', type: TYPE_STRING },
                        { name: 'spec_version', type: TYPE_STRING },
                        { name: 'type', type: TYPE_STRING },
                        { name: 'attributes', type: TYPE_MESSAGE, label: LABEL_REPEATED, type_name: '.io.cloudevents.v1.CloudEvent.AttributesEntry' },
                        { name: 'binary_data', type: TYPE_BYTES, oneof_index: 0 },
                        { name: 'text_data', type: TYPE_STRING, oneof_index: 0 },
                        { name: 'proto_data', type: TYPE_MESSAGE, type_name: '.google.protobuf.Any', oneof_index: 0 },
                    ),
                    oneof_decl: [{ name: 'data' }],
                    nested_type: [
                        { name: 'AttributesEntry', options: { map_entry: true }, field: numbered({ name: 'key', type: TYPE_STRING }, { name: 'value', type: TYPE_MESSAGE, type_name: '.io.cloudevents.v1.CloudEvent.CloudEventAttributeValue' }) },
                        {
                            name: 'CloudEventAttributeValue',
                            oneof_decl: [{ name: 'attr' }],
                            field: numbered(
                                { name: 'ce_boolean', type: TYPE_BOOL, oneof_index: 0 },
                                { name: 'ce_integer', type: TYPE_INT32, oneof_index: 0 },
                                { name: 'ce_string', type: TYPE_STRING, oneof_index: 0 },
                                { name: 'ce_bytes', type: TYPE_BYTES, oneof_index: 0 },
                                { name: 'ce_uri', type: TYPE_STRING, oneof_index: 0 },
                                { name: 'ce_uri_ref', type: TYPE_STRING, oneof_index: 0 },
                                { name: 'ce_timestamp', type: TYPE_MESSAGE, type_name: '.google.protobuf.Timestamp', oneof_index: 0 },
                            ),
                        },
                    ],
                },
                { name: 'CloudEventBatch', field: numbered({ name: 'events', type: TYPE_MESSAGE, label: LABEL_REPEATED, type_name: '.io.cloudevents.v1.CloudEvent' }) },
            ],
        },
    ]),
);

const messages = Record.map({ event: 'io.cloudevents.v1.CloudEvent', batch: 'io.cloudevents.v1.CloudEventBatch' }, (name) => Option.getOrThrow(Option.fromUndefinedOr(registry.getMessage(name))));

const ProtobufFormat = {
    registry,
    event: EventFormat.of<CloudEvent, Uint8Array>(
        'application/cloudevents+protobuf',
        { encode: Function.flow(toProtoEvent, Result.flatMap(ProtobufMessage.encode(messages.event))), decode: Function.flow(Schema.decodeUnknownResult(Schema.Uint8Array), Result.flatMap(ProtobufMessage.decode(messages.event)), Result.flatMap(fromProtoEvent)) },
        Option.some('cloudevents.proto'),
    ),
    batch: EventFormat.of<readonly CloudEvent[], Uint8Array>('application/cloudevents-batch+protobuf', {
        encode: (events) => Result.flatMap(Result.all(events.map(toProtoEvent)), (batch) => ProtobufMessage.encode(messages.batch)({ events: batch })),
        decode: Function.flow(
            Schema.decodeUnknownResult(Schema.Uint8Array),
            Result.flatMap(ProtobufMessage.decode(messages.batch)),
            Result.flatMap(Schema.decodeUnknownResult(Schema.Struct({ events: Schema.Array(Schema.Unknown) }))),
            Result.flatMap(({ events }) => Result.all(events.map(fromProtoEvent))),
        ),
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProtobufFormat };
