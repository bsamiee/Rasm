import { assert, it } from '@effect/vitest';
import { CloudEvent } from '@rasm/cloudevents/event';
import { Arbitrary, ByteSize, DateTime, Effect, Option, Result, Schema, SchemaIssue, Struct, Tracer } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { HttpTraceContext } from 'effect/http';
import { Assert, TestClock } from 'effect/testing';

// --- [VALUES] --------------------------------------------------------------------------

const encoder = new TextEncoder();

// --- [TYPES] ---------------------------------------------------------------------------

const Nesting = Schema.TaggedUnion({ Child: {}, Root: {}, Received: { trace: Schema.Literals([0, 1, 2]), root: Schema.Boolean } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatIssue = SchemaIssue.makeFormatterStandardSchemaV1();

// --- [FIXTURES] ------------------------------------------------------------------------

const parent = Tracer.externalSpan({ traceId: '4bf92f3577b34da6a3ce929d0e0e4736', spanId: '00f067aa0ba902b7', sampled: true });
const required = { id: 'A234-1234-1234', source: '/mycontext', type: 'com.example.someevent' };
const traced = CloudEvent.make({ ...required, subject: 'order/7', extensions: { traceparent: `00-${parent.traceId}-${parent.spanId}-01`, tracestate: 'vendor=value', baggage: 'tenant=acme,tier=gold' } });

// --- [TESTS] ---------------------------------------------------------------------------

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

it('refuses a patch that breaks a context attribute', () => {
    const failure = CloudEvent.make(required).with({ id: '' }).pipe(Result.getFailure, Option.getOrThrow);
    assert.deepStrictEqual([failure.reason._tag, failure.subject], ['Malformed', 'CloudEvent']);
});

it('compares events by their fields, never by content built from them', () => {
    const data = {
        toJSON: () => {
            throw new Error('comparison built the body');
        },
    };
    const first = CloudEvent.make({ ...required, data: Option.some(data) });
    Assert.equals(first, CloudEvent.make({ ...required, data: Option.some(data) }));
    Assert.notEquals(first, CloudEvent.make({ ...required, id: 'other', data: Option.some(data) }));
});

// --- [ATTRIBUTES]

it.each([
    { field: 'id', value: '' },
    { field: 'source', value: '' },
    { field: 'source', value: '/invalid space' },
    { field: 'source', value: '/invalid%2' },
    { field: 'source', value: '//[1:2]/' },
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
    { text: 'https://[2001:db8::1]:8443/orders', absolute: true },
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

// --- [DATA]

it.each([
    { label: 'absent data', fields: {}, expected: Option.none() },
    { label: 'raw bytes with default media type', fields: { data: Option.some(Uint8Array.of(1, 2)) }, expected: Option.some({ bytes: Uint8Array.of(1, 2), contentType: 'application/octet-stream' }) },
    { label: 'raw bytes with declared media type', fields: { datacontenttype: 'image/png', data: Option.some(Uint8Array.of(137, 80)) }, expected: Option.some({ bytes: Uint8Array.of(137, 80), contentType: 'image/png' }) },
    { label: 'JSON value with default media type', fields: { data: Option.some({ count: 3 }) }, expected: Option.some({ bytes: encoder.encode('{"count":3}'), contentType: 'application/json' }) },
    { label: 'text declared in another charset', fields: { datacontenttype: 'text/plain; name="a;charset=b"; charset="ISO-8859-1"; format=flowed', data: Option.some('é') }, expected: Option.some({ bytes: Uint8Array.of(0xc3, 0xa9), contentType: 'text/plain;name="a;charset=b";charset=utf-8;format=flowed' }) },
    { label: 'text declared in UTF-8 by another label', fields: { datacontenttype: 'Text/Plain; Charset=utf8', data: Option.some('é') }, expected: Option.some({ bytes: Uint8Array.of(0xc3, 0xa9), contentType: 'Text/Plain; Charset=utf8' }) },
])('encodes event body for $label', ({ fields, expected }) => {
    const body = Result.getOrThrow(CloudEvent.make({ ...required, ...fields }).body());
    assert.deepStrictEqual(body, expected);
});

it('refuses a body for non-text data under a text media type', () => {
    const event = CloudEvent.make({ ...required, datacontenttype: 'text/plain', data: Option.some({ not: 'text' }) });
    const failure = event.body().pipe(Result.getFailure, Option.getOrThrow);
    assert.deepStrictEqual([failure.reason._tag, failure.subject], ['Malformed', 'data']);
});

it.each([
    { contentType: undefined, bytes: encoder.encode('{"n":1}'), expected: { n: 1 } },
    { contentType: undefined, bytes: Uint8Array.of(0xff, 0x00), expected: Uint8Array.of(0xff, 0x00) },
    { contentType: 'Application/JSON; charset=UTF-8', bytes: encoder.encode('{"n":1}'), expected: { n: 1 } },
    { contentType: 'application/problem+json', bytes: encoder.encode('{"n":1}'), expected: { n: 1 } },
    { contentType: 'text/plain', bytes: encoder.encode('{"n":1}'), expected: '{"n":1}' },
    { contentType: 'text/plain; charset=ISO-8859-1', bytes: Uint8Array.of(0xe9), expected: 'é' },
    { contentType: 'text/plain', bytes: Uint8Array.of(0xef, 0xbb, 0xbf, 0x61), expected: '\uFEFFa' },
    { contentType: 'application/json', bytes: Uint8Array.of(0xef, 0xbb, 0xbf, 0x31), expected: 1 },
    { contentType: 'application/atom+xml', bytes: encoder.encode('<feed/>'), expected: '<feed/>' },
    { contentType: 'application/vnd.example+protobuf', bytes: encoder.encode('{"n":1}'), expected: encoder.encode('{"n":1}') },
])('reads bytes under media type $contentType as $expected', ({ contentType, bytes, expected }) => {
    assert.deepStrictEqual(Result.getOrThrow(CloudEvent.decodeData(bytes, contentType)), expected);
});

it.each([
    { label: 'invalid JSON', contentType: 'application/json', bytes: encoder.encode('{bad') },
    { label: 'an unknown charset', contentType: 'text/plain; charset=klingon', bytes: encoder.encode('a') },
    { label: 'invalid UTF-8', contentType: 'text/plain', bytes: Uint8Array.of(0xff, 0xfe) },
])('refuses $label under $contentType', ({ contentType, bytes }) => {
    const failure = CloudEvent.decodeData(bytes, contentType).pipe(Result.getFailure, Option.getOrThrow);
    assert.deepStrictEqual([failure.reason._tag, failure.subject], ['Malformed', 'data']);
});

it('measures attribute names, values and data in UTF-8 bytes', () => {
    const event = CloudEvent.make({ id: 'é', source: '/s', type: 't', extensions: { flag: true }, data: Option.some('€') });
    assert.deepStrictEqual(event.wireSize(), Result.succeed(ByteSize.bytes('specversion1.0id..source/stypetflagtrue"..."'.length)));
});

// --- [TELEMETRY]

it('links a received trace to the event that carried it', () => {
    const link = Option.getOrThrow(traced.spanLink());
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
        const [span, outgoingEvent] = yield* traced.withSpan('forward', Effect.all([Effect.currentSpan, CloudEvent.make(required).injectTraceContext()]));
        assert.deepStrictEqual(outgoingEvent.extensions, { traceparent: `00-${parent.traceId}-${span.spanId}-01`, tracestate: 'vendor=value', baggage: 'tenant=acme,tier=gold' });
    }),
);

it.effect.prop(
    'forwards an event under the current trace with the state of that trace alone, however spans nest',
    { nestings: Arbitrary.array(Arbitrary.schema(Nesting), { maxLength: 5 }) },
    Effect.fnUntraced(function* ({ nestings }) {
        const states = ['vendor=zero', 'vendor=one', undefined];
        const tracedEvents = states.map((tracestate, trace) => CloudEvent.make({ ...required, extensions: { traceparent: `00-${`${trace + 1}`.repeat(32)}-${parent.spanId}-01`, ...(tracestate !== undefined && { tracestate }) } }));
        const forwarding = Effect.all([Effect.option(Effect.currentSpan), traced.injectTraceContext()]);
        const [span, { extensions }] = yield* nestings.reduceRight<typeof forwarding>(
            (inner, nesting) => Nesting.match(nesting, { Child: () => Effect.withSpan(inner, 'child'), Root: () => Effect.withSpan(inner, 'root', { root: true }), Received: ({ trace, root }) => tracedEvents[trace]?.withSpan('received', inner, { root }) ?? inner }),
            forwarding,
        );
        const state = nestings.reduce<string | undefined>((previousState, nesting) => Nesting.match(nesting, { Child: () => previousState, Root: () => undefined, Received: ({ trace, root }) => (root ? undefined : states[trace]) }), undefined);
        assert.deepStrictEqual(Struct.omit(extensions, ['baggage']), Option.match(span, { onNone: () => Struct.omit(traced.extensions, ['baggage']), onSome: ({ traceId, spanId }) => ({ traceparent: `00-${traceId}-${spanId}-01`, ...(state !== undefined && { tracestate: state }) }) }));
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
    { label: 'the same link already', links: [Option.getOrThrow(traced.spanLink())] },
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
