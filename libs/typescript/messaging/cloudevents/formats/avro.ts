import avsc from 'avsc';
import { DateTime, flow, Option, Predicate, Record, Result, Schema, SchemaTransformation, Struct } from 'effect';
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

const EventRecord = EventFormat.record(
    Schema.Struct({ attribute: Schema.Record(Schema.String, Schema.Unknown), data: Schema.Unknown }),
    ({ attribute, data }) =>
        Result.gen(function* () {
            const value = yield* decodeData(data);
            const contentType = attribute['datacontenttype'];
            return yield* CloudEvent.fromAttributes(attribute, Predicate.isUint8Array(value) && Predicate.isString(contentType) ? Option.some(yield* CloudEvent.decodeData(value, contentType)) : Option.fromNullOr(value));
        }),
    (event) => {
        const attribute = Record.map(event.attributes(), (value) => (DateTime.isDateTime(value) ? DateTime.formatIso(value) : value));
        const data = event.data.pipe(Option.filter(Predicate.isNotNull), Option.flatMap(encodeData));
        return Option.match(data, {
            onSome: (value) => Result.succeed({ attribute, data: value }),
            onNone: () => Result.map(event.body(), (body) => ({ attribute: { ...attribute, ...Record.getSomes({ datacontenttype: Option.map(body, Struct.get('contentType')) }) }, data: Option.getOrNull(Option.map(body, Struct.get('bytes'))) })),
        });
    },
);

class AvroEventFormat extends EventFormat<Uint8Array, typeof definition> {
    readonly record = EventRecord;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeData = Schema.encodeUnknownOption(EventData);
const decodeData = Schema.decodeUnknownResult(EventData);
const decodeBytes = Schema.decodeUnknownResult(Schema.Uint8Array);

// --- [COMPOSITION] ---------------------------------------------------------------------

const AvroFormat = new AvroEventFormat({
    suffix: 'avro',
    definition,
    subprotocol: 'cloudevents.avro',
    event: {
        encode: flow(
            Schema.encodeResult(EventRecord),
            Result.flatMap((record) => Result.try((): Uint8Array => definition.toBuffer(record))),
        ),
        decode: flow(
            decodeBytes,
            Result.flatMap((bytes) => Result.try((): unknown => definition.fromBuffer(bytes))),
            Result.flatMap(Schema.decodeUnknownResult(EventRecord)),
        ),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { AvroFormat };
