import { assert, it } from '@effect/vitest';
import { ProtocolBinding } from '@rasm/cloudevents/bindings/protocol';
import { CloudEvent } from '@rasm/cloudevents/event';
import { Option, Result } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const attributes = { id: 'evt-17', source: '/orders', type: 'com.example.order' };
const binaryHeaders = { 'ce-id': attributes.id, 'ce-source': attributes.source, 'ce-type': attributes.type, 'ce-specversion': '1.0', 'content-type': 'application/json' };
const data = { quantity: 12, sku: 'SKU-3' };
const encoder = new TextEncoder();
const decoder = new TextDecoder();
const event = CloudEvent.make({ ...attributes, datacontenttype: 'application/json', data: Option.some(data) });

// --- [TESTS] ---------------------------------------------------------------------------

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
    assert.deepStrictEqual(incoming.data, Option.some(data));
});

it('uses native AMQP attribute values and accepts the alternate colon prefix', () => {
    const enriched = CloudEvent.make({ ...attributes, extensions: { attempt: 3, enabled: false } });
    const { headers } = Result.getOrThrow(ProtocolBinding.amqp.encodeNative(enriched));
    assert.deepStrictEqual(headers, { cloudEvents_id: attributes.id, cloudEvents_source: attributes.source, cloudEvents_type: attributes.type, cloudEvents_specversion: '1.0', cloudEvents_attempt: 3, cloudEvents_enabled: false });
    const decoded = Result.getOrThrow(ProtocolBinding.amqp.decode({ 'cloudEvents:id': attributes.id, 'cloudEvents:source': attributes.source, 'cloudEvents:type': attributes.type, 'cloudEvents:specversion': '1.0', 'cloudEvents:attempt': 3, 'cloudEvents:enabled': false }));
    assert.deepStrictEqual(decoded.extensions, { attempt: 3, enabled: false });
});

it('percent-encodes the HTTP spec Unicode vector and decodes quoted headers case-insensitively', () => {
    const enriched = CloudEvent.make({ ...attributes, subject: 'Euro € 😀', extensions: { note: '50% "off"' } });
    const { headers } = Result.getOrThrow(ProtocolBinding.http.encode(enriched));
    assert.strictEqual(headers['ce-subject'], 'Euro%20%E2%82%AC%20%F0%9F%98%80');
    assert.strictEqual(headers['ce-note'], '50%25%20%22off%22');
    const decoded = Result.getOrThrow(ProtocolBinding.http.decode({ ...binaryHeaders, 'CE-SUBJECT': '\t "Euro%20%e2%82%ac%20%f0%9f%98%80" \t', 'ce-note': String.raw`"50%25 \"off\""` }));
    assert.strictEqual(decoded.subject, 'Euro € 😀');
    assert.deepStrictEqual(decoded.extensions, { note: '50% "off"' });
});

it.each([
    { header: 'ce-subject', value: '%ZZ', subject: 'subject' },
    { header: 'ce-subject', value: ' \t"unclosed', subject: 'subject' },
    { header: 'ce-datacontenttype', value: 'application/json', subject: 'ce-datacontenttype' },
])('rejects malformed HTTP attribute $header $value with its field name', ({ header, value, subject }) => {
    const error = ProtocolBinding.http.decode({ ...binaryHeaders, [header]: value }).pipe(Result.getFailure, Option.getOrThrow);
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
