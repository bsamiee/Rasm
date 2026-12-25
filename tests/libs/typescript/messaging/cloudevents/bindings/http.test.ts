import { assert, it } from '@effect/vitest';
import { assertDefined, assertInstanceOf, assertSome } from '@effect/vitest/utils';
import { HttpBinding } from '@rasm/cloudevents/bindings/http';
import { CloudEventError } from '@rasm/cloudevents/errors';
import { CloudEvent } from '@rasm/cloudevents/event';
import { JsonFormat } from '@rasm/cloudevents/formats/json';
import { Array, ByteSize, DateTime, Effect, Option, Ref, Schema, Stream } from 'effect';
import { HttpClient, HttpClientRequest, HttpClientResponse, HttpRouter, type HttpServerError, HttpServerRequest, HttpServerResponse } from 'effect/http';

// --- [TYPES] ---------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Json);

// --- [FIXTURES] ------------------------------------------------------------------------

const attributes = { id: 'evt-17', source: '/orders', type: 'com.example.order' };
const binaryHeaders = { 'ce-id': attributes.id, 'ce-source': attributes.source, 'ce-type': attributes.type, 'ce-specversion': '1.0', 'content-type': 'application/json' };
const data = { quantity: 12, sku: 'Piñón-😀' };
const target = HttpClientRequest.post('https://example.org/events');
const body = '{"quantity":12,"sku":"Piñón-😀"}';
const payload = new TextEncoder().encode(body);
const limit = ByteSize.bytes(payload.byteLength - 1);
const envelope = { ...attributes, specversion: '1.0', datacontenttype: 'application/json', data };
const event = CloudEvent.make({ ...attributes, datacontenttype: 'application/json', data: Option.some(data) });

const serve = (...routes: readonly HttpRouter.Route<CloudEventError | HttpServerError.HttpServerError>[]) =>
    Effect.acquireRelease(
        Effect.sync(() => HttpRouter.toWebHandler(HttpRouter.addAll(routes), { disableLogger: true })),
        ({ dispose }) => Effect.promise(dispose),
    );

// --- [TESTS] ---------------------------------------------------------------------------

// --- [MESSAGES]

it.effect(
    'decodes a structured envelope whose media type carries parameters',
    Effect.fnUntraced(function* () {
        const wire = yield* Schema.encodeEffect(Json)({ ...envelope, time: '2018-04-05T17:31:00+02:00' });
        const decoded = yield* HttpBinding.decode(HttpServerRequest.fromWeb(new Request(target.url, { method: 'POST', body: wire, headers: { ...binaryHeaders, 'ce-id': 'wrong-binary-id', 'content-type': 'Application/CloudEvents+JSON; charset=utf-8' } })));
        assert.deepStrictEqual(decoded.attributes, { ...attributes, specversion: '1.0', time: DateTime.makeUnsafe('2018-04-05T15:31:00.000Z'), datacontenttype: 'application/json' });
        assertSome(decoded.data, data);
    }),
);

it.effect(
    'sends a structured batch with ordered envelopes and no binary event headers',
    Effect.fnUntraced(function* () {
        const next = { id: 'evt-18', source: '/stock', type: 'com.example.stock' };
        const outgoing = yield* Effect.fromResult(HttpBinding.request(target, [event, CloudEvent.make({ ...next, data: Option.some(null) })], JsonFormat.batch));
        const request = HttpServerRequest.fromClientRequest(outgoing);
        assert.deepStrictEqual([request.headers['content-type'], request.headers['ce-id'], yield* request.json], ['application/cloudevents-batch+json', undefined, [envelope, { specversion: '1.0', ...next, data: null }]]);
    }),
);

it.effect(
    'replaces a response body and media type while preserving the status and other headers',
    Effect.fnUntraced(function* () {
        const base = HttpServerResponse.text('old data', { status: 201, headers: { location: '/orders/17' } });
        const response = HttpServerResponse.toWeb(yield* Effect.fromResult(HttpBinding.response(base, event, JsonFormat.event)));
        assert.deepStrictEqual([response.status, response.headers.get('location'), response.headers.get('content-type'), yield* Effect.promise(() => response.json())], [201, '/orders/17', 'application/cloudevents+json', envelope]);
    }),
);

it.effect(
    'sends an event without a format as binary content with its attributes in headers',
    Effect.fnUntraced(function* () {
        const sent = yield* Ref.make<readonly HttpClientRequest.HttpClientRequest[]>([]);
        const peer = HttpClient.make((request) => Ref.update(sent, Array.append(request)).pipe(Effect.as(HttpClientResponse.fromWeb(request, new Response(null, { status: 202 })))));
        const reply = yield* HttpBinding.send(target, event).pipe(Effect.provideService(HttpClient.HttpClient, peer));
        assert.strictEqual(reply.status, 202);
        const [request] = yield* Ref.get(sent);
        assertDefined(request);
        assert.deepInclude(request.headers, binaryHeaders);
        assert.strictEqual(yield* HttpServerRequest.fromClientRequest(request).text, body);
    }),
);

it.effect(
    'rejects an unsupported structured format and reports accepted types',
    Effect.fnUntraced(function* () {
        const request = HttpServerRequest.fromClientRequest(target.pipe(HttpClientRequest.bodyText('{}', 'application/cloudevents+cbor')));
        const error = yield* Effect.flip(HttpBinding.decode(request));
        assert.deepStrictEqual(error.reason, { _tag: 'UnsupportedMediaType', received: Option.some('application/cloudevents+cbor'), expected: ['application/cloudevents+json', 'application/cloudevents+protobuf'] });
    }),
);

// --- [LIMITS]

it.effect(
    'accepts a body of exactly the limit',
    Effect.fnUntraced(function* () {
        const request = target.pipe(HttpClientRequest.setHeaders(binaryHeaders), HttpClientRequest.bodyUint8Array(payload, 'application/json'));
        const decoded = yield* HttpBinding.decode(HttpServerRequest.fromClientRequest(request), { maxBodySize: ByteSize.bytes(payload.byteLength) });
        assertSome(decoded.data, data);
    }),
);

it.effect(
    'refuses a body of undeclared length one byte over the limit',
    Effect.fnUntraced(function* () {
        const request = target.pipe(HttpClientRequest.setHeaders(binaryHeaders), HttpClientRequest.bodyStream(Stream.make(payload.subarray(0, -1), payload.subarray(-1)), { contentType: 'application/json' }));
        const error = yield* Effect.flip(HttpBinding.decode(HttpServerRequest.fromClientRequest(request), { maxBodySize: limit }));
        assert.deepStrictEqual(error.reason, { _tag: 'PayloadTooLarge', size: Option.none(), limit });
    }),
);

it.effect(
    'refuses a declared Content-Length over the limit without reading the body',
    Effect.fnUntraced(function* () {
        const unread = target.pipe(HttpClientRequest.setHeaders(binaryHeaders), HttpClientRequest.bodyStream(Stream.die('body was read'), { contentType: 'application/json', contentLength: payload.byteLength }));
        const error = yield* Effect.flip(HttpBinding.decode(HttpServerRequest.fromClientRequest(unread), { maxBodySize: limit }));
        assert.deepStrictEqual(error.reason, { _tag: 'PayloadTooLarge', size: Option.some(ByteSize.bytes(payload.byteLength)), limit });
    }),
);

// --- [SERVER_SENT_EVENTS]

it.effect(
    'reads events from SSE chunks split inside a field and skips comments',
    Effect.fnUntraced(function* () {
        const wire = yield* Schema.encodeEffect(Json)(envelope);
        const decoded = yield* HttpBinding.sse.decode(Stream.make(': keepalive\n\nid: unrelated\nevent: message\nda', `ta: ${wire}\n`, '\n')).pipe(Stream.runCollect);
        assert.deepStrictEqual(decoded, [event]);
    }),
);

it.effect(
    'fails an SSE stream whose data is not a CloudEvent envelope',
    Effect.fnUntraced(function* () {
        const error = yield* HttpBinding.sse.decode(Stream.make('event: com.example.order\ndata: {bad\n\n')).pipe(Stream.runCollect, Effect.flip);
        assertInstanceOf(error, CloudEventError);
        assert.deepStrictEqual([error.reason, error.subject], [{ _tag: 'Malformed' }, 'application/cloudevents+json']);
    }),
);

it.effect(
    'responds with one SSE message per event that caches may not store or transform',
    Effect.fnUntraced(function* () {
        const response = HttpServerResponse.toWeb(HttpBinding.sse.response(Stream.make(event)));
        assert.strictEqual(response.headers.get('content-type'), 'text/event-stream; charset=utf-8');
        assert.strictEqual(response.headers.get('cache-control'), 'no-cache, no-transform');
        const [id, type, line, ...end] = (yield* Effect.promise(() => response.text())).split('\n');
        assertDefined(line);
        assert.deepStrictEqual([id, type, ...end], ['id: evt-17', 'event: com.example.order', '', '']);
        assert.match(line, /^data: /v);
        assert.deepStrictEqual(yield* Schema.decodeEffect(Json)(line.slice('data: '.length)), envelope);
    }),
);

// --- [ROUTES]

it.effect(
    'dispatches single and batched CloudEvents through HttpBinding.route and returns handler responses or 204',
    Effect.fnUntraced(function* () {
        const seen = yield* Ref.make<readonly string[]>([]);
        const { handler } = yield* serve(
            HttpBinding.route('/accepted', (incoming) => Ref.update(seen, Array.append(incoming.id)).pipe(Effect.as(HttpServerResponse.empty({ status: 202 })))),
            HttpBinding.route('/void', (incoming) => Ref.update(seen, Array.append(incoming.id))),
        );
        const batchWire = yield* Schema.encodeEffect(Json)([
            { ...attributes, specversion: '1.0', id: 'evt-1' },
            { ...attributes, specversion: '1.0', id: 'evt-2' },
        ]);
        const batchResponse = yield* Effect.promise(() => handler(new Request('https://example.org/accepted', { method: 'POST', headers: { 'content-type': 'application/cloudevents-batch+json' }, body: batchWire })));
        const binaryResponse = yield* Effect.promise(() => handler(new Request('https://example.org/void', { method: 'POST', headers: binaryHeaders, body })));
        assert.deepStrictEqual([batchResponse.status, binaryResponse.status, yield* Ref.get(seen)], [202, 204, ['evt-1', 'evt-2', 'evt-17']]);
    }),
);

it.effect.each([
    { contentType: 'application/cloudevents+json', body: '{}', maxBodySize: undefined, status: 400, title: 'Bad Request' },
    { contentType: 'application/cloudevents+cbor', body: '{}', maxBodySize: undefined, status: 415, title: 'Unsupported Media Type' },
    { contentType: 'application/cloudevents+json', body: '{"specversion":"1.0","id":"i","source":"/","type":"t"}', maxBodySize: ByteSize.bytes(4), status: 413, title: 'Content Too Large' },
])(
    'responds with RFC 9457 problem details for refused event content ($status)',
    Effect.fnUntraced(function* ({ contentType, body: refusedBody, maxBodySize, status, title }) {
        const { handler } = yield* serve(HttpBinding.route('/events', () => Effect.die('refused content reached handler'), { maxBodySize }));
        const response = yield* Effect.promise(() => handler(new Request(target.url, { method: 'POST', headers: { 'content-type': contentType }, body: refusedBody })));
        assert.strictEqual(response.status, status);
        assert.strictEqual(response.headers.get('content-type'), 'application/problem+json');
        assert.deepInclude(yield* Effect.promise(() => response.json()), { type: 'about:blank', status, title });
    }),
);

// --- [PREFLIGHT]

it.each([
    { input: '  Events.Example.COM.  ', origin: Option.some('events.example.com') },
    { input: '.', origin: Option.none() },
])('decodes webhook origin $input as $origin', ({ input, origin }) => {
    assert.deepStrictEqual(Schema.decodeOption(HttpBinding.Origin)(input), origin);
});

it.each([
    { requested: '60', rate: { 'webhook-request-rate': 60 } },
    { requested: 'not-a-rate', rate: {} },
    { requested: '0', rate: {} },
])('reads requested webhook rate $requested as $rate', ({ requested, rate }) => {
    assert.deepStrictEqual(Schema.decodeSync(HttpBinding.ValidationRequest)({ 'webhook-request-origin': 'events.example.com', 'webhook-request-rate': requested }), { 'webhook-request-origin': 'events.example.com', ...rate });
});
