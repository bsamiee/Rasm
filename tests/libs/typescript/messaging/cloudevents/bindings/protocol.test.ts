import { assert, it } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { ProtocolBinding } from '@rasm/cloudevents/bindings/protocol';
import { CloudEvent } from '@rasm/cloudevents/event';
import { DateTime, Option, Result } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const attributes = { id: 'evt-17', source: '/orders', type: 'com.example.order' };
const binaryHeaders = { 'ce-id': attributes.id, 'ce-source': attributes.source, 'ce-type': attributes.type, 'ce-specversion': '1.0', 'content-type': 'application/json' };
const data = { quantity: 12, sku: 'SKU-3' };
const encoder = new TextEncoder();
const decoder = new TextDecoder();
const event = CloudEvent.make({ ...attributes, datacontenttype: 'application/json', data: Option.some(data) });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    { binding: ProtocolBinding.http, headers: binaryHeaders },
    { binding: ProtocolBinding.kafka, headers: { ce_id: attributes.id, ce_source: attributes.source, ce_type: attributes.type, ce_specversion: '1.0', 'content-type': 'application/json' } },
    { binding: ProtocolBinding.nats, headers: { 'ce-id': attributes.id, 'ce-source': attributes.source, 'ce-type': attributes.type, 'ce-specversion': '1.0', 'ce-datacontenttype': 'application/json' } },
    { binding: ProtocolBinding.mqtt5, headers: { ...attributes, specversion: '1.0', 'content-type': 'application/json' } },
    { binding: ProtocolBinding.amqp, headers: { cloudEvents_id: attributes.id, cloudEvents_source: attributes.source, cloudEvents_type: attributes.type, cloudEvents_specversion: '1.0', 'content-type': 'application/json' } },
])('maps binary event attributes to the binding header namespace $headers', ({ binding, headers }) => {
    const encoded = Result.getOrThrow(binding.encode(event));
    assert.deepStrictEqual(encoded.headers, headers);
    assert.strictEqual(decoder.decode(Option.getOrThrow(encoded.body)), '{"quantity":12,"sku":"SKU-3"}');
    assert.strictEqual(binding.mode(headers), 'Binary');
    const incoming = Result.getOrThrow(binding.decode(headers, encoder.encode('{"quantity":12,"sku":"SKU-3"}')));
    assert.deepStrictEqual(incoming.attributes, { ...attributes, specversion: '1.0', datacontenttype: 'application/json' });
    assertSome(incoming.data, data);
});

it('reads an empty binary body as absent data', () => {
    assert.deepStrictEqual(Result.getOrThrow(ProtocolBinding.http.decode(binaryHeaders, new Uint8Array())).data, Option.none());
});

it.each([
    { label: 'plain RFC 3339 offset', header: '2018-04-05T17:31:00+02:00' },
    { label: 'percent-encoded RFC 3339 offset', header: '2018-04-05T17%3A31%3A00%2B02%3A00' },
])('round-trips HTTP binary ce-time from $label as UTC instant and canonical header', ({ header }) => {
    const incoming = Result.getOrThrow(ProtocolBinding.http.decode({ ...binaryHeaders, 'ce-time': header }));
    const expectedInstant = DateTime.makeUnsafe('2018-04-05T15:31:00.000Z');
    assert.deepStrictEqual(incoming.time, expectedInstant);
    const reencoded = Result.getOrThrow(ProtocolBinding.http.encode(incoming));
    assert.strictEqual(reencoded.headers['ce-time'], '2018-04-05T15:31:00.000Z');
});

it.each([
    { method: 'encodeNative', values: { cloudEvents_attempt: 3, cloudEvents_enabled: false } },
    { method: 'encode', values: { cloudEvents_attempt: '3', cloudEvents_enabled: 'false' } },
] as const)('writes AMQP extension attributes through $method as $values', ({ method, values }) => {
    const { headers } = Result.getOrThrow(ProtocolBinding.amqp[method](CloudEvent.make({ ...attributes, extensions: { attempt: 3, enabled: false } })));
    assert.deepStrictEqual(headers, { cloudEvents_id: attributes.id, cloudEvents_source: attributes.source, cloudEvents_type: attributes.type, cloudEvents_specversion: '1.0', ...values });
});

it('reads AMQP attributes under the alternate colon prefix', () => {
    const decoded = Result.getOrThrow(ProtocolBinding.amqp.decode({ 'cloudEvents:id': attributes.id, 'cloudEvents:source': attributes.source, 'cloudEvents:type': attributes.type, 'cloudEvents:specversion': '1.0', 'cloudEvents:attempt': 3, 'cloudEvents:enabled': false }));
    assert.deepStrictEqual(decoded.extensions, { attempt: 3, enabled: false });
});

it('percent-encodes the Unicode example of the HTTP binding specification', () => {
    const enriched = CloudEvent.make({ ...attributes, subject: 'Euro € 😀', extensions: { note: '50% "off"' } });
    const { headers } = Result.getOrThrow(ProtocolBinding.http.encode(enriched));
    assert.strictEqual(headers['ce-subject'], 'Euro%20%E2%82%AC%20%F0%9F%98%80');
    assert.strictEqual(headers['ce-note'], '50%25%20%22off%22');
});

it('reads quoted, percent-encoded headers under names in any case', () => {
    const decoded = Result.getOrThrow(ProtocolBinding.http.decode({ ...binaryHeaders, 'CE-SUBJECT': '\t "Euro%20%e2%82%ac%20%f0%9f%98%80" \t', 'ce-note': String.raw`"50%25 \"off\""` }));
    assert.strictEqual(decoded.subject, 'Euro € 😀');
    assert.deepStrictEqual(decoded.extensions, { note: '50% "off"' });
});

it.each([
    { binding: ProtocolBinding.http, headers: { ...binaryHeaders, 'ce-subject': '%ZZ' }, subject: 'subject' },
    { binding: ProtocolBinding.http, headers: { ...binaryHeaders, 'ce-subject': ' \t"unclosed' }, subject: 'subject' },
    { binding: ProtocolBinding.http, headers: { ...binaryHeaders, 'ce-subject': 42 }, subject: 'subject' },
    { binding: ProtocolBinding.http, headers: { ...binaryHeaders, 'ce-time': 'not-a-timestamp' }, subject: 'CloudEvent' },
    { binding: ProtocolBinding.http, headers: { ...binaryHeaders, 'ce-datacontenttype': 'application/json' }, subject: 'ce-datacontenttype' },
    { binding: ProtocolBinding.kafka, headers: { ce_id: attributes.id, ce_source: attributes.source, ce_type: attributes.type, ce_specversion: '1.0', ce_datacontenttype: 'application/json' }, subject: 'ce_datacontenttype' },
])('rejects malformed binary attribute with subject $subject', ({ binding, headers, subject }) => {
    const error = binding.decode(headers).pipe(Result.getFailure, Option.getOrThrow);
    assert.strictEqual(error.reason._tag, 'Malformed');
    assert.strictEqual(error.subject, subject);
});

it.each([
    { headers: { 'Content-Type': 'application/cloudevents+json; charset=utf-8', ...attributes }, mode: 'Structured' },
    { headers: { ...binaryHeaders, 'content-type': 'application/cloudevents-batch+protobuf' }, mode: 'Batched' },
    { headers: binaryHeaders, mode: 'Binary' },
    { headers: { 'content-type': 'application/json' }, mode: 'Unknown' },
])('identifies HTTP mode $mode from metadata', ({ headers, mode }) => {
    assert.strictEqual(ProtocolBinding.http.mode(headers), mode);
});
