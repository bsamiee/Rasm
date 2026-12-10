import { assert, it } from '@effect/vitest';
import { CloudEvent } from '@rasm/cloudevents/event';
import { ByteSize, DateTime, Effect, Option, Result, Schema, SchemaIssue, Tracer } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { TestClock } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const required = { id: 'A234-1234-1234', source: '/mycontext', type: 'com.example.someevent' };
const traceId = '4bf92f3577b34da6a3ce929d0e0e4736';
const spanId = '00f067aa0ba902b7';
const traceparent = `00-${traceId}-${spanId}-01`;

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatIssue = SchemaIssue.makeFormatterStandardSchemaV1();

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { field: 'id', value: '' },
    { field: 'source', value: '' },
    { field: 'source', value: '/invalid space' },
    { field: 'source', value: '/invalid%2' },
    { field: 'type', value: '' },
    { field: 'specversion', value: '0.3' },
    { field: 'subject', value: '' },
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
    { value: -2_147_483_648, valid: true },
    { value: 2_147_483_647, valid: true },
    { value: -2_147_483_649, valid: false },
    { value: 2_147_483_648, valid: false },
    { value: 0.5, valid: false },
])('validates signed int32 attribute $value as $valid', ({ value, valid }) => {
    assert.strictEqual(Schema.is(CloudEvent.Integer)(value), valid);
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

it('uses UTF-8 byte counts at the 64 KiB recommended estimate threshold', () => {
    const fields = { id: 'i', source: '/s', type: 't' };
    const at = CloudEvent.make({ ...fields, data: Option.some('é'.repeat(32_753)) });
    const over = CloudEvent.make({ ...fields, data: Option.some(`${'é'.repeat(32_753)}a`) });
    assert.strictEqual(at.estimatedWireSize, ByteSize.bytes(65_536));
    assert.strictEqual(at.withinRecommendedWireSize, true);
    assert.strictEqual(over.withinRecommendedWireSize, false);
});

it.prop(
    'encodes arbitrary UTF-8 text as bytes with its declared media type',
    { text: Schema.String },
    ({ text }) => {
        const event = CloudEvent.make({ ...required, data: Option.some(text), datacontenttype: 'text/plain' });
        assert.deepStrictEqual(event.body.pipe(Result.getOrThrow, Option.getOrThrow), { bytes: new TextEncoder().encode(text), contentType: 'text/plain' });
    },
    { arbitrary: { seed: 301 } },
);

it.effect(
    'creates an event with the clock time and a version 7 UUID',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(Date.parse('2024-03-01T09:08:07Z'));
        const event = yield* CloudEvent.create({ source: '/mycontext', type: 'com.example.someevent' });
        assert.match(event.id, /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/u);
        assert.strictEqual(DateTime.formatIso(Option.fromUndefinedOr(event.time).pipe(Option.getOrThrow)), '2024-03-01T09:08:07.000Z');
    }, Effect.provide(SecureRandom.layerWebCrypto)),
);

it.effect(
    'propagates W3C remote parent and adds CloudEvents span attributes',
    Effect.fnUntraced(
        function* () {
            const event = CloudEvent.make({ ...required, subject: 'order/7', extensions: { traceparent, tracestate: 'vendor=value' } });
            const link = Option.getOrThrow(event.spanLink);
            assert.deepStrictEqual(link.attributes, {
                'cloudevents.event_id': required.id,
                'cloudevents.event_source': required.source,
                'cloudevents.event_spec_version': '1.0',
                'cloudevents.event_type': required.type,
                'cloudevents.event_subject': 'order/7',
            });
            const span = yield* event.withSpan('receive', Effect.currentSpan);
            assert.strictEqual(span.traceId, traceId);
            assert.strictEqual(Option.getOrThrow(span.parent).spanId, spanId);
            const propagated = yield* event.withSpan('forward', event.injectTraceContext());
            assert.match(String(propagated.extensions['traceparent']), /^00-4bf92f3577b34da6a3ce929d0e0e4736-[0-9a-f]{16}-01$/u);
            assert.strictEqual(propagated.extensions['tracestate'], 'vendor=value');
            const explicit = yield* event.withSpan('root', Effect.currentSpan, { root: true });
            assert.notStrictEqual(explicit.traceId, traceId);
            assert.strictEqual(explicit.links[0]?.span.spanId, spanId);
        },
        Effect.provideService(Tracer.DisablePropagation, false),
    ),
);
