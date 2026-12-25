import { assert, it } from '@effect/vitest';
import { CloudEvent } from '@rasm/cloudevents/event';
import { ProtobufFormat } from '@rasm/cloudevents/formats/protobuf';
import { Bytes, DateTime, Option, Result } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const minimal = { specversion: '1.0', id: 'i', source: '/', type: 't' } as const;
const requiredFields = Uint8Array.fromHex('0a016912012f1a03312e30220174');

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { label: 'absent data', hex: '', expected: Option.none() },
    { label: 'binary data field 6', hex: '320200ff', expected: Option.some(Uint8Array.of(0, 255)) },
    { label: 'text data field 7', hex: '3a077b2261223a317d', expected: Option.some('{"a":1}') },
])('interchanges the io.cloudevents.v1.CloudEvent wire vector for $label', ({ hex, expected }) => {
    const bytes = Bytes.concat([requiredFields, Uint8Array.fromHex(hex)]);
    const event = Result.getOrThrow(ProtobufFormat.decode(bytes));
    assert.deepStrictEqual(event.attributes(), minimal);
    assert.deepStrictEqual(event.data, expected);
    assert.deepStrictEqual(Result.getOrThrow(ProtobufFormat.encode(event)).body, bytes);
});

it.each([
    { contentType: 'text/plain', hex: '2a1f0a0f64617461636f6e74656e7474797065120c1a0a746578742f706c61696e3a077b2261223a317d', expected: '{"a":1}' },
    { contentType: 'application/json', hex: '2a250a0f64617461636f6e74656e747479706512121a106170706c69636174696f6e2f6a736f6e3a077b2261223a317d', expected: { a: 1 } },
])('reads text_data declared as $contentType as $expected', ({ hex, expected }) => {
    const bytes = Bytes.concat([requiredFields, Uint8Array.fromHex(hex)]);
    const event = Result.getOrThrow(ProtobufFormat.decode(bytes));
    assert.deepStrictEqual(event.data, Option.some(expected));
    assert.deepStrictEqual(Result.getOrThrow(ProtobufFormat.encode(event)).body, bytes);
});

it.each([
    { label: 'no dataschema', attributes: '' },
    { label: 'a dataschema naming another schema', attributes: '2a1e0a0a64617461736368656d6112102a0e68747470733a2f2f652e696f2f73' },
])('exchanges a Protobuf message beside $label as bytes under the type URL of its Any', ({ attributes }) => {
    const event = Result.getOrThrow(ProtobufFormat.decode(Bytes.concat([requiredFields, ...[attributes, '42070a0178120200ff'].map(Uint8Array.fromHex)])));
    assert.deepStrictEqual([event.attributes(), event.data], [{ ...minimal, datacontenttype: 'application/protobuf', dataschema: 'https://x' }, Option.some(Uint8Array.of(0, 255))]);
    const { body } = Result.getOrThrow(ProtobufFormat.encode(event));
    assert.strictEqual(body.toHex().endsWith('42070a0178120200ff'), true);
    assert.deepStrictEqual(ProtobufFormat.decode(body), Result.succeed(event));
});

it('declares the JSON it writes for a value without a media type', () => {
    const event = CloudEvent.make({ ...minimal, data: Option.some({ a: 1 }) });
    const received = Result.flatMap(ProtobufFormat.encode(event), ({ body }) => ProtobufFormat.decode(body)).pipe(Result.getOrThrow);
    assert.deepStrictEqual([received.datacontenttype, received.data], ['application/json', event.data]);
});

it('interchanges typed attribute map variants (ce_uri, ce_boolean, ce_integer, ce_bytes) by their proto field numbers', () => {
    const bytes = Bytes.concat([requiredFields, ...['2a1e0a0a64617461736368656d6112102a0e68747470733a2f2f652e696f2f73', '2a0a0a04666c616712020801', '2a090a036e756d12021007', '2a0b0a0372617712042202abcd'].map(Uint8Array.fromHex)]);
    const event = Result.getOrThrow(ProtobufFormat.decode(bytes));
    assert.strictEqual(event.dataschema, 'https://e.io/s');
    assert.deepStrictEqual(event.extensions, { flag: true, num: 7, raw: Uint8Array.of(0xab, 0xcd) });
    assert.deepStrictEqual(Result.getOrThrow(ProtobufFormat.encode(event)).body, bytes);
});

it('encodes a timestamp before the Unix epoch with positive nanos in the protobuf timestamp map entry', () => {
    const timestamp = DateTime.makeUnsafe('1969-12-31T23:59:59.250Z');
    const event = CloudEvent.make({ ...minimal, time: timestamp });
    const wire = Result.getOrThrow(ProtobufFormat.encode(event)).body;
    assert.deepStrictEqual(wire, Bytes.concat([requiredFields, Uint8Array.fromHex('2a1a0a0474696d6512123a1008ffffffffffffffffff011080e59a77')]));
    assert.strictEqual(DateTime.formatIso(Option.fromUndefinedOr(Result.getOrThrow(ProtobufFormat.decode(wire)).time).pipe(Option.getOrThrow)), '1969-12-31T23:59:59.250Z');
});

it('represents a protobuf batch as repeated field 1 preserving order and the empty batch', () => {
    const bytes = Bytes.concat([Uint8Array.of(0x0a, 0x0e), requiredFields, Uint8Array.fromHex('0a0e0a016a12012f1a03312e30220174')]);
    const events = Result.getOrThrow(ProtobufFormat.decodeBatch(bytes));
    assert.deepStrictEqual(
        events.map(({ id }) => id),
        ['i', 'j'],
    );
    assert.deepStrictEqual(Result.getOrThrow(ProtobufFormat.encode(events)).body, bytes);
    assert.deepStrictEqual(Result.getOrThrow(ProtobufFormat.decodeBatch(new Uint8Array())), []);
});

it.each([
    { label: 'non-binary string', input: '{}' },
    { label: 'truncated protobuf wire', input: Uint8Array.of(0x0a, 0x05, 0x69) },
])('rejects $label in Protobuf format as Malformed', ({ input }) => {
    const error = ProtobufFormat.decode(input).pipe(Result.getFailure, Option.getOrThrow);
    assert.strictEqual(error.reason._tag, 'Malformed');
    assert.strictEqual(error.subject, ProtobufFormat.mediaType);
});
