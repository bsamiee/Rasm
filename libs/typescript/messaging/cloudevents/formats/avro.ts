import avsc from 'avsc';
import { DateTime, Option, Predicate, Record, Result, Schema, SchemaTransformation, Struct } from 'effect';
import { CloudEvent } from '#/event';
import { EventFormat } from '#/format';

// --- [VALUES] --------------------------------------------------------------------------

const definition = avsc.Type.forSchema(
    avsc.readSchema(`@namespace("io.cloudevents") record AvroCloudEvent {
        map<union { null, boolean, int, string, bytes }> attribute;
        union { bytes, null, boolean, map<union { null, boolean, record AvroCloudEventData { map<union { null, boolean, map<AvroCloudEventData>, array<AvroCloudEventData>, double, string }> value; }, double, string }>, array<AvroCloudEventData>, double, string } data;
    }`),
);

// --- [TYPES] ---------------------------------------------------------------------------

interface JsonRecord {
    readonly [name: string]: Schema.Json | JsonRecord | readonly JsonRecord[];
}
const Text = Schema.String.check(Schema.makeFilter((text) => text.isWellFormed(), { expected: 'string that UTF-8 can hold' }));
const map = <Value extends Schema.Top>(value: Value) => Schema.Record(Schema.String, value).check(Schema.isPropertyNames(Text));
const Scalars = [Schema.Null, Schema.Boolean, Schema.Finite, Text] as const;
const Nested = Schema.suspend((): Schema.Codec<JsonRecord, unknown> => JsonRecord);
const Entries = map(Schema.Union([...Scalars, Schema.Array(Nested), map(Nested)]));
const JsonRecord = Schema.Struct({ value: Entries }).pipe(Schema.decodeTo(Schema.toType(Entries), SchemaTransformation.transform({ decode: ({ value }) => value, encode: (value) => ({ value }) })));
const EventData = Schema.Union([Schema.Uint8Array, ...Scalars, Schema.Array(JsonRecord), map(Schema.Union([...Scalars, JsonRecord]))]);
const Envelope = Schema.Struct({ attribute: Schema.Record(Schema.String, Schema.Unknown), data: EventData });

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeData = Schema.encodeUnknownOption(EventData);
const decodeEnvelope = Schema.decodeUnknownResult(Envelope);

// --- [COMPOSITION] ---------------------------------------------------------------------

const AvroFormat = new EventFormat({
    suffix: 'avro',
    definition,
    subprotocol: 'cloudevents.avro',
    event: {
        encode: (event) =>
            Result.gen(function* () {
                const native = event.data.pipe(Option.filter(Predicate.isNotNull), Option.flatMap(encodeData));
                const body = Option.isSome(native) ? Option.none() : yield* event.body();
                const attribute = { ...Record.map(event.attributes(), (value) => (DateTime.isDateTime(value) ? DateTime.formatIso(value) : value)), ...Record.getSomes({ datacontenttype: Option.flatMapNullishOr(body, Struct.get('contentType')) }) };
                return yield* Result.try((): Uint8Array =>
                    definition.toBuffer({
                        attribute,
                        data: native.pipe(
                            Option.orElse(() => Option.map(body, Struct.get('bytes'))),
                            Option.getOrNull,
                        ),
                    }),
                );
            }),
        decode: (input) =>
            Result.gen(function* () {
                const bytes = yield* Schema.decodeUnknownResult(Schema.Uint8Array)(input);
                const { attribute, data } = yield* Result.flatMap(
                    Result.try((): unknown => definition.fromBuffer(bytes)),
                    decodeEnvelope,
                );
                const contentType = attribute['datacontenttype'];
                return yield* CloudEvent.fromAttributes(attribute, Predicate.isUint8Array(data) && Predicate.isString(contentType) ? Option.some(yield* CloudEvent.decodeData(data, contentType)) : Option.fromNullOr(data));
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { AvroFormat };
