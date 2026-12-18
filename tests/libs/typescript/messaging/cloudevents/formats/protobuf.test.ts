import { assert, it } from '@effect/vitest';
import { CloudEvent } from '@rasm/cloudevents/event';
import { ProtobufFormat } from '@rasm/cloudevents/formats/protobuf';
import { DateTime, Option, Result } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const minimal = { specversion: '1.0', id: 'i', source: '/', type: 't' } as const;
const protoRequired = '0a016912012f1a03312e30220174';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { label: 'absent data', hex: protoRequired, expected: Option.none() },
    { label: 'binary data field 6', hex: `${protoRequired}320200ff`, expected: Option.some(Uint8Array.of(0, 255)) },
    { label: 'JSON text data field 7', hex: `${protoRequired}3a03227822`, expected: Option.some('x') },
    { label: 'Any data field 8', hex: `${protoRequired}42070a0178120200ff`, expected: Option.some({ typeUrl: 'x', value: Uint8Array.of(0, 255) }) },
])('interchanges the io.cloudevents.v1.CloudEvent wire vector for $label', ({ hex, expected }) => {
    const bytes = Uint8Array.fromHex(hex);
    const event = Result.getOrThrow(ProtobufFormat.event.decode(bytes));
    assert.deepStrictEqual(event.attributes, minimal);
    assert.deepStrictEqual(event.data, expected);
    assert.deepStrictEqual(Result.getOrThrow(ProtobufFormat.event.encode(event)), bytes);
});

it('encodes a timestamp before the Unix epoch with positive nanos in the protobuf timestamp map entry', () => {
    const timestamp = DateTime.makeUnsafe('1969-12-31T23:59:59.250Z');
    const event = CloudEvent.make({ ...minimal, time: timestamp });
    const wire = Result.getOrThrow(ProtobufFormat.event.encode(event));
    assert.strictEqual(wire.toHex(), `${protoRequired}2a1a0a0474696d6512123a1008ffffffffffffffffff011080e59a77`);
    assert.strictEqual(DateTime.formatIso(Option.fromUndefinedOr(Result.getOrThrow(ProtobufFormat.event.decode(wire)).time).pipe(Option.getOrThrow)), '1969-12-31T23:59:59.250Z');
});

it('represents a protobuf batch as repeated field 1 preserving order and the empty batch', () => {
    const bytes = Uint8Array.fromHex(`0a0e${protoRequired}0a0e0a016a12012f1a03312e30220174`);
    const events = Result.getOrThrow(ProtobufFormat.batch.decode(bytes));
    assert.deepStrictEqual(
        events.map(({ id }) => id),
        ['i', 'j'],
    );
    assert.deepStrictEqual(Result.getOrThrow(ProtobufFormat.batch.encode(events)), bytes);
    assert.deepStrictEqual(Result.getOrThrow(ProtobufFormat.batch.decode(new Uint8Array())), []);
});

it('rejects a non-binary representation in Protobuf format', () => {
    const error = ProtobufFormat.event.decode('{}').pipe(Result.getFailure, Option.getOrThrow);
    assert.strictEqual(error.reason._tag, 'Malformed');
    assert.strictEqual(error.subject, ProtobufFormat.event.mediaType);
});
