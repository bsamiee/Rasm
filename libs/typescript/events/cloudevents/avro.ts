import avsc from 'avsc';
import { DateTime, Function, Match, Option, Predicate, Record, Result, Schema } from 'effect';
import { CloudEvent } from '#/event';
import { EventFormat } from '#/format';

// --- [CONSTANTS] -----------------------------------------------------------------------

const bytesType = avsc.Type.forSchema('bytes');
const Decoded = Schema.Struct({ attribute: Schema.Record(Schema.String, Schema.Unknown), data: Schema.Unknown });
const eventType = Option.getOrThrow(
    Option.fromUndefinedOr(
        avsc.Service.forProtocol(
            avsc.readProtocol(`@namespace("io.cloudevents") protocol CloudEvents {
        record AvroCloudEventData { map<union { null, boolean, map<AvroCloudEventData>, array<AvroCloudEventData>, double, string }> value; }
        record AvroCloudEvent { map<union { null, boolean, int, string, bytes }> attribute; union { bytes, null, boolean, map<union { null, boolean, AvroCloudEventData, double, string }>, array<AvroCloudEventData>, double, string } data; }
    }`),
            { omitRecordMethods: true },
        ).type('io.cloudevents.AvroCloudEvent'),
    ),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPrimitive = (value: unknown): value is boolean | number | string | null => value === null || Predicate.isBoolean(value) || Predicate.isString(value) || Number.isFinite(value);

const isPlainObject = (value: unknown): value is Record.ReadonlyRecord<string, unknown> => Predicate.isObject(value) && (Object.getPrototypeOf(value) === Object.prototype || Object.getPrototypeOf(value) === null);

const toBuffer = (bytes: Uint8Array): unknown => bytesType.clone({ type: 'Buffer', data: [...bytes] }, { coerceBuffers: true });

const toRecord = (value: unknown): Option.Option<{ readonly value: Record.ReadonlyRecord<string, unknown> }> =>
    Option.liftPredicate(value, isPlainObject).pipe(
        Option.flatMap((object) => Option.all(Record.map(object, toEntry))),
        Option.map((entries) => ({ value: entries })),
    );

const toEntry = (value: unknown): Option.Option<unknown> =>
    Match.value(value).pipe(
        Match.when(isPrimitive, Option.some),
        Match.when(Array.isArray, (items) => Option.all(items.map(toRecord))),
        Match.when(isPlainObject, (object) => Option.all(Record.map(object, toRecord))),
        Match.orElse(Option.none),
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

const toData = Match.type<unknown>().pipe(
    Match.when(isPrimitive, Option.some<unknown>),
    Match.when(Predicate.isUint8Array, (bytes) => Option.some(toBuffer(bytes))),
    Match.when(Array.isArray, (items) => Option.all(items.map(toRecord))),
    Match.when(isPlainObject, (object) => Option.all(Record.map(object, (entry) => Option.orElse(Option.liftPredicate(entry, isPrimitive), () => toRecord(entry))))),
    Match.orElse(Option.none),
);

const encode = (event: CloudEvent): Result.Result<Uint8Array, unknown> =>
    Result.gen(function* () {
        const native = Option.flatMap(event.data, toData);
        const fallback = yield* Option.match(native, { onSome: () => Result.succeedNone, onNone: () => event.body });
        const attribute = Record.map({ ...event.attributes, ...Record.getSomes({ datacontenttype: Option.flatMapNullishOr(fallback, (body) => body.contentType) }) }, (value) =>
            Match.value(value).pipe(
                Match.when(DateTime.isDateTime, (instant) => DateTime.formatIso(instant)),
                Match.when(Predicate.isUint8Array, toBuffer),
                Match.orElse(Function.identity),
            ),
        );
        const data = native.pipe(
            Option.orElse(() => Option.map(fallback, (body) => toBuffer(body.bytes))),
            Option.getOrNull,
        );
        return yield* Result.try((): unknown => eventType.toBuffer({ attribute, data })).pipe(
            Result.flatMap(Schema.decodeUnknownResult(Schema.Uint8Array)),
            Result.map((buffer) => new Uint8Array(buffer)),
        );
    });

const decode = (input: string | Uint8Array): Result.Result<CloudEvent, unknown> =>
    Result.gen(function* () {
        const bytes = yield* Schema.decodeUnknownResult(Schema.Uint8Array)(input);
        const { attribute, data } = yield* Result.flatMap(
            Result.try((): unknown => eventType.fromBuffer(toBuffer(bytes))),
            Schema.decodeUnknownResult(Decoded),
        );
        const attributes = Record.map(attribute, (value) => (Predicate.isUint8Array(value) ? new Uint8Array(value) : value));
        const contentType = Option.filter(Record.get(attributes, 'datacontenttype'), Predicate.isString);
        return yield* CloudEvent.fromAttributes(
            attributes,
            Match.value(data).pipe(
                Match.when(Predicate.isNullish, Option.none),
                Match.when(Predicate.isUint8Array, (raw) =>
                    contentType.pipe(
                        Option.filter(CloudEvent.isJsonMediaType),
                        Option.flatMap((json) => Result.getSuccess(CloudEvent.decodeData(raw, json))),
                        Option.orElseSome(() => new Uint8Array(raw)),
                    ),
                ),
                Match.orElse((value) => Option.some(fromEntry(value))),
            ),
        );
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const AvroFormat = Object.assign(EventFormat.of('application/cloudevents+avro', { encode, decode }, Option.some('cloudevents.avro')), { type: eventType });

// --- [EXPORTS] -------------------------------------------------------------------------

export { AvroFormat };
