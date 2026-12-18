import { assert, it } from '@effect/vitest';
import { CloudEvent } from '@rasm/cloudevents/event';
import { AvroFormat } from '@rasm/cloudevents/formats/avro';
import { Option, Result } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const minimal = { specversion: '1.0', id: 'i', source: '/', type: 't' } as const;

// --- [TESTS] ---------------------------------------------------------------------------

it('reads the Avro spec map-of-unions and data union from an independent binary vector', () => {
    const bytes = Uint8Array.fromHex('08046964060269167370656376657273696f6e0606312e300c736f7572636506022f0874797065060274000c0278');
    const event = Result.getOrThrow(AvroFormat.decode(bytes));
    assert.deepStrictEqual(event.attributes, minimal);
    assert.deepStrictEqual(event.data, Option.some('x'));
});

it('decodes a native nested Avro CloudEventData map entry from its distinct union tag', () => {
    const bytes = Uint8Array.fromHex('08046964060269167370656376657273696f6e0606312e300c736f7572636506022f08747970650602740006040e64657461696c7304040a636f756e74080000000000003140086e616d650a0a6f72646572000c616374697665020000');
    const event = Result.getOrThrow(AvroFormat.decode(bytes));
    assert.deepStrictEqual(event.data, Option.some({ details: { count: 17, name: 'order' }, active: false }));
});

it.each([
    { label: 'boolean', data: true, suffix: '0401' },
    { label: 'double', data: 0.25, suffix: '0a000000000000d03f' },
    { label: 'string', data: 'x', suffix: '0c0278' },
])('uses the Avro spec data union and physical encoding for $label', ({ data, suffix }) => {
    const event = CloudEvent.make({ ...minimal, data: Option.some(data) });
    const encoded = Result.getOrThrow(AvroFormat.encode(event));
    assert.strictEqual(encoded.toHex().endsWith(suffix), true);
    assert.deepStrictEqual(Result.getOrThrow(AvroFormat.decode(encoded)).data, Option.some(data));
});

it('rejects a non-binary representation in Avro format', () => {
    const error = AvroFormat.decode('{}').pipe(Result.getFailure, Option.getOrThrow);
    assert.strictEqual(error.reason._tag, 'Malformed');
    assert.strictEqual(error.subject, AvroFormat.mediaType);
});
