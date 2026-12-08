import avsc from 'avsc';
import { Function, Match, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import { CloudEvent } from '#/event';
import { EventFormat } from '#/format';

// --- [CONSTANTS] -----------------------------------------------------------------------

const type = avsc.Type.forSchema(
    avsc.readSchema(`@namespace("io.cloudevents") record AvroCloudEvent {
        map<union { null, boolean, int, string, bytes }> attribute;
        union { bytes, null, boolean, map<union { null, boolean, record AvroCloudEventData { map<union { null, boolean, map<AvroCloudEventData>, array<AvroCloudEventData>, double, string }> value; }, double, string }>, array<AvroCloudEventData>, double, string } data;
    }`),
);

// --- [MODELS] --------------------------------------------------------------------------

const Wire = Schema.Struct({ attribute: Schema.Record(Schema.String, Schema.Union([Schema.Null, Schema.Boolean, CloudEvent.Integer, CloudEvent.String, Schema.Uint8Array, Schema.DateTimeUtcFromString])), data: Schema.Unknown });

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPrimitive = (value: unknown): value is boolean | number | string | null => value === null || Predicate.isBoolean(value) || Predicate.isString(value) || Number.isFinite(value);

const toRecord = (value: unknown): Option.Option<{ readonly value: Record.ReadonlyRecord<string, unknown> }> =>
    Option.liftPredicate(value, Schema.is(Schema.JsonObject)).pipe(
        Option.flatMap((object) =>
            Option.all(
                Record.map(object, (entry: unknown) =>
                    Match.value(entry).pipe(
                        Match.when(Array.isArray, (items) => Option.all(items.map(toRecord))),
                        Match.when(Predicate.isObject, (nested) => Option.all(Record.map(nested, toRecord))),
                        Match.orElse(Option.some),
                    ),
                ),
            ),
        ),
        Option.map((entries) => ({ value: entries })),
    );

const fromRecord = (value: unknown): unknown =>
    Match.value(value).pipe(
        Match.when({ value: Predicate.isObject }, (record) => Record.map(record.value, fromEntry)),
        Match.orElse(Function.identity),
    );

const fromEntry = (value: unknown): unknown =>
    Match.value(value).pipe(
        Match.when(Array.isArray, (items) => items.map(fromRecord)),
        Match.when(Predicate.isObject, (object) => Record.map(object, fromRecord)),
        Match.orElse(Function.identity),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const AvroFormat = Object.assign(
    EventFormat.of(
        'application/cloudevents+avro',
        {
            encode: (event: CloudEvent) =>
                Result.gen(function* () {
                    const native = Option.flatMap(
                        event.data,
                        Match.type<unknown>().pipe(
                            Match.when(Predicate.isUint8Array, Option.some<unknown>),
                            Match.when(isPrimitive, Option.some),
                            Match.when(Array.isArray, (items) => Option.all(items.map(toRecord))),
                            Match.when(Schema.is(Schema.JsonObject), (object) => Option.all(Record.map(object, (entry) => Option.firstSomeOf([Option.liftPredicate(entry, isPrimitive), toRecord(entry)])))),
                            Match.orElse(Option.none),
                        ),
                    );
                    const body = yield* Option.match(native, { onSome: () => Result.succeedNone, onNone: () => event.body });
                    const wire = yield* Schema.encodeResult(Wire)({
                        attribute: { ...event.attributes, ...Record.getSomes({ datacontenttype: Option.flatMapNullishOr(body, Struct.get('contentType')) }) },
                        data: native.pipe(
                            Option.orElse(() => Option.map(body, Struct.get('bytes'))),
                            Option.getOrNull,
                        ),
                    });
                    return yield* Result.try(() => type.toBuffer(wire));
                }),
            decode: (input: string | Uint8Array) =>
                Result.gen(function* () {
                    const { attribute, data } = yield* Schema.decodeUnknownResult(Schema.Uint8Array)(input).pipe(
                        Result.flatMap((bytes) => Result.try((): unknown => type.fromBuffer(bytes))),
                        Result.flatMap(Schema.decodeUnknownResult(Wire)),
                    );
                    return yield* CloudEvent.fromAttributes(
                        attribute,
                        Match.value(data).pipe(
                            Match.when(Predicate.isNull, Option.none),
                            Match.when(Predicate.isUint8Array, (bytes) =>
                                Record.get(attribute, 'datacontenttype').pipe(
                                    Option.filter(Predicate.isString),
                                    Option.map(CloudEvent.MediaType.of),
                                    Option.filter(CloudEvent.MediaType.guards.Json),
                                    Option.flatMap((json) => Result.getSuccess(CloudEvent.decodeData(bytes, json))),
                                    Option.orElseSome(() => bytes),
                                ),
                            ),
                            Match.orElse((value) => Option.some(fromEntry(value))),
                        ),
                    );
                }),
        },
        Option.some('cloudevents.avro'),
    ),
    { type },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { AvroFormat };
