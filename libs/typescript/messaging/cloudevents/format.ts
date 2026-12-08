import { Array, Channel, Data, DateTime, Effect, Function, Match, Option, Predicate, Record, Result, Schema, SchemaTransformation, Stream, String, Struct } from 'effect';
import { Base64, JsonArray } from 'effect/encoding';
import { ProtobufDescriptor, ProtobufDescriptorProto, ProtobufMessage } from 'effect/protobuf';
import { Socket } from 'effect/socket';
import { CloudEventError } from '#/errors';
import { CloudEvent } from '#/event';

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
const JsonEvent = Schema.Record(Schema.String, Schema.Unknown).pipe(
    Schema.check(Schema.makeFilter((record) => !(Record.has(record, 'data') && Record.has(record, 'data_base64')), { expected: 'an object holding data or data_base64, not both' })),
    Schema.decodeTo(
        Schema.toType(CloudEvent),
        SchemaTransformation.transformEffect({
            decode: (record) =>
                Result.transposeMapOption(Option.fromNullishOr(record['data_base64']), Schema.decodeUnknownResult(Schema.Uint8ArrayFromBase64)).pipe(
                    Result.flatMap((bytes) =>
                        CloudEvent.fromAttributes(
                            Struct.omit(record, ['data', 'data_base64']),
                            Option.orElse(bytes, () => Record.get(record, 'data')),
                        ),
                    ),
                    Result.mapError(Struct.get('issue')),
                    Effect.fromResult,
                ),
            encode: (event) =>
                Result.all([
                    CloudEvent.encodeAttributes(event.attributes),
                    Result.transposeMapOption(event.data, (value) =>
                        Match.value({ data: value, mediaType: event.mediaType }).pipe(
                            Match.when({ data: Predicate.isUint8Array }, ({ data }) => Result.succeed({ data_base64: Base64.encode(data) })),
                            Match.when({ mediaType: CloudEvent.MediaType.isAnyOf(['Json', 'Unspecified']) }, ({ data }) => Result.succeed({ data })),
                            Match.orElse(({ data }) => Result.map(Schema.decodeUnknownResult(Schema.String)(data), (text) => ({ data: text }))),
                        ),
                    ),
                ]).pipe(
                    Result.map(([attributes, data]) => ({ ...attributes, ...Option.getOrUndefined(data) })),
                    Result.mapError(Struct.get('issue')),
                    Effect.fromResult,
                ),
        }),
    ),
);
const JsonBatch = Schema.Array(JsonEvent);
const ProtoEvent = Schema.Struct({
    id: Schema.String,
    source: Schema.String,
    spec_version: Schema.String,
    type: Schema.String,
    attributes: Schema.Record(Schema.String, Schema.Struct({ attr: ProtoValue })),
    data: Schema.optionalKey(ProtoData),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseJson = (input: string | Uint8Array): Result.Result<unknown, unknown> =>
    Match.value(input).pipe(
        Match.when(Predicate.isString, Schema.decodeResult(CloudEvent.JsonText)),
        Match.orElse((bytes) => CloudEvent.decodeData(bytes, CloudEvent.MediaType.cases.Json.make({}))),
    );

const toProtoEvent = (event: CloudEvent): Result.Result<object, Schema.SchemaError> =>
    Result.transposeMapOption(event.data, (value) =>
        Match.value({ data: value, mediaType: event.mediaType }).pipe(
            Match.when({ data: Predicate.isUint8Array }, ({ data }) => Result.succeed(ProtoData.cases.binary_data.make({ value: data }))),
            Match.when({ data: Schema.is(ProtoAny), mediaType: CloudEvent.MediaType.isAnyOf(['Protobuf', 'Unspecified']) }, ({ data }) => Result.succeed(ProtoData.cases.proto_data.make({ value: data }))),
            Match.when({ mediaType: CloudEvent.MediaType.isAnyOf(['Json', 'Unspecified']) }, ({ data }) => Result.map(Schema.encodeUnknownResult(CloudEvent.JsonText)(data), (text) => ProtoData.cases.text_data.make({ value: text }))),
            Match.orElse(({ data }) => Result.map(Schema.decodeUnknownResult(Schema.String)(data), (text) => ProtoData.cases.text_data.make({ value: text }))),
        ),
    ).pipe(
        Result.flatMap((data) =>
            Schema.encodeResult(ProtoEvent)({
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
        const { attributes, data, spec_version, ...context } = yield* Schema.decodeUnknownResult(ProtoEvent)(message);
        const values = Record.map(attributes, ({ attr }) => attr.value);
        const json = CloudEvent.MediaType.isAnyOf(['Json', 'Unspecified'])(CloudEvent.MediaType.of(Record.get(values, 'datacontenttype').pipe(Option.filter(Predicate.isString), Option.getOrUndefined)));
        const payload = yield* Result.transposeMapOption(
            Option.fromUndefinedOr(data),
            ProtoData.match({
                binary_data: ({ value }) => Result.succeed<unknown>(value),
                text_data: ({ value }) => (json ? Schema.decodeResult(CloudEvent.JsonText)(value) : Result.succeed<unknown>(value)),
                proto_data: ({ value }) => Result.succeed<unknown>(value),
            }),
        );
        return yield* CloudEvent.fromAttributes({ ...values, ...context, specversion: spec_version }, payload);
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

class EventFormat<A = CloudEvent, W extends string | Uint8Array = string | Uint8Array> extends Data.Class<{
    readonly mediaType: string;
    readonly subprotocol: Option.Option<string>;
    readonly encode: (value: A) => Result.Result<W, CloudEventError>;
    readonly decode: (input: string | Uint8Array) => Result.Result<A, CloudEventError>;
}> {
    static readonly of = <Value, Wire extends string | Uint8Array>(
        mediaType: string,
        codec: { readonly encode: (value: Value) => Result.Result<Wire, unknown>; readonly decode: (input: string | Uint8Array) => Result.Result<Value, unknown> },
        subprotocol: Option.Option<string> = Option.none(),
    ): EventFormat<Value, Wire> =>
        new EventFormat({
            mediaType,
            subprotocol,
            encode: Function.flow(codec.encode, Result.mapError(CloudEventError.of({ _tag: 'Malformed' }, mediaType))),
            decode: Function.flow(codec.decode, Result.mapError(CloudEventError.of({ _tag: 'Malformed' }, mediaType))),
        });

    static readonly JsonEvent = JsonEvent;

    static readonly json = EventFormat.of<CloudEvent, string>('application/cloudevents+json', { encode: Schema.encodeResult(Schema.fromJsonString(JsonEvent)), decode: Function.flow(parseJson, Result.flatMap(Schema.decodeUnknownResult(JsonEvent))) }, Option.some('cloudevents.json'));

    static readonly jsonBatch = EventFormat.of<readonly CloudEvent[], string>('application/cloudevents-batch+json', { encode: Schema.encodeResult(Schema.fromJsonString(JsonBatch)), decode: Function.flow(parseJson, Result.flatMap(Schema.decodeUnknownResult(JsonBatch))) });

    static readonly protobufRegistry = Result.getOrThrow(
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

    static readonly #messages = Record.map({ event: 'io.cloudevents.v1.CloudEvent', batch: 'io.cloudevents.v1.CloudEventBatch' }, (name) => Option.getOrThrow(Option.fromUndefinedOr(EventFormat.protobufRegistry.getMessage(name))));

    static readonly protobuf = EventFormat.of<CloudEvent, Uint8Array>(
        'application/cloudevents+protobuf',
        { encode: Function.flow(toProtoEvent, Result.flatMap(ProtobufMessage.encode(EventFormat.#messages.event))), decode: Function.flow(Schema.decodeUnknownResult(Schema.Uint8Array), Result.flatMap(ProtobufMessage.decode(EventFormat.#messages.event)), Result.flatMap(fromProtoEvent)) },
        Option.some('cloudevents.proto'),
    );

    static readonly protobufBatch = EventFormat.of<readonly CloudEvent[], Uint8Array>('application/cloudevents-batch+protobuf', {
        encode: (events) => Result.flatMap(Result.all(events.map(toProtoEvent)), (batch) => ProtobufMessage.encode(EventFormat.#messages.batch)({ events: batch })),
        decode: Function.flow(
            Schema.decodeUnknownResult(Schema.Uint8Array),
            Result.flatMap(ProtobufMessage.decode(EventFormat.#messages.batch)),
            Result.flatMap(Schema.decodeUnknownResult(Schema.Struct({ events: Schema.Array(Schema.Unknown) }))),
            Result.flatMap(({ events }) => Result.all(events.map(fromProtoEvent))),
        ),
    });

    static readonly structured: readonly EventFormat[] = [EventFormat.json, EventFormat.protobuf];

    static readonly batched: readonly EventFormat<readonly CloudEvent[]>[] = [EventFormat.jsonBatch, EventFormat.protobufBatch];

    static readonly decodeJsonStream = <E, R>(bytes: Stream.Stream<Uint8Array, E, R>, options?: JsonArray.DecodeOptions): Stream.Stream<CloudEvent, E | CloudEventError, R> =>
        bytes.pipe(
            Stream.pipeThroughChannel(JsonArray.decode<E>(options)),
            Stream.catchTag('JsonArrayError', (error) => Stream.fail(CloudEventError.of({ _tag: 'Malformed' }, EventFormat.jsonBatch.mediaType)(error))),
            Stream.mapEffect((value) => Schema.decodeUnknownEffect(JsonEvent)(value).pipe(Effect.mapError(CloudEventError.of({ _tag: 'Malformed' }, EventFormat.jsonBatch.mediaType)))),
        );

    static readonly encodeJsonStream = <E, R>(events: Stream.Stream<CloudEvent, E, R>): Stream.Stream<Uint8Array, E | CloudEventError, R> =>
        events.pipe(
            Stream.mapEffect((event) => Schema.encodeEffect(JsonEvent)(event).pipe(Effect.mapError(CloudEventError.of({ _tag: 'Malformed' }, EventFormat.jsonBatch.mediaType)))),
            Stream.pipeThroughChannel(JsonArray.encode<E | CloudEventError>()),
            Stream.catchTag('JsonArrayError', (error) => Stream.fail(CloudEventError.of({ _tag: 'Malformed' }, EventFormat.jsonBatch.mediaType)(error))),
        );

    // --- [WEBSOCKET]

    static readonly #protocols = EventFormat.structured.flatMap((format) => Option.toArray(format.subprotocol));

    static readonly negotiate = (offered: string | readonly string[], supported: readonly EventFormat[] = EventFormat.structured): Option.Option<EventFormat> =>
        Array.findFirst(Array.ensure(offered).flatMap(String.split(',')).map(String.trim), (candidate) => Array.findFirst(supported, (format) => Option.contains(format.subprotocol, candidate)));
    static readonly makeWebSocket = (url: string | Effect.Effect<string>, options?: Parameters<typeof Socket.makeWebSocket>[1]) => Socket.makeWebSocket(url, { protocols: EventFormat.#protocols, ...options });
    static readonly layerWebSocket = (url: string | Effect.Effect<string>, options?: Parameters<typeof Socket.layerWebSocket>[1]) => Socket.layerWebSocket(url, { protocols: EventFormat.#protocols, ...options });

    stream(socket: Socket.Socket): Stream.Stream<A, Socket.SocketError | CloudEventError> {
        return Stream.mapEffect(Socket.toStream(socket), Function.flow(this.decode, Effect.fromResult));
    }

    channel<IE = never>(socket: Socket.Socket): Channel.Channel<Array.NonEmptyReadonlyArray<A>, Socket.SocketError | CloudEventError | IE, void, Array.NonEmptyReadonlyArray<A | Socket.CloseEvent>, IE> {
        return Channel.identity<Array.NonEmptyReadonlyArray<A | Socket.CloseEvent>, IE, unknown>().pipe(
            Channel.mapEffect((chunk) => Effect.forEach(chunk, (item): Effect.Effect<W | Socket.CloseEvent, CloudEventError> => (Socket.isCloseEvent(item) ? Effect.succeed(item) : Effect.fromResult(this.encode(item))))),
            Channel.pipeTo(Socket.toChannel<CloudEventError | IE>(socket)),
            Channel.mapEffect(Effect.forEach(Function.flow(this.decode, Effect.fromResult))),
        );
    }

    send(socket: Socket.Socket, values: Array.NonEmptyReadonlyArray<A>) {
        return Effect.forEach(values, Function.flow(this.encode, Effect.fromResult)).pipe(
            Effect.zipWith(socket.writer, (frames, writer) => writer.writeAll(frames)),
            Effect.flatten,
            Effect.scoped,
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { EventFormat };
