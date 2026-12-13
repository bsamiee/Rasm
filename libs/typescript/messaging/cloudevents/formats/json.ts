import { Effect, Function, Match, Option, Predicate, Record, Result, Schema, SchemaTransformation, Stream, Struct } from 'effect';
import { Base64, JsonArray } from 'effect/encoding';
import { CloudEventError } from '#/errors';
import { CloudEvent } from '#/event';
import { EventFormat } from '#/format';

// --- [MODELS] --------------------------------------------------------------------------

const decodeJson = Schema.decodeResult(CloudEvent.JsonText);
const decodeString = Schema.decodeUnknownResult(Schema.String);
const decodeBase64 = Schema.decodeUnknownResult(Schema.Uint8ArrayFromBase64);

const Event = Schema.Record(Schema.String, Schema.Unknown).pipe(
    Schema.check(Schema.makeFilter((record) => !(Record.has(record, 'data') && Record.has(record, 'data_base64')), { expected: 'object holding data or data_base64, not both' })),
    Schema.decodeTo(
        Schema.toType(CloudEvent),
        SchemaTransformation.transformEffect({
            decode: (record) =>
                Result.transposeMapOption(Option.fromNullishOr(record['data_base64']), decodeBase64).pipe(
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
                            Match.when({ mediaType: Match.is('Json', 'Unspecified') }, ({ data }) => Result.succeed({ data })),
                            Match.orElse(({ data }) => Result.map(decodeString(data), (text) => ({ data: text }))),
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
const Batch = Schema.Array(Event);

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseJson = (input: string | Uint8Array): Result.Result<unknown, unknown> =>
    Match.value(input).pipe(
        Match.when(Predicate.isString, decodeJson),
        Match.orElse((bytes) => CloudEvent.decodeData(bytes, 'Json')),
    );

const isStreamCodecError = (error: unknown): error is JsonArray.JsonArrayError | Schema.SchemaError => JsonArray.isJsonArrayError(error) || Schema.isSchemaError(error);

// --- [COMPOSITION] ---------------------------------------------------------------------

const batch = EventFormat.of<readonly CloudEvent[], string>('application/cloudevents-batch+json', { encode: Schema.encodeResult(Schema.fromJsonString(Batch)), decode: Function.flow(parseJson, Result.flatMap(Schema.decodeUnknownResult(Batch))) });

const JsonFormat = {
    Event,
    event: EventFormat.of<CloudEvent, string>('application/cloudevents+json', { encode: Schema.encodeResult(Schema.fromJsonString(Event)), decode: Function.flow(parseJson, Result.flatMap(Schema.decodeUnknownResult(Event))) }, Option.some('cloudevents.json')),
    batch,
    decodeStream: <E, R>(bytes: Stream.Stream<Uint8Array, E, R>, options?: JsonArray.DecodeOptions): Stream.Stream<CloudEvent, E | CloudEventError, R> =>
        bytes.pipe(
            Stream.pipeThroughChannel(JsonArray.decodeSchema(Event)<E>(options)),
            Stream.catchIf(isStreamCodecError, (error) => Stream.fail(CloudEventError.of({ _tag: 'Malformed' }, batch.mediaType, error))),
        ),
    encodeStream: <E, R>(events: Stream.Stream<CloudEvent, E, R>): Stream.Stream<Uint8Array, E | CloudEventError, R> =>
        events.pipe(
            Stream.pipeThroughChannel(JsonArray.encodeSchema(Event)<E>()),
            Stream.catchIf(isStreamCodecError, (error) => Stream.fail(CloudEventError.of({ _tag: 'Malformed' }, batch.mediaType, error))),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { JsonFormat };
