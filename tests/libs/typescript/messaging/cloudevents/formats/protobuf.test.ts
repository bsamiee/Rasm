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
    { label: 'JSON text data field 7', hex: '3a03227822', expected: Option.some('x') },
    { label: 'JSON object text data field 7', hex: '3a077b2261223a317d', expected: Option.some({ a: 1 }) },
    { label: 'Any data field 8', hex: '42070a0178120200ff', expected: Option.some({ typeUrl: 'x', value: Uint8Array.of(0, 255) }) },
])('interchanges the io.cloudevents.v1.CloudEvent wire vector for $label', ({ hex, expected }) => {
    const bytes = Bytes.concat([requiredFields, Uint8Array.fromHex(hex)]);
    const event = Result.getOrThrow(ProtobufFormat.event.decode(bytes));
    assert.deepStrictEqual(event.attributes, minimal);
    assert.deepStrictEqual(event.data, expected);
    assert.deepStrictEqual(Result.getOrThrow(ProtobufFormat.event.encode(event)), bytes);
});

it('keeps text_data unparsed as a string when datacontenttype is text/plain', () => {
    const bytes = Bytes.concat([requiredFields, Uint8Array.fromHex('2a1f0a0f64617461636f6e74656e7474797065120c1a0a746578742f706c61696e3a077b2261223a317d')]);
    const event = Result.getOrThrow(ProtobufFormat.event.decode(bytes));
    assert.deepStrictEqual(event.data, Option.some('{"a":1}'));
    assert.deepStrictEqual(Result.getOrThrow(ProtobufFormat.event.encode(event)), bytes);
});

it('interchanges typed attribute map variants (ce_uri, ce_boolean, ce_integer, ce_bytes) by their proto field numbers', () => {
    const bytes = Bytes.concat([requiredFields, ...['2a1e0a0a64617461736368656d6112102a0e68747470733a2f2f652e696f2f73', '2a0a0a04666c616712020801', '2a090a036e756d12021007', '2a0b0a0372617712042202abcd'].map(Uint8Array.fromHex)]);
    const event = Result.getOrThrow(ProtobufFormat.event.decode(bytes));
    assert.strictEqual(event.dataschema, 'https://e.io/s');
    assert.deepStrictEqual(event.extensions, { flag: true, num: 7, raw: Uint8Array.of(0xab, 0xcd) });
    assert.deepStrictEqual(Result.getOrThrow(ProtobufFormat.event.encode(event)), bytes);
});

it('encodes a timestamp before the Unix epoch with positive nanos in the protobuf timestamp map entry', () => {
    const timestamp = DateTime.makeUnsafe('1969-12-31T23:59:59.250Z');
    const event = CloudEvent.make({ ...minimal, time: timestamp });
    const wire = Result.getOrThrow(ProtobufFormat.event.encode(event));
    assert.deepStrictEqual(wire, Bytes.concat([requiredFields, Uint8Array.fromHex('2a1a0a0474696d6512123a1008ffffffffffffffffff011080e59a77')]));
    assert.strictEqual(DateTime.formatIso(Option.fromUndefinedOr(Result.getOrThrow(ProtobufFormat.event.decode(wire)).time).pipe(Option.getOrThrow)), '1969-12-31T23:59:59.250Z');
});

it('represents a protobuf batch as repeated field 1 preserving order and the empty batch', () => {
    const bytes = Bytes.concat([Uint8Array.of(0x0a, 0x0e), requiredFields, Uint8Array.fromHex('0a0e0a016a12012f1a03312e30220174')]);
    const events = Result.getOrThrow(ProtobufFormat.batch.decode(bytes));
    assert.deepStrictEqual(
        events.map(({ id }) => id),
        ['i', 'j'],
    );
    assert.deepStrictEqual(Result.getOrThrow(ProtobufFormat.batch.encode(events)), bytes);
    assert.deepStrictEqual(Result.getOrThrow(ProtobufFormat.batch.decode(new Uint8Array())), []);
});

it.each([
    { label: 'non-binary string', input: '{}' },
    { label: 'truncated protobuf wire', input: Uint8Array.of(0x0a, 0x05, 0x69) },
])('rejects $label in Protobuf format as Malformed', ({ input }) => {
    const error = ProtobufFormat.event.decode(input).pipe(Result.getFailure, Option.getOrThrow);
    assert.strictEqual(error.reason._tag, 'Malformed');
    assert.strictEqual(error.subject, ProtobufFormat.event.mediaType);
});
