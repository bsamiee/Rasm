import { assert, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import type { CloudEventError } from '@rasm/cloudevents/errors';
import { CloudEvent } from '@rasm/cloudevents/event';
import { AvroFormat } from '@rasm/cloudevents/formats/avro';
import { Option, Result } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const minimal = { specversion: '1.0', id: 'i', source: '/', type: 't' } as const;

// --- [TESTS] ---------------------------------------------------------------------------

it('reads the Avro spec map-of-unions and data union from an independent binary vector', () => {
    const bytes = Uint8Array.fromHex('08046964060269167370656376657273696f6e0606312e300c736f7572636506022f0874797065060274000c0278');
    const event = Result.getOrThrow(AvroFormat.decode(bytes));
    assert.deepStrictEqual(event.attributes(), minimal);
    assertSome(event.data, 'x');
});

it('decodes a native nested Avro CloudEventData map entry from its distinct union tag', () => {
    const bytes = Uint8Array.fromHex('08046964060269167370656376657273696f6e0606312e300c736f7572636506022f08747970650602740006040e64657461696c7304040a636f756e74080000000000003140086e616d650a0a6f72646572000c616374697665020000');
    const event = Result.getOrThrow(AvroFormat.decode(bytes));
    assert.deepStrictEqual(event.data, Option.some({ details: { count: 17, name: 'order' }, active: false }));
});

it.each([
    { label: 'bytes', data: Uint8Array.of(0xab, 0xcd), suffix: '0004abcd' },
    { label: 'boolean', data: true, suffix: '0401' },
    { label: 'double', data: 0.25, suffix: '0a000000000000d03f' },
    { label: 'string', data: 'x', suffix: '0c0278' },
])('uses the Avro spec data union and physical encoding for $label', ({ data, suffix }) => {
    const event = CloudEvent.make({ ...minimal, data: Option.some(data) });
    const encoded = Result.getOrThrow(AvroFormat.encode(event)).body;
    assert.strictEqual(encoded.toHex().endsWith(suffix), true);
    assertSome(Result.getOrThrow(AvroFormat.decode(encoded)).data, data);
});

it('writes absent data under the Avro null branch', () => {
    const absent = Result.getOrThrow(AvroFormat.encode(CloudEvent.make(minimal))).body;
    assert.strictEqual(absent.toHex().endsWith('02'), true);
    assertNone(Result.getOrThrow(AvroFormat.decode(absent)).data);
});

it('carries a primitive array, which the Avro data union lacks, as JSON bytes', () => {
    const bytes = Result.getOrThrow(AvroFormat.encode(CloudEvent.make({ ...minimal, data: Option.some([1, 2, 3]) }))).body;
    assert.strictEqual(bytes.subarray(-9).toHex(), '000e5b312c322c335d');
    const decoded = Result.getOrThrow(AvroFormat.decode(bytes));
    assert.strictEqual(decoded.datacontenttype, 'application/json');
    assertSome(decoded.data, [1, 2, 3]);
});

it('rejects a non-binary representation in Avro format', () => {
    const error = AvroFormat.decode('{}').pipe(Result.getFailure, Option.getOrThrow);
    assert.strictEqual(error.reason._tag, 'Malformed');
    assert.strictEqual(error.subject, AvroFormat.mediaType);
});

it('refuses a batch, which the Avro event format does not define', () => {
    const event = CloudEvent.make(minimal);
    const refusals = [AvroFormat.encode([event]), AvroFormat.decodeBatch(new Uint8Array())].map((result) => result.pipe(Result.getFailure<unknown, CloudEventError>, Option.getOrThrow));
    assert.deepStrictEqual(
        refusals.map(({ reason }) => reason._tag),
        ['UnsupportedMediaType', 'UnsupportedMediaType'],
    );
});
