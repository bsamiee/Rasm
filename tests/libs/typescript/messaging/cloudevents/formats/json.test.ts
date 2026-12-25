import { assert, it } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { CloudEvent } from '@rasm/cloudevents/event';
import { JsonFormat } from '@rasm/cloudevents/formats/json';
import { DateTime, Effect, Option, Result, Schema, Stream, Struct } from 'effect';
import { TestClock } from 'effect/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Json);

// --- [FIXTURES] ------------------------------------------------------------------------

const context = { specversion: '1.0', id: 'A234-1234-1234', source: '/mycontext', type: 'com.example.someevent', time: '2018-04-05T17:31:00Z' } as const;
const minimal = { specversion: '1.0', id: 'i', source: '/', type: 't' } as const;
const encoder = new TextEncoder();
const decoder = new TextDecoder();

// --- [TESTS] ---------------------------------------------------------------------------

it.prop('reads CNCF JSON context extensions and writes an equivalent envelope with canonical time', { count: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 10_000 })), active: Schema.Boolean }, ({ count, active }) => {
    const wire = { ...context, time: '2018-04-05T19:01:00+01:30', datacontenttype: 'application/json', comexampleextension1: 'value', data: { count, active } };
    const event = Result.getOrThrow(JsonFormat.event.decode(Schema.encodeSync(Json)(wire)));
    assertSome(event.data, wire.data);
    assert.deepStrictEqual(event.extensions, { comexampleextension1: 'value' });
    assert.strictEqual(DateTime.formatIso(Option.fromUndefinedOr(event.time).pipe(Option.getOrThrow)), '2018-04-05T17:31:00.000Z');
    assert.deepStrictEqual(JsonFormat.event.encode(event).pipe(Result.getOrThrow, Schema.decodeSync(Json)), { ...wire, time: '2018-04-05T17:31:00.000Z' });
});

it.each([
    { label: 'absent payload', wire: {}, expected: Option.none() },
    { label: 'explicit JSON null', wire: { data: null }, expected: Option.some(null) },
    { label: 'JSON string containing JSON syntax', wire: { data: '{"a":1}' }, expected: Option.some('{"a":1}') },
    { label: 'base64 binary', wire: { datacontenttype: 'application/octet-stream', data_base64: 'AP8Q' }, expected: Option.some(Uint8Array.of(0, 255, 16)) },
    { label: 'XML text with null extension', wire: { datacontenttype: 'application/xml', data: '<much wow="xml"/>', unsetextension: null }, expected: Option.some('<much wow="xml"/>') },
    { label: 'null optional standard attributes', wire: { datacontenttype: null, dataschema: null, subject: null, time: null }, expected: Option.none() },
])('decodes CNCF JSON format 3.1–3.2 $label without changing the data type', ({ wire, expected }) => {
    const encoded = Schema.encodeSync(Json)({ ...context, ...wire });
    const fromText = Result.getOrThrow(JsonFormat.event.decode(encoded));
    const fromBytes = Result.getOrThrow(JsonFormat.event.decode(encoder.encode(encoded)));
    assert.deepStrictEqual(fromText, fromBytes);
    assert.deepStrictEqual(fromText.data, expected);
    assert.deepStrictEqual(fromText.extensions, {});
});

it.each([
    { datacontenttype: 'application/octet-stream', data: Uint8Array.of(0, 255, 16), member: { data_base64: 'AP8Q' } },
    { datacontenttype: 'text/plain', data: 'plain text', member: { data: 'plain text' } },
])('writes $datacontenttype data as $member alone', ({ datacontenttype, data, member }) => {
    const event = CloudEvent.make({ ...minimal, datacontenttype, data: Option.some(data) });
    assert.deepStrictEqual(JsonFormat.event.encode(event).pipe(Result.getOrThrow, Schema.decodeSync(Json)), { ...minimal, datacontenttype, ...member });
});

it('refuses to write non-text data under a text media type', () => {
    const invalidText = CloudEvent.make({ ...minimal, datacontenttype: 'text/plain', data: Option.some({ not: 'string' }) });
    const failure = JsonFormat.event.encode(invalidText).pipe(Result.getFailure, Option.getOrThrow);
    assert.deepStrictEqual([failure.reason._tag, failure.subject], ['Malformed', 'application/cloudevents+json']);
});

it.each([
    { label: 'both payload members', input: Schema.encodeSync(Json)({ ...context, data: null, data_base64: 'AP8Q' }) },
    { label: 'invalid base64', input: Schema.encodeSync(Json)({ ...context, data_base64: '???' }) },
    { label: 'invalid event version', input: Schema.encodeSync(Json)({ ...context, specversion: '0.3' }) },
    { label: 'invalid UTF-8 bytes', input: Uint8Array.of(0x7b, 0xff, 0x7d) },
])('rejects a structured JSON envelope with $label', ({ input }) => {
    const error = JsonFormat.event.decode(input).pipe(Result.getFailure, Option.getOrThrow);
    assert.deepStrictEqual(error.reason, { _tag: 'Malformed' });
    assert.strictEqual(error.subject, 'application/cloudevents+json');
});

it('encodes and decodes a structured JSON batch directly', () => {
    const events = [CloudEvent.make({ ...minimal, data: Option.some(1) }), CloudEvent.make({ ...minimal, id: 'j', data: Option.some('two') })];
    const encoded = Result.getOrThrow(JsonFormat.batch.encode(events));
    assert.deepStrictEqual(Schema.decodeSync(Json)(encoded), [
        { ...minimal, data: 1 },
        { ...minimal, id: 'j', data: 'two' },
    ]);
    const received = '[{"specversion":"1.0","id":"j","source":"/stock","type":"t","data":null},{"specversion":"1.0","id":"k","source":"/","type":"t","data":"two"}]';
    assert.deepStrictEqual(
        Result.getOrThrow(JsonFormat.batch.decode(received)).map(({ id, source, data }) => [id, source, data]),
        [
            ['j', '/stock', Option.some(null)],
            ['k', '/', Option.some('two')],
        ],
    );
});

it.effect(
    'streams a JSON array whose chunks split characters and events',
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
    }),
);

it.effect(
    'emits an event once its own bytes arrive, before the array ends',
    Effect.fnUntraced(function* () {
        const opening = encoder.encode(`[${yield* Schema.encodeEffect(Json)(minimal)},`);
        const arrived = yield* JsonFormat.decodeStream(Stream.concat(Stream.make(opening), Stream.never)).pipe(Stream.runHead, Effect.timeoutOption('2 seconds'), TestClock.withLive);
        assertSome(arrived.pipe(Option.flatten, Option.map(Struct.get('id'))), minimal.id);
    }),
);

it.effect(
    'streams no events as an empty JSON array',
    Effect.fnUntraced(function* () {
        const output = yield* JsonFormat.encodeStream(Stream.empty).pipe(Stream.runCollect);
        assert.strictEqual(output.map((bytes) => decoder.decode(bytes)).join(''), '[]');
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
