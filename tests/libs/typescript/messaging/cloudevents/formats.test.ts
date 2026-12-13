import { assert, it } from '@effect/vitest';
import { CloudEvent } from '@rasm/cloudevents/event';
import { AvroFormat } from '@rasm/cloudevents/formats/avro';
import { JsonFormat } from '@rasm/cloudevents/formats/json';
import { ProtobufFormat } from '@rasm/cloudevents/formats/protobuf';
import cloudevents, { HTTP } from 'cloudevents';
import { DateTime, Effect, Option, Result, Schema, Stream } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const context = { specversion: '1.0', id: 'A234-1234-1234', source: '/mycontext', type: 'com.example.someevent', time: '2018-04-05T17:31:00Z' } as const;
const minimal = { specversion: '1.0', id: 'i', source: '/', type: 't' } as const;
const encoder = new TextEncoder();
const decoder = new TextDecoder();
const Json = Schema.fromJsonString(Schema.Json);
const protoRequired = '0a016912012f1a03312e30220174';

// --- [TESTS] ---------------------------------------------------------------------------

it.prop(
    'interoperates with the CNCF CloudEvents SDK for JSON objects and context extensions',
    { count: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 10_000 })), active: Schema.Boolean },
    ({ count, active }) => {
        const payload = { count, active };
        const reference = new cloudevents.CloudEvent({ ...context, datacontenttype: 'application/json', comexampleextension1: 'value', data: payload });
        const wire = Schema.decodeUnknownSync(Schema.String)(HTTP.structured(reference).body);
        const event = Result.getOrThrow(JsonFormat.event.decode(wire));
        assert.deepStrictEqual(event.data, Option.some(payload));
        assert.deepStrictEqual(event.extensions, { comexampleextension1: 'value' });
        assert.strictEqual(DateTime.formatIso(Option.fromUndefinedOr(event.time).pipe(Option.getOrThrow)), '2018-04-05T17:31:00.000Z');
        const encoded = Result.getOrThrow(JsonFormat.event.encode(event));
        assert.deepStrictEqual(Schema.decodeSync(Json)(encoded), Schema.decodeSync(Json)(wire));
    },
    { arbitrary: { seed: 303 } },
);

it.each([
    { label: 'absent payload', wire: {}, expected: Option.none() },
    { label: 'explicit JSON null', wire: { data: null }, expected: Option.some(null) },
    { label: 'JSON string containing JSON syntax', wire: { data: '{"a":1}' }, expected: Option.some('{"a":1}') },
    { label: 'base64 binary', wire: { datacontenttype: 'application/octet-stream', data_base64: 'AP8Q' }, expected: Option.some(Uint8Array.of(0, 255, 16)) },
    { label: 'XML text', wire: { datacontenttype: 'application/xml', data: '<much wow="xml"/>', unsetextension: null }, expected: Option.some('<much wow="xml"/>') },
])('decodes CNCF JSON format 3.1–3.2 $label without changing the data type', ({ wire, expected }) => {
    const event = Result.getOrThrow(JsonFormat.event.decode(Schema.encodeSync(Json)({ ...context, ...wire })));
    assert.deepStrictEqual(event.data, expected);
    assert.deepStrictEqual(event.extensions, {});
});

it('serializes binary data as the exclusive Base64 member', () => {
    const event = CloudEvent.make({ ...minimal, datacontenttype: 'application/octet-stream', data: Option.some(Uint8Array.of(0, 255, 16)) });
    assert.deepStrictEqual(JsonFormat.event.encode(event).pipe(Result.getOrThrow, Schema.decodeSync(Json)), { ...minimal, datacontenttype: 'application/octet-stream', data_base64: 'AP8Q' });
});

it.each([
    { label: 'both payload members', wire: { ...context, data: null, data_base64: 'AP8Q' } },
    { label: 'invalid base64', wire: { ...context, data_base64: '???' } },
    { label: 'invalid event version', wire: { ...context, specversion: '0.3' } },
])('rejects a structured JSON envelope with $label', ({ wire }) => {
    const error = JsonFormat.event.decode(Schema.encodeSync(Json)(wire)).pipe(Result.getFailure, Option.getOrThrow);
    assert.deepStrictEqual(error.reason, { _tag: 'Malformed' });
    assert.strictEqual(error.subject, 'application/cloudevents+json');
});

it.effect(
    'streams the JSON array through split UTF-8 and event boundaries and encodes an empty batch',
    Effect.fnUntraced(function* () {
        const payload = [
            { ...minimal, data: 'Euro € 😀' },
            { ...minimal, id: 'j', data: null },
        ];
        const wire = yield* Schema.encodeEffect(Json)(payload);
        const chunks = Array.from(encoder.encode(wire), (byte) => Uint8Array.of(byte));
        const events = yield* JsonFormat.decodeStream(Stream.fromIterable(chunks)).pipe(Stream.runCollect);
        assert.deepStrictEqual(
            events.map(({ id, data }) => ({ id, data })),
            [
                { id: 'i', data: Option.some('Euro € 😀') },
                { id: 'j', data: Option.some(null) },
            ],
        );
        const output = yield* JsonFormat.encodeStream(Stream.fromIterable(events)).pipe(Stream.runCollect);
        assert.deepStrictEqual(yield* Schema.decodeEffect(Json)(output.map((bytes) => decoder.decode(bytes)).join('')), payload);
        const empty = yield* JsonFormat.encodeStream(Stream.empty).pipe(Stream.runCollect);
        assert.strictEqual(empty.map((bytes) => decoder.decode(bytes)).join(''), '[]');
    }),
);

it.effect(
    'reports an incomplete JSON batch as malformed instead of returning only the valid prefix',
    Effect.fnUntraced(function* () {
        const prefix = encoder.encode(`[${yield* Schema.encodeEffect(Json)(minimal)},`);
        const error = yield* JsonFormat.decodeStream(Stream.make(prefix)).pipe(Stream.runCollect, Effect.flip);
        assert.strictEqual(error.reason._tag, 'Malformed');
        assert.strictEqual(error.subject, 'application/cloudevents-batch+json');
    }),
);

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

it.each([ProtobufFormat.event, AvroFormat])('rejects a non-binary representation in $mediaType', (format) => {
    const error = format.decode('{}').pipe(Result.getFailure, Option.getOrThrow);
    assert.strictEqual(error.reason._tag, 'Malformed');
    assert.strictEqual(error.subject, format.mediaType);
});
