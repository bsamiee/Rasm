import { DateTime, flow, Match, Option, Predicate, Record, Result, Schema, SchemaTransformation, Struct } from 'effect';
import { ProtobufDescriptor, ProtobufDescriptorProto, ProtobufMessage } from 'effect/protobuf';
import { CloudEvent } from '#/event';
import { EventFormat } from '#/format';

// --- [VALUES] --------------------------------------------------------------------------

const { LABEL_OPTIONAL, LABEL_REPEATED } = ProtobufDescriptor.FieldDescriptorProto_Label;
const { TYPE_BOOL, TYPE_BYTES, TYPE_INT32, TYPE_INT64, TYPE_MESSAGE, TYPE_STRING } = ProtobufDescriptor.FieldDescriptorProto_Type;

const message = (name: string, fields: Record.ReadonlyRecord<string, Omit<ProtobufDescriptorProto.FieldDescriptorProto, 'name' | 'number'>>, rest?: Omit<ProtobufDescriptorProto.DescriptorProto, 'name' | 'field'>): ProtobufDescriptorProto.DescriptorProto => ({
    name,
    field: Record.toEntries(fields).map(([field, shape], index) => ({ name: field, number: index + 1, label: LABEL_OPTIONAL, ...shape })),
    ...rest,
});
const definition = Result.getOrThrow(
    ProtobufDescriptor.make([
        { name: 'google/protobuf/timestamp.proto', package: 'google.protobuf', syntax: 'proto3', message_type: [message('Timestamp', { seconds: { type: TYPE_INT64, options: { jstype: ProtobufDescriptorProto.FieldOptions_JSType.JS_NUMBER } }, nanos: { type: TYPE_INT32 } })] },
        { name: 'google/protobuf/any.proto', package: 'google.protobuf', syntax: 'proto3', message_type: [message('Any', { type_url: { type: TYPE_STRING }, value: { type: TYPE_BYTES } })] },
        {
            name: 'cloudevents.proto',
            package: 'io.cloudevents.v1',
            syntax: 'proto3',
            dependency: ['google/protobuf/any.proto', 'google/protobuf/timestamp.proto'],
            message_type: [
                message(
                    'CloudEvent',
                    {
                        ...Struct.Record(['id', 'source', 'spec_version', 'type'], { type: TYPE_STRING }),
                        attributes: { type: TYPE_MESSAGE, label: LABEL_REPEATED, type_name: '.io.cloudevents.v1.CloudEvent.AttributesEntry' },
                        binary_data: { type: TYPE_BYTES, oneof_index: 0 },
                        text_data: { type: TYPE_STRING, oneof_index: 0 },
                        proto_data: { type: TYPE_MESSAGE, type_name: '.google.protobuf.Any', oneof_index: 0 },
                    },
                    {
                        oneof_decl: [{ name: 'data' }],
                        nested_type: [
                            message('AttributesEntry', { key: { type: TYPE_STRING }, value: { type: TYPE_MESSAGE, type_name: '.io.cloudevents.v1.CloudEvent.CloudEventAttributeValue' } }, { options: { map_entry: true } }),
                            message(
                                'CloudEventAttributeValue',
                                Record.map(
                                    { ce_boolean: { type: TYPE_BOOL }, ce_integer: { type: TYPE_INT32 }, ce_string: { type: TYPE_STRING }, ce_bytes: { type: TYPE_BYTES }, ce_uri: { type: TYPE_STRING }, ce_uri_ref: { type: TYPE_STRING }, ce_timestamp: { type: TYPE_MESSAGE, type_name: '.google.protobuf.Timestamp' } },
                                    (shape) => ({ ...shape, oneof_index: 0 }),
                                ),
                                { oneof_decl: [{ name: 'attr' }] },
                            ),
                        ],
                    },
                ),
                message('CloudEventBatch', { events: { type: TYPE_MESSAGE, label: LABEL_REPEATED, type_name: '.io.cloudevents.v1.CloudEvent' } }),
            ],
        },
    ]),
);
const descriptors = Record.map({ event: 'io.cloudevents.v1.CloudEvent', batch: 'io.cloudevents.v1.CloudEventBatch' }, (name) => Option.getOrThrow(Option.fromUndefinedOr(definition.getMessage(name))));

// --- [TYPES] ---------------------------------------------------------------------------

const Timestamp = Schema.Struct({ seconds: Schema.Int.check(Schema.isBetween({ minimum: -62_135_596_800, maximum: 253_402_300_799 })), nanos: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 999_999_999 })) }).pipe(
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
const Any = Schema.Struct({ typeUrl: Schema.String, value: Schema.Uint8Array }).pipe(Schema.encodeKeys({ typeUrl: 'type_url' }));
const Attribute = Schema.TaggedUnion({ ce_boolean: { value: Schema.Boolean }, ce_integer: { value: Schema.Int }, ...Struct.Record(['ce_string', 'ce_uri', 'ce_uri_ref'], { value: Schema.String }), ce_bytes: { value: Schema.Uint8Array }, ce_timestamp: { value: Timestamp } });
const EventData = Schema.TaggedUnion({ binary_data: { value: Schema.Uint8Array }, text_data: { value: Schema.String }, proto_data: { value: Any } });
const Event = Schema.Struct({ ...Struct.Record(['id', 'source', 'spec_version', 'type'], Schema.String), attributes: Schema.Record(Schema.String, Schema.Struct({ attr: Attribute })), data: Schema.optionalKey(EventData) });
const Batch = Schema.Struct({ events: Schema.Array(Schema.Unknown) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const isAny = Schema.is(Any);
const encodeJson = Schema.encodeUnknownResult(Schema.fromJsonString(Schema.Unknown));
const encodeEvent = Schema.encodeUnknownResult(Event);
const decodeEvent = Schema.decodeUnknownResult(Event);
const decodeBatch = Schema.decodeUnknownResult(Batch);
const decodeBytes = Schema.decodeUnknownResult(Schema.Uint8Array);

const attributeCase = Match.type<CloudEvent['extensions'][string]>().pipe(
    Match.when(Predicate.isBoolean, () => 'ce_boolean'),
    Match.when(Predicate.isNumber, () => 'ce_integer'),
    Match.when(Predicate.isUint8Array, () => 'ce_bytes'),
    Match.when(DateTime.isDateTime, () => 'ce_timestamp'),
    Match.orElse(() => 'ce_string'),
);

const toMessage = (event: CloudEvent): Result.Result<object, unknown> =>
    Result.gen(function* () {
        const any = event.data.pipe(
            Option.filter(isAny),
            Option.map((value) => ({ data: EventData.cases.proto_data.make({ value }) })),
        );
        const content: Option.Option<{ readonly data: typeof EventData.Type; readonly datacontenttype?: string }> = Option.isSome(any)
            ? any
            : yield* event
                  .payload()
                  .pipe(
                      Result.flatMap(
                          Result.transposeMapOption(
                              Match.valueTags({
                                  Binary: ({ bytes }) => Result.succeed({ data: EventData.cases.binary_data.make({ value: bytes }) }),
                                  Text: ({ text }) => Result.succeed({ data: EventData.cases.text_data.make({ value: text }) }),
                                  Json: ({ value }) =>
                                      event.datacontenttype === undefined && Predicate.isString(value) ? Result.succeed({ data: EventData.cases.text_data.make({ value }) }) : Result.map(encodeJson(value), (text) => ({ datacontenttype: 'application/json', data: EventData.cases.text_data.make({ value: text }) })),
                              }),
                          ),
                      ),
                  );
        const { data, ...implied } = Option.getOrElse(content, () => ({ data: undefined }));
        const attributes: CloudEvent['extensions'] = { ...implied, ...Struct.omit(event.attributes(), ['specversion', 'id', 'source', 'type']) };
        return yield* encodeEvent({ ...Struct.pick(event, ['id', 'source', 'type']), spec_version: event.specversion, attributes: Record.map(attributes, (value, name) => ({ attr: { _tag: name === 'dataschema' ? 'ce_uri' : attributeCase(value), value } })), ...(data !== undefined && { data }) });
    });

const fromMessage = (wire: unknown): Result.Result<CloudEvent, unknown> =>
    Result.gen(function* () {
        const { attributes, data, spec_version: specversion, ...context } = yield* decodeEvent(wire);
        const values = Record.map(attributes, ({ attr }) => attr.value);
        const contentType = values['datacontenttype'];
        const value = data?._tag === 'text_data' && Predicate.isString(contentType) ? yield* CloudEvent.decodeData(data.value, contentType) : data?.value;
        return yield* CloudEvent.fromAttributes({ ...values, ...context, specversion }, Option.fromUndefinedOr(value));
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const ProtobufFormat = new EventFormat({
    suffix: 'protobuf',
    subprotocol: 'cloudevents.proto',
    definition,
    event: { encode: flow(toMessage, Result.flatMap(ProtobufMessage.encode(descriptors.event))), decode: flow(decodeBytes, Result.flatMap(ProtobufMessage.decode(descriptors.event)), Result.flatMap(fromMessage)) },
    batch: {
        encode: (events) => Result.flatMap(Result.all(events.map(toMessage)), (batch) => ProtobufMessage.encode(descriptors.batch)({ events: batch })),
        decode: flow(
            decodeBytes,
            Result.flatMap(ProtobufMessage.decode(descriptors.batch)),
            Result.flatMap(decodeBatch),
            Result.flatMap(({ events }) => Result.all(events.map(fromMessage))),
        ),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProtobufFormat };
