import { assert, it } from '@effect/vitest';
import { CloudEvent } from '@rasm/cloudevents/event';
import { ByteSize, DateTime, Effect, Option, Result, Schema, SchemaIssue, Tracer } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { HttpTraceContext } from 'effect/http';
import { TestClock } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const required = { id: 'A234-1234-1234', source: '/mycontext', type: 'com.example.someevent' };
const parent = Tracer.externalSpan({ traceId: '4bf92f3577b34da6a3ce929d0e0e4736', spanId: '00f067aa0ba902b7', sampled: true });
const traced = CloudEvent.make({ ...required, subject: 'order/7', extensions: { traceparent: `00-${parent.traceId}-${parent.spanId}-01`, tracestate: 'vendor=value', baggage: 'tenant=acme,tier=gold' } });
const encoder = new TextEncoder();

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatIssue = SchemaIssue.makeFormatterStandardSchemaV1();

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    { field: 'id', value: '' },
    { field: 'source', value: '' },
    { field: 'source', value: '/invalid space' },
    { field: 'source', value: '/invalid%2' },
    { field: 'specversion', value: '0.3' },
    { field: 'dataschema', value: '/relative/schema' },
    { field: 'datacontenttype', value: 'not a media type' },
])('rejects CloudEvents 1.0 context attribute $field=$value', ({ field, value }) => {
    const result = CloudEvent.fromAttributes({ ...required, specversion: '1.0', [field]: value }, Option.none());
    const failure = result.pipe(Result.getFailure, Option.getOrThrow);
    assert.deepStrictEqual(
        formatIssue(failure.issue).issues.map(({ path }) => path),
        [[field]],
    );
});

it.each([
    { text: 'urn:example:order:123', absolute: true },
    { text: 'https://example.org/a%20b?x=y', absolute: true },
    { text: '//example.org/path', absolute: false },
    { text: '../sensors/temperature', absolute: false },
    { text: '#fragment', absolute: false },
])('accepts RFC 3986 URI reference $text and classifies absolute=$absolute', ({ text, absolute }) => {
    assert.strictEqual(Schema.is(CloudEvent.UriReference)(text), true);
    assert.strictEqual(Schema.is(CloudEvent.Uri)(text), absolute);
});

it.each([
    { input: '1990-12-31T23:59:60Z', normalized: '1991-01-01T00:00:00.000Z' },
    { input: '1990-12-31T15:59:60-08:00', normalized: '1991-01-01T00:00:00.000Z' },
    { input: '2024-02-29T12:34:56.789+02:30', normalized: '2024-02-29T10:04:56.789Z' },
])('decodes RFC 3339 timestamp $input to $normalized', ({ input, normalized }) => {
    assert.strictEqual(DateTime.formatIso(Schema.decodeSync(CloudEvent.Timestamp)(input)), normalized);
});

it.each(['2023-02-29T00:00:00Z', '2024-04-31T00:00:00Z', '2024-01-01T24:00:00Z', '1990-12-31T12:03:60Z', '2024-01-01T00:00:00'])('refuses invalid RFC 3339 timestamp %s', (input) => {
    const event = CloudEvent.fromAttributes({ ...required, specversion: '1.0', time: input }, Option.none());
    const failure = event.pipe(Result.getFailure, Option.getOrThrow);
    const paths = formatIssue(failure.issue).issues.map(({ path }) => path);
    assert.isNotEmpty(paths);
    assert.deepStrictEqual(
        paths,
        paths.map(() => ['time']),
    );
});

it.each([
    { value: 'Euro € 😀', valid: true },
    { value: 'line\nfeed', valid: false },
    { value: '\u007F', valid: false },
    { value: '\uD800', valid: false },
    { value: '\uFFFF', valid: false },
])('validates CloudEvents Unicode String %j', ({ value, valid }) => {
    assert.strictEqual(Schema.is(CloudEvent.String)(value), valid);
});

it.each([
    { name: 'traceparent', valid: true, recommended: true },
    { name: '123', valid: true, recommended: false },
    { name: 'abcdefghijklmnopqrstu', valid: true, recommended: false },
    { name: 'partition-key', valid: false, recommended: false },
    { name: 'Subject', valid: false, recommended: false },
    { name: 'id', valid: false, recommended: false },
    { name: 'data', valid: false, recommended: false },
])('validates extension name $name and recommendation independently', ({ name, valid, recommended }) => {
    assert.strictEqual(Schema.is(CloudEvent.AttributeName)(name), valid);
    assert.strictEqual(Schema.is(CloudEvent.RecommendedAttributeName)(name), recommended);
});

it.each([
    { contentType: undefined, expected: 'Unspecified' },
    { contentType: 'Application/JSON; charset=UTF-8', expected: 'Json' },
    { contentType: 'application/problem+json', expected: 'Json' },
    { contentType: 'text/plain', expected: 'Text' },
    { contentType: 'application/atom+xml', expected: 'Text' },
    { contentType: 'application/vnd.example+protobuf', expected: 'Protobuf' },
    { contentType: 'image/png', expected: 'Binary' },
])('classifies media type $contentType as $expected', ({ contentType, expected }) => {
    assert.strictEqual(CloudEvent.MediaType.of(contentType), expected);
});

it.each([
    { label: 'absent data', fields: {}, expected: Option.none() },
    { label: 'raw bytes with default media type', fields: { data: Option.some(Uint8Array.of(1, 2)) }, expected: Option.some({ bytes: Uint8Array.of(1, 2), contentType: 'application/octet-stream' }) },
    { label: 'raw bytes with declared media type', fields: { datacontenttype: 'image/png', data: Option.some(Uint8Array.of(137, 80)) }, expected: Option.some({ bytes: Uint8Array.of(137, 80), contentType: 'image/png' }) },
    { label: 'JSON value with default media type', fields: { data: Option.some({ count: 3 }) }, expected: Option.some({ bytes: encoder.encode('{"count":3}'), contentType: 'application/json' }) },
])('encodes event body for $label', ({ fields, expected }) => {
    const body = Result.getOrThrow(CloudEvent.make({ ...required, ...fields }).body);
    assert.deepStrictEqual(body, expected);
});

it('refuses a body for non-text data under a text media type', () => {
    const event = CloudEvent.make({ ...required, datacontenttype: 'text/plain', data: Option.some({ not: 'text' }) });
    const failure = event.body.pipe(Result.getFailure, Option.getOrThrow);
    assert.deepStrictEqual([failure.reason._tag, failure.subject], ['Malformed', 'data']);
});

it('refuses a patch that breaks a context attribute', () => {
    const failure = CloudEvent.make(required).with({ id: '' }).pipe(Result.getFailure, Option.getOrThrow);
    assert.deepStrictEqual([failure.reason._tag, failure.subject], ['Malformed', 'CloudEvent']);
});

it.each([
    { label: 'unspecified media with JSON bytes', mediaType: 'Unspecified' as const, bytes: encoder.encode('{"n":1}'), expected: { n: 1 } },
    { label: 'unspecified media with non-UTF-8 bytes', mediaType: 'Unspecified' as const, bytes: Uint8Array.of(0xff, 0x00), expected: Uint8Array.of(0xff, 0x00) },
    { label: 'binary media', mediaType: 'Binary' as const, bytes: encoder.encode('{"n":1}'), expected: encoder.encode('{"n":1}') },
])('decodes data bytes under $label', ({ mediaType, bytes, expected }) => {
    assert.deepStrictEqual(Result.getOrThrow(CloudEvent.decodeData(bytes, mediaType)), expected);
});

it.each([
    { label: 'invalid JSON under Json media type', mediaType: 'Json' as const, bytes: encoder.encode('{bad') },
    { label: 'invalid UTF-8 under Text media type', mediaType: 'Text' as const, bytes: Uint8Array.of(0xff, 0xfe) },
])('rejects $label as Malformed', ({ mediaType, bytes }) => {
    const failure = CloudEvent.decodeData(bytes, mediaType).pipe(Result.getFailure, Option.getOrThrow);
    assert.deepStrictEqual([failure.reason._tag, failure.subject], ['Malformed', 'data']);
});

it('uses UTF-8 byte counts at the 64 KiB recommended estimate threshold', () => {
    const fields = { id: 'i', source: '/s', type: 't' };
    const at = CloudEvent.make({ ...fields, data: Option.some('é'.repeat(32_753)) });
    const over = CloudEvent.make({ ...fields, data: Option.some(`${'é'.repeat(32_753)}a`) });
    assert.strictEqual(at.estimatedWireSize, ByteSize.bytes(65_536));
    assert.strictEqual(at.withinRecommendedWireSize, true);
    assert.strictEqual(over.withinRecommendedWireSize, false);
});

it.prop('encodes arbitrary UTF-8 text as bytes with its declared media type', { text: Schema.String }, ({ text }) => {
    const event = CloudEvent.make({ ...required, data: Option.some(text), datacontenttype: 'text/plain' });
    assert.deepStrictEqual(event.body.pipe(Result.getOrThrow, Option.getOrThrow), { bytes: encoder.encode(text), contentType: 'text/plain' });
});

it.effect(
    'creates an event with the clock time and a version 7 UUID',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(Date.parse('2024-03-01T09:08:07Z'));
        const generated = yield* CloudEvent.create({ source: '/mycontext', type: 'com.example.someevent' });
        assert.match(generated.id, /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/v);
        assert.deepStrictEqual(generated.time, DateTime.makeUnsafe('2024-03-01T09:08:07.000Z'));
    }, Effect.provide(SecureRandom.layerWebCrypto)),
);

it.effect(
    'keeps a caller id and time over generated ones',
    Effect.fnUntraced(function* () {
        const fixedTime = DateTime.makeUnsafe('2022-01-02T03:04:05.000Z');
        const explicit = yield* CloudEvent.create({ id: 'caller-id', time: fixedTime, source: '/mycontext', type: 'com.example.someevent' });
        assert.strictEqual(explicit.id, 'caller-id');
        assert.deepStrictEqual(explicit.time, fixedTime);
    }, Effect.provide(SecureRandom.layerWebCrypto)),
);

it('links a received trace to the event that carried it', () => {
    const link = Option.getOrThrow(traced.spanLink);
    assert.deepStrictEqual([link.span.traceId, link.span.spanId], [parent.traceId, parent.spanId]);
    assert.deepStrictEqual(link.attributes, { 'cloudevents.event_id': required.id, 'cloudevents.event_source': required.source, 'cloudevents.event_spec_version': '1.0', 'cloudevents.event_type': required.type, 'cloudevents.event_subject': 'order/7' });
});

it.effect(
    'runs work under the received trace with its baggage',
    Effect.fnUntraced(function* () {
        const [span, baggage] = yield* traced.withSpan('receive', Effect.all([Effect.currentSpan, HttpTraceContext.CurrentBaggage]));
        assert.strictEqual(span.traceId, parent.traceId);
        assert.strictEqual(Option.getOrThrow(span.parent).spanId, parent.spanId);
        assert.deepStrictEqual(Object.fromEntries(baggage), { tenant: { value: 'acme' }, tier: { value: 'gold' } });
    }),
);

it.effect(
    'forwards the current span with the received trace state and baggage',
    Effect.fnUntraced(function* () {
        const [span, forwarded] = yield* traced.withSpan('forward', Effect.all([Effect.currentSpan, CloudEvent.make(required).injectTraceContext()]));
        assert.deepStrictEqual(forwarded.extensions, { traceparent: `00-${parent.traceId}-${span.spanId}-01`, tracestate: 'vendor=value', baggage: 'tenant=acme,tier=gold' });
    }),
);

it.effect(
    'adds no trace attributes when propagation is disabled',
    Effect.fnUntraced(
        function* () {
            const suppressed = yield* traced.withSpan('suppressed', CloudEvent.make(required).injectTraceContext());
            assert.deepStrictEqual(suppressed.extensions, {});
        },
        Effect.provideService(Tracer.DisablePropagation, true),
    ),
);

it.effect.each([
    { label: 'no link of its own', links: [] },
    { label: 'the same link already', links: [Option.getOrThrow(traced.spanLink)] },
])(
    'links a root span to the received trace once when it has $label',
    Effect.fnUntraced(function* ({ links }) {
        const span = yield* traced.withSpan('root', Effect.currentSpan, { root: true, links });
        assert.notStrictEqual(span.traceId, parent.traceId);
        assert.deepStrictEqual(
            span.links.map((link) => link.span.spanId),
            [parent.spanId],
        );
    }),
);
