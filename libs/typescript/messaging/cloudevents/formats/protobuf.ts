import { DateTime, flow, Match, Option, Predicate, Record, Result, Schema, SchemaTransformation, Struct } from 'effect';
import { ProtobufDescriptor, ProtobufDescriptorProto } from 'effect/protobuf';
import { MIMEType } from 'whatwg-mimetype';
import { CloudEvent } from '#/event';
import { EventFormat } from '#/format';
import { protobufDefinition } from '#/protobuf-definition';

// --- [VALUES] --------------------------------------------------------------------------

const MESSAGE = 'application/protobuf';
const contextFields = ['id', 'source', 'spec_version', 'type'] as const;
const DEFAULT_SCHEME = /^https:\/\//iv;

const { LABEL_OPTIONAL, LABEL_REPEATED } = ProtobufDescriptor.FieldDescriptorProto_Label;
const { TYPE_BOOL, TYPE_BYTES, TYPE_INT32, TYPE_INT64, TYPE_MESSAGE, TYPE_STRING } = ProtobufDescriptor.FieldDescriptorProto_Type;

// --- [TYPES] ---------------------------------------------------------------------------

const Timestamp = Schema.Struct({ seconds: Schema.Int.check(Schema.isBetween({ minimum: -62_135_596_800, maximum: 253_402_300_799 })), nanos: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 999_999_999 })) }).pipe(
    Schema.decodeTo(Schema.DateTimeUtc, SchemaTransformation.transform({ decode: ({ seconds, nanos }) => DateTime.makeUnsafe(seconds * 1000 + Math.trunc(nanos / 1_000_000)), encode: (instant) => ({ seconds: DateTime.toEpochSeconds(instant), nanos: DateTime.getPartUtc(instant, 'millisecond') * 1_000_000 }) })),
);

const Attribute = Schema.TaggedUnion({ ce_boolean: { value: Schema.Boolean }, ce_integer: { value: Schema.Int }, ...Struct.Record(['ce_string', 'ce_uri', 'ce_uri_ref'], { value: Schema.String }), ce_bytes: { value: Schema.Uint8Array }, ce_timestamp: { value: Timestamp } });
const EventData = Schema.TaggedUnion({ binary_data: { value: Schema.Uint8Array }, text_data: { value: Schema.String }, proto_data: { value: Schema.Struct({ type_url: Schema.String, value: Schema.Uint8Array }) } });
const Message = Schema.Struct({ ...Struct.Record(contextFields, Schema.String), attributes: Schema.Record(Schema.String, Schema.Struct({ attr: Attribute })), data: Schema.optionalKey(EventData) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeJson = Schema.encodeUnknownResult(Schema.fromJsonString(Schema.Unknown));

const attribute = Match.fn((value: CloudEvent['extensions'][string], _name: string) => value).pipe(
    Match.when(Predicate.isBoolean, (value) => Attribute.cases.ce_boolean.make({ value })),
    Match.when(Predicate.isNumber, (value) => Attribute.cases.ce_integer.make({ value })),
    Match.when(Predicate.isUint8Array, (value) => Attribute.cases.ce_bytes.make({ value })),
    Match.when(Predicate.isString, (value, _, name) => (name === 'dataschema' ? Attribute.cases.ce_uri : Attribute.cases.ce_string).make({ value })),
    Match.orElse((value) => Attribute.cases.ce_timestamp.make({ value })),
);

const isMessage = (contentType: unknown): contentType is string => Predicate.isString(contentType) && MIMEType.parse(contentType)?.essence === MESSAGE;

const toMessage = (event: CloudEvent) =>
    Result.gen(function* () {
        const content = yield* Result.transposeMapOption(
            yield* event.payload(),
            Match.valueTags({
                Binary: ({ bytes }) => Result.succeed({ data: event.dataschema !== undefined && isMessage(event.datacontenttype) ? EventData.cases.proto_data.make({ value: { type_url: event.dataschema.replace(DEFAULT_SCHEME, ''), value: bytes } }) : EventData.cases.binary_data.make({ value: bytes }) }),
                Text: ({ text }) => Result.succeed({ data: EventData.cases.text_data.make({ value: text }) }),
                Json: ({ value }) => (event.datacontenttype === undefined && Predicate.isString(value) ? Result.succeed({ data: EventData.cases.text_data.make({ value }) }) : Result.map(encodeJson(value), (text) => ({ data: EventData.cases.text_data.make({ value: text }), datacontenttype: 'application/json' }))),
            }),
        );
        const { data, ...impliedAttributes } = Option.getOrElse(content, () => ({ data: undefined }));
        const attributes: CloudEvent['extensions'] = { ...impliedAttributes, ...Struct.omit(event.attributes(), ['specversion', 'id', 'source', 'type']) };
        return { ...Struct.pick(event, ['id', 'source', 'type']), spec_version: event.specversion, attributes: Record.map(attributes, (value, name) => ({ attr: attribute(value, name) })), ...(data !== undefined && { data }) };
    });

const fromMessage = ({ attributes, data, spec_version, ...context }: typeof Message.Type) =>
    Result.gen(function* () {
        const values = Record.map(attributes, ({ attr }) => attr.value);
        const contentType = Option.getOrUndefined(Option.filter(Record.get(values, 'datacontenttype'), Predicate.isString));
        const content = yield* Result.transposeMapOption(
            Option.fromUndefinedOr(data),
            EventData.match({
                binary_data: ({ value }) => Result.succeed({ value, impliedAttributes: {} }),
                text_data: ({ value: text }) => Result.map(CloudEvent.decodeData(text, contentType), (value) => ({ value, impliedAttributes: {} })),
                proto_data: ({ value: { type_url: typeUrl, value } }) => Result.succeed({ value, impliedAttributes: { datacontenttype: isMessage(contentType) ? contentType : MESSAGE, dataschema: typeUrl.includes('://') ? typeUrl : `https://${typeUrl}` } }),
            }),
        );
        return yield* CloudEvent.fromAttributes({ ...values, ...Option.getOrUndefined(content)?.impliedAttributes, ...context, specversion: spec_version }, Option.map(content, Struct.get('value')));
    });

const message = (name: string, fields: Record.ReadonlyRecord<string, Omit<ProtobufDescriptorProto.FieldDescriptorProto, 'name' | 'number'>>, rest?: Omit<ProtobufDescriptorProto.DescriptorProto, 'name' | 'field'>): ProtobufDescriptorProto.DescriptorProto => ({
    name,
    field: Record.toEntries(fields).map(([field, shape], index) => ({ name: field, number: index + 1, label: LABEL_OPTIONAL, ...shape })),
    ...rest,
});

// --- [COMPOSITION] ---------------------------------------------------------------------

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
                        ...Struct.Record(contextFields, { type: TYPE_STRING }),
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

const Event = EventFormat.record(Message, fromMessage, toMessage);
const single = protobufDefinition(descriptors.event, Event).data;
const batch = protobufDefinition(descriptors.batch, Schema.Struct({ events: Schema.Array(Event) })).data;
const encodeBatch = Schema.encodeResult(batch);

const ProtobufFormat = new EventFormat({
    suffix: 'protobuf',
    subprotocol: 'cloudevents.proto',
    definition,
    event: { encode: Schema.encodeResult(single), decode: Schema.decodeUnknownResult(single) },
    batch: { encode: (events) => encodeBatch({ events }), decode: flow(Schema.decodeUnknownResult(batch), Result.map(Struct.get('events'))) },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProtobufFormat };
