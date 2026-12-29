import { flow, Match, Option, Record, Result, Schema, String, Struct } from 'effect';
import { Base64 } from 'effect/encoding';
import { CloudEvent } from '#/event';
import { EventFormat } from '#/format';

// --- [TYPES] ---------------------------------------------------------------------------

const Event = EventFormat.record(
    Schema.Record(Schema.String, Schema.Unknown).check(Schema.makeFilter((record) => !Record.has(record, 'data') || !Record.has(record, 'data_base64'), { expected: 'object holding data or data_base64, not both' })),
    (record) =>
        Result.flatMap(Result.transposeMapOption(Option.fromNullishOr(record['data_base64']), decodeBase64), (bytes) =>
            CloudEvent.fromAttributes(
                Struct.omit(record, ['data', 'data_base64']),
                Option.orElse(bytes, () => Record.get(record, 'data')),
            ),
        ),
    (event) =>
        Result.map(event.payload(), (payload) => ({
            ...Record.map(event.attributes(), CloudEvent.canonicalValue),
            ...payload.pipe(Option.map(Match.valueTags({ Binary: ({ bytes }) => ({ data_base64: Base64.encode(bytes) }), Json: ({ value }) => ({ data: value }), Text: ({ text }) => ({ data: text }) })), Option.getOrUndefined),
        })),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeBase64 = Schema.decodeUnknownResult(Schema.Uint8ArrayFromBase64);
const codec = <A>(schema: Schema.Codec<A, string>) => ({ encode: Schema.encodeResult(schema), decode: flow(CloudEvent.decodeText, Result.map(String.trimStart), Result.flatMap(Schema.decodeUnknownResult(schema))) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const JsonFormat = new EventFormat({ suffix: 'json', subprotocol: 'cloudevents.json', definition: Event, event: Event.pipe(Schema.fromJsonString, codec), batch: Event.pipe(Schema.Array, Schema.fromJsonString, codec) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { JsonFormat };
