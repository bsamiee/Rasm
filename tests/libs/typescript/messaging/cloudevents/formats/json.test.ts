import { assert, it } from '@effect/vitest';
import { CloudEvent } from '@rasm/cloudevents/event';
import { JsonFormat } from '@rasm/cloudevents/formats/json';
import { DateTime, Effect, Option, Result, Schema, Stream } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const context = { specversion: '1.0', id: 'A234-1234-1234', source: '/mycontext', type: 'com.example.someevent', time: '2018-04-05T17:31:00Z' } as const;
const minimal = { specversion: '1.0', id: 'i', source: '/', type: 't' } as const;
const encoder = new TextEncoder();
const decoder = new TextDecoder();
const Json = Schema.fromJsonString(Schema.Json);

// --- [TESTS] ---------------------------------------------------------------------------

it.prop(
    'round-trips CNCF JSON format 3.1 objects with context extensions',
    { count: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 10_000 })), active: Schema.Boolean },
    ({ count, active }) => {
        const payload = { count, active };
        const wire = Schema.encodeSync(Json)({ ...context, datacontenttype: 'application/json', comexampleextension1: 'value', data: payload });
        const event = Result.getOrThrow(JsonFormat.event.decode(wire));
        assert.deepStrictEqual(event.data, Option.some(payload));
        assert.deepStrictEqual(event.extensions, { comexampleextension1: 'value' });
        assert.strictEqual(DateTime.formatIso(Option.fromUndefinedOr(event.time).pipe(Option.getOrThrow)), '2018-04-05T17:31:00.000Z');
        assert.deepStrictEqual(Result.getOrThrow(JsonFormat.event.decode(Result.getOrThrow(JsonFormat.event.encode(event)))), event);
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
