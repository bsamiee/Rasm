import { assert, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { ProtocolBinding } from '@rasm/cloudevents/bindings/protocol';
import { CloudEvent } from '@rasm/cloudevents/event';
import { AvroFormat } from '@rasm/cloudevents/formats/avro';
import { JsonFormat } from '@rasm/cloudevents/formats/json';
import { ProtobufFormat } from '@rasm/cloudevents/formats/protobuf';
import { Array, DateTime, Option, Record, Result } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const one = (decoded: Result.Result<readonly CloudEvent[], unknown>) => decoded.pipe(Result.getOrThrow, Array.getUnsafe(0));

// --- [FIXTURES] ------------------------------------------------------------------------

const attributes = { id: 'evt-17', source: '/orders', type: 'com.example.order' };
const binaryHeaders = { 'ce-id': attributes.id, 'ce-source': attributes.source, 'ce-type': attributes.type, 'ce-specversion': '1.0', 'content-type': 'application/json' };
const data = { quantity: -7, sku: 'é' };
const payload = Uint8Array.fromHex('7b227175616e74697479223a2d372c22736b75223a22c3a9227d');
const event = CloudEvent.make({ ...attributes, datacontenttype: 'application/json', data: Option.some(data) });

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { binding: ProtocolBinding.http, headers: binaryHeaders, contentType: undefined },
    { binding: ProtocolBinding.kafka, headers: { ce_id: attributes.id, ce_source: attributes.source, ce_type: attributes.type, ce_specversion: '1.0', 'content-type': 'application/json' }, contentType: undefined },
    { binding: ProtocolBinding.nats, headers: { 'ce-id': attributes.id, 'ce-source': attributes.source, 'ce-type': attributes.type, 'ce-specversion': '1.0', 'ce-datacontenttype': 'application/json' }, contentType: undefined },
    { binding: ProtocolBinding.mqtt5, headers: { ...attributes, specversion: '1.0' }, contentType: 'application/json' },
    { binding: ProtocolBinding.amqp, headers: { cloudEvents_id: attributes.id, cloudEvents_source: attributes.source, cloudEvents_type: attributes.type, cloudEvents_specversion: '1.0' }, contentType: 'application/json' },
])('maps binary event attributes to the headers $headers and the message property $contentType', ({ binding, headers, contentType }) => {
    const encoded = Result.getOrThrow(binding.encode(event));
    assert.deepStrictEqual(encoded.headers, headers);
    assertSome(encoded.contentType, 'application/json');
    assertSome(encoded.body, payload);
    const message = { headers, contentType, body: payload };
    assert.strictEqual(binding.contentMode(message), 'Binary');
    const incoming = one(binding.decode(message));
    assert.deepStrictEqual(incoming.attributes(), { ...attributes, specversion: '1.0', datacontenttype: 'application/json' });
    assertSome(incoming.data, data);
});

it.each([new Uint8Array(), null, undefined])('reads the empty body %o of a message as absent data', (body) => {
    assert.deepStrictEqual(one(ProtocolBinding.http.decode({ headers: binaryHeaders, body })).data, Option.none());
});

it.each([
    { label: 'plain RFC 3339 offset', header: '2018-04-05T17:31:00+02:00' },
    { label: 'percent-encoded RFC 3339 offset', header: '2018-04-05T17%3A31%3A00%2B02%3A00' },
])('round-trips HTTP binary ce-time from $label as UTC instant and canonical header', ({ header }) => {
    const incoming = one(ProtocolBinding.http.decode({ headers: { ...binaryHeaders, 'ce-time': header } }));
    const expectedInstant = DateTime.makeUnsafe('2018-04-05T15:31:00.000Z');
    assert.deepStrictEqual(incoming.time, expectedInstant);
    const reencoded = Result.getOrThrow(ProtocolBinding.http.encode(incoming));
    assert.strictEqual(reencoded.headers['ce-time'], '2018-04-05T15:31:00.000Z');
});

it('exchanges AMQP attributes in their native types', () => {
    const time = DateTime.makeUnsafe('2018-04-05T15:31:00.000Z');
    const native = { cloudEvents_id: attributes.id, cloudEvents_source: attributes.source, cloudEvents_type: attributes.type, cloudEvents_specversion: '1.0', cloudEvents_time: DateTime.toDateUtc(time), cloudEvents_attempt: 3, cloudEvents_enabled: false, cloudEvents_raw: Uint8Array.of(0, 255) };
    const decoded = one(ProtocolBinding.amqp.decode({ headers: native }));
    assert.deepStrictEqual([decoded.time, decoded.extensions], [time, { attempt: 3, enabled: false, raw: Uint8Array.of(0, 255) }]);
    assert.deepStrictEqual(Result.getOrThrow(ProtocolBinding.amqp.encode(decoded)).headers, native);
});

it('writes AMQP attributes as text for a broker that reads no other type', () => {
    const { headers } = Result.getOrThrow(new ProtocolBinding({ ...ProtocolBinding.amqp, valueEncoding: ProtocolBinding.text }).encode(CloudEvent.make({ ...attributes, extensions: { attempt: 3, enabled: false } })));
    assert.deepInclude(headers, { cloudEvents_attempt: '3', cloudEvents_enabled: 'false' });
});

it('reads AMQP attributes under the alternate colon prefix', () => {
    const decoded = one(ProtocolBinding.amqp.decode({ headers: { 'cloudEvents:id': attributes.id, 'cloudEvents:source': attributes.source, 'cloudEvents:type': attributes.type, 'cloudEvents:specversion': '1.0', 'cloudEvents:attempt': 3, 'cloudEvents:enabled': false } }));
    assert.deepStrictEqual(decoded.extensions, { attempt: 3, enabled: false });
});

it.each([ProtocolBinding.http, ProtocolBinding.nats])('percent-encodes the Unicode example of the HTTP and NATS binding specifications', (binding) => {
    const enriched = CloudEvent.make({ ...attributes, subject: 'Euro € 😀', extensions: { note: '50% "off"' } });
    const { headers } = Result.getOrThrow(binding.encode(enriched));
    assert.strictEqual(headers['ce-subject'], 'Euro%20%E2%82%AC%20%F0%9F%98%80');
    assert.strictEqual(headers['ce-note'], '50%25%20%22off%22');
});

it('reads quoted, percent-encoded headers under names in any case', () => {
    const decoded = one(ProtocolBinding.http.decode({ headers: { ...binaryHeaders, 'CE-SUBJECT': '\t "Euro%20%e2%82%ac%20%f0%9f%98%80" \t', 'ce-note': String.raw`"50%25 \"off\""` } }));
    assert.strictEqual(decoded.subject, 'Euro € 😀');
    assert.deepStrictEqual(decoded.extensions, { note: '50% "off"' });
});

it('reads Kafka headers a client delivers as bytes', () => {
    const headers = Record.map({ ce_id: attributes.id, ce_source: attributes.source, ce_type: attributes.type, ce_specversion: '1.0', ce_subject: 'é', 'content-type': 'application/json' }, (value) => new TextEncoder().encode(value));
    const decoded = one(ProtocolBinding.kafka.decode({ headers, body: payload }));
    assert.deepStrictEqual([decoded.subject, decoded.data], ['é', Option.some(data)]);
});

it.each([
    { label: 'the content type of its message', contentType: 'application/json', readable: true },
    { label: 'another content type', contentType: 'text/plain', readable: false },
])('answers readable=$readable to an MQTT datacontenttype naming $label', ({ contentType, readable }) => {
    const decoded = ProtocolBinding.mqtt5.decode({ headers: { ...attributes, specversion: '1.0', datacontenttype: 'application/json' }, contentType, body: payload });
    assert.strictEqual(Result.isSuccess(decoded), readable);
});

it.each([
    { protocol: 'http', format: JsonFormat, headers: { 'content-type': 'application/cloudevents+json' } },
    { protocol: 'nats', format: ProtobufFormat, headers: { 'content-type': 'application/cloudevents+protobuf' } },
    { protocol: 'kafka', format: AvroFormat, headers: { 'content-type': 'application/cloudevents+avro' } },
    { protocol: 'mqtt5', format: JsonFormat, headers: {} },
    { protocol: 'amqp', format: ProtobufFormat, headers: {} },
] as const)('carries a structured event over $protocol under the headers $headers in the format it was given', ({ protocol, format, headers }) => {
    const binding = new ProtocolBinding({ ...ProtocolBinding[protocol], formats: [format] });
    const encoded = Result.getOrThrow(binding.encode(event, format));
    assert.deepStrictEqual([encoded.headers, encoded.contentType], [headers, Option.some(format.mediaType)]);
    assert.deepStrictEqual(binding.decode({ headers: { ...headers, 'ce-id': 'ignored' }, contentType: format.mediaType, body: Option.getOrThrow(encoded.body) }), Result.succeed([event]));
});

it.each([
    { mode: 'binary', format: undefined },
    { mode: 'structured', format: JsonFormat },
])('keys a Kafka record in $mode mode by the partition key its event keeps', ({ format }) => {
    const partitioned = Result.getOrThrow(event.with({ extensions: { partitionkey: 'order-9' } }));
    const encoded = Result.getOrThrow(ProtocolBinding.kafka.encode(partitioned, format));
    assertSome(encoded.key, 'order-9');
    assert.deepStrictEqual(ProtocolBinding.kafka.decode({ headers: encoded.headers, body: Option.getOrThrow(encoded.body) }), Result.succeed([partitioned]));
    assertNone(Result.getOrThrow(ProtocolBinding.kafka.encode(event, format)).key);
});

it.each([
    { binding: ProtocolBinding.http, headers: { ...binaryHeaders, 'ce-subject': '%ZZ' }, subject: 'subject' },
    { binding: ProtocolBinding.http, headers: { ...binaryHeaders, 'ce-subject': ' \t"unclosed' }, subject: 'subject' },
    { binding: ProtocolBinding.http, headers: { ...binaryHeaders, 'ce-subject': 42 }, subject: 'subject' },
    { binding: ProtocolBinding.http, headers: { ...binaryHeaders, 'ce-time': 'not-a-timestamp' }, subject: 'CloudEvent' },
    { binding: ProtocolBinding.http, headers: { ...binaryHeaders, 'ce-datacontenttype': 'text/plain' }, subject: 'ce-datacontenttype' },
])('rejects malformed binary attribute with subject $subject', ({ binding, headers, subject }) => {
    const error = binding.decode({ headers }).pipe(Result.getFailure, Option.getOrThrow);
    assert.strictEqual(error.reason._tag, 'Malformed');
    assert.strictEqual(error.subject, subject);
});

it.each([
    { headers: { 'Content-Type': 'application/cloudevents+json; charset=utf-8', ...attributes }, mode: 'Structured', accepted: true },
    { headers: { ...binaryHeaders, 'content-type': 'application/cloudevents-batch+protobuf' }, mode: 'Batched', accepted: false },
    { headers: binaryHeaders, mode: 'Binary', accepted: true },
    { headers: { 'content-type': 'application/json' }, mode: 'Unknown', accepted: false },
])('identifies HTTP mode $mode from metadata, and answers accepted=$accepted under the formats it reads', ({ headers, mode, accepted }) => {
    assert.deepStrictEqual([ProtocolBinding.http.contentMode({ headers }), ProtocolBinding.http.accepts({ headers })], [mode, accepted]);
});
