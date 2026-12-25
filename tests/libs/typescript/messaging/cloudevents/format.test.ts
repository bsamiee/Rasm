import { assert, describe, it } from '@effect/vitest';
import { ProtocolBinding } from '@rasm/cloudevents/bindings/protocol';
import type { CloudEventError } from '@rasm/cloudevents/errors';
import { CloudEvent } from '@rasm/cloudevents/event';
import type { EventFormat } from '@rasm/cloudevents/format';
import { AvroFormat } from '@rasm/cloudevents/formats/avro';
import { JsonFormat } from '@rasm/cloudevents/formats/json';
import { ProtobufFormat } from '@rasm/cloudevents/formats/protobuf';
import { Array, DateTime, Option, Record, Result, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const JsonText = Schema.fromJsonString(Schema.Json);

// --- [OPERATIONS] ----------------------------------------------------------------------

const carriers: Record.ReadonlyRecord<string, (event: CloudEvent) => Result.Result<CloudEvent, CloudEventError>> = {
    ...Record.map({ json: JsonFormat, avro: AvroFormat, protobuf: ProtobufFormat }, (format: EventFormat) => (sent: CloudEvent) => Result.flatMap(format.encode(sent), ({ body }) => format.decode(body))),
    ...Record.map(Struct.pick(ProtocolBinding, ['http', 'nats', 'kafka', 'mqtt5', 'amqp']), (binding: ProtocolBinding) => (sent: CloudEvent) => Result.flatMap(binding.encode(sent), ({ headers, body }) => binding.decode(headers, Option.getOrNull(body))).pipe(Result.map(Array.getUnsafe(0)))),
};
const readable = (event: CloudEvent) => ({ attributes: Record.map(event.attributes(), (value) => `${CloudEvent.canonicalValue(value)}`), data: event.data });

// --- [TESTS] ---------------------------------------------------------------------------

describe.each(Record.toEntries(carriers))('%s', (_, carry) => {
    it.prop(
        'carries any event without losing an attribute or changing its data',
        {
            id: CloudEvent.NonEmptyString,
            note: CloudEvent.String,
            count: Schema.Int.check(Schema.isInt32()),
            time: Schema.Int.check(Schema.isBetween({ minimum: Date.parse('0001-01-01T00:00:00Z'), maximum: Date.parse('9999-12-31T23:59:59Z') })),
            json: Schema.Json,
            text: CloudEvent.NonEmptyString,
            bytes: Schema.Uint8Array.check(Schema.isMinLength(1)),
        },
        ({ id, note, count, time, json, text, bytes }) => {
            const contents = [{ datacontenttype: 'application/json', data: Option.some(Schema.decodeSync(JsonText)(Schema.encodeSync(JsonText)(json))) }, { datacontenttype: 'text/plain', data: Option.some(text) }, { datacontenttype: 'image/png', data: Option.some(bytes) }, { data: Option.none() }];
            const sent = contents.map((content) => CloudEvent.make({ id, source: '/orders', type: 'com.example.order', time: DateTime.makeUnsafe(time), extensions: { note, count, raw: bytes }, ...content }));
            assert.deepStrictEqual(
                sent.map(carry).map(Result.map(readable)),
                sent.map((event) => Result.succeed(readable(event))),
            );
        },
    );
});

it.each([JsonFormat, ProtobufFormat])('carries a $batchMediaType batch in order, the empty one included', (format) => {
    const events = ['i', 'j', 'k'].map((id) => CloudEvent.make({ id, source: '/', type: 't', data: Option.some(id) }));
    const carried = [events, []].map((batch) => Result.flatMap<{ readonly body: string | Uint8Array }, CloudEventError, readonly CloudEvent[], CloudEventError>(format.encode(batch), ({ body }) => format.decodeBatch(body)));
    assert.deepStrictEqual(carried, [Result.succeed(events), Result.succeed([])]);
});
