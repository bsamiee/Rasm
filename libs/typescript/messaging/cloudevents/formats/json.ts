import { Effect, flow, Match, Option, Record, Result, Schema, SchemaIssue, SchemaTransformation, String, Struct } from 'effect';
import { Base64 } from 'effect/encoding';
import { CloudEvent } from '#/event';
import { EventFormat } from '#/format';

// --- [TYPES] ---------------------------------------------------------------------------

const Event = Schema.Record(Schema.String, Schema.Unknown).pipe(
    Schema.check(Schema.makeFilter((record) => !Record.has(record, 'data') || !Record.has(record, 'data_base64'), { expected: 'object holding data or data_base64, not both' })),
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
            encode: (event, options) =>
                Result.mapBoth(event.payload(), {
                    onSuccess: (payload) => ({
                        ...Record.map(event.attributes(), CloudEvent.canonicalValue),
                        ...payload.pipe(Option.map(Match.valueTags({ Binary: ({ bytes }) => ({ data_base64: Base64.encode(bytes) }), Json: ({ value }) => ({ data: value }), Text: ({ text }) => ({ data: text }) })), Option.getOrUndefined),
                    }),
                    onFailure: ({ message }) => new SchemaIssue.InvalidValue({ message }, event, options),
                }).pipe(Effect.fromResult),
        }),
    ),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeBase64 = Schema.decodeUnknownResult(Schema.Uint8ArrayFromBase64);
const codec = <A>(schema: Schema.Codec<A, string>) => ({ encode: Schema.encodeResult(schema), decode: flow(CloudEvent.decodeText, Result.map(String.trimStart), Result.flatMap(Schema.decodeUnknownResult(schema))) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const JsonFormat = new EventFormat({ suffix: 'json', subprotocol: 'cloudevents.json', definition: Event, event: Event.pipe(Schema.fromJsonString, codec), batch: Event.pipe(Schema.Array, Schema.fromJsonString, codec) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { JsonFormat };
