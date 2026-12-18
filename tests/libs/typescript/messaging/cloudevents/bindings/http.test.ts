import { assert, it } from '@effect/vitest';
import { assertDefined, assertInstanceOf, assertSome } from '@effect/vitest/utils';
import { HttpBinding } from '@rasm/cloudevents/bindings/http';
import { CloudEventError } from '@rasm/cloudevents/errors';
import { CloudEvent } from '@rasm/cloudevents/event';
import { JsonFormat } from '@rasm/cloudevents/formats/json';
import { Array, ByteSize, DateTime, Effect, Option, Ref, Result, Schema, Stream } from 'effect';
import { HttpClient, HttpClientRequest, HttpClientResponse, HttpRouter, HttpServerRequest, HttpServerResponse } from 'effect/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const attributes = { id: 'evt-17', source: '/orders', type: 'com.example.order' };
const binaryHeaders = { 'ce-id': attributes.id, 'ce-source': attributes.source, 'ce-type': attributes.type, 'ce-specversion': '1.0', 'content-type': 'application/json' };
const data = { quantity: 12, sku: 'SKU-3' };
const target = HttpClientRequest.post('https://example.org/events');
const payload = new TextEncoder().encode('{"quantity":12,"sku":"SKU-3"}');
const Json = Schema.fromJsonString(Schema.Json);
const event = CloudEvent.make({ ...attributes, datacontenttype: 'application/json', data: Option.some(data) });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'decodes a structured envelope whose media type carries parameters',
    Effect.fnUntraced(function* () {
        const wire = yield* Schema.encodeEffect(Json)({ ...attributes, specversion: '1.0', time: '2018-04-05T17:31:00Z', datacontenttype: 'application/json', data });
        const decoded = yield* HttpBinding.decode(HttpServerRequest.fromClientRequest(target.pipe(HttpClientRequest.bodyText(wire, 'application/cloudevents+json; charset=utf-8'))));
        assert.deepStrictEqual(decoded.attributes, { ...attributes, specversion: '1.0', time: DateTime.makeUnsafe('2018-04-05T17:31:00.000Z'), datacontenttype: 'application/json' });
        assertSome(decoded.data, data);
    }),
);

it.effect(
    'carries a batch through a request in order',
    Effect.fnUntraced(function* () {
        const batch = [event, CloudEvent.make({ ...attributes, id: 'evt-18' })];
        const outgoing = yield* Effect.fromResult(HttpBinding.request(target, batch, JsonFormat.batch));
        assert.deepStrictEqual(yield* HttpBinding.decodeAny(HttpServerRequest.fromClientRequest(outgoing)), batch);
    }),
);

it('replaces the response media type with the structured format it encodes', () => {
    const response = Result.getOrThrow(HttpBinding.response(HttpServerResponse.empty({ status: 200 }), event, JsonFormat.event));
    assert.strictEqual(response.headers['content-type'], 'application/cloudevents+json');
});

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
        assert.strictEqual(yield* HttpServerRequest.fromClientRequest(request).text, '{"quantity":12,"sku":"SKU-3"}');
    }),
);

it.effect(
    'rejects an unsupported structured format and reports accepted types',
    Effect.fnUntraced(function* () {
        const request = HttpServerRequest.fromClientRequest(HttpClientRequest.post('https://example.org/events').pipe(HttpClientRequest.bodyText('{}', 'application/cloudevents+cbor')));
        const error = yield* Effect.flip(HttpBinding.decode(request));
        assert.deepStrictEqual(error.reason, { _tag: 'UnsupportedMediaType', received: Option.some('application/cloudevents+cbor'), expected: ['application/cloudevents+json', 'application/cloudevents+protobuf'] });
    }),
);

it.effect(
    'accepts a body of exactly the limit',
    Effect.fnUntraced(function* () {
        const request = target.pipe(HttpClientRequest.setHeaders({ ...binaryHeaders, 'content-length': '29' }), HttpClientRequest.bodyUint8Array(payload, 'application/json'));
        const decoded = yield* HttpBinding.decode(HttpServerRequest.fromClientRequest(request), { maxBodySize: ByteSize.bytes(29) });
        assertSome(decoded.data, data);
    }),
);

it.effect(
    'refuses a body of undeclared length one byte over the limit',
    Effect.fnUntraced(function* () {
        const request = target.pipe(HttpClientRequest.setHeaders(binaryHeaders), HttpClientRequest.bodyStream(Stream.make(payload), { contentType: 'application/json' }));
        const error = yield* Effect.flip(HttpBinding.decode(HttpServerRequest.fromClientRequest(request), { maxBodySize: ByteSize.bytes(28) }));
        assert.deepStrictEqual(error.reason, { _tag: 'PayloadTooLarge', size: Option.none(), limit: ByteSize.bytes(28) });
    }),
);

it.effect(
    'refuses a declared Content-Length over the limit without reading the body',
    Effect.fnUntraced(function* () {
        const unread = target.pipe(HttpClientRequest.setHeaders({ ...binaryHeaders, 'content-length': '29' }), HttpClientRequest.bodyStream(Stream.die('body was read'), { contentType: 'application/json', contentLength: 29 }));
        const error = yield* Effect.flip(HttpBinding.decode(HttpServerRequest.fromClientRequest(unread), { maxBodySize: ByteSize.bytes(28) }));
        assert.deepStrictEqual(error.reason, { _tag: 'PayloadTooLarge', size: Option.some(ByteSize.bytes(29)), limit: ByteSize.bytes(28) });
    }),
);

it.effect(
    'reads events from SSE chunks split inside a field and skips comments',
    Effect.fnUntraced(function* () {
        const wire = yield* Schema.encodeEffect(Json)({ ...attributes, specversion: '1.0', datacontenttype: 'application/json', data });
        const decoded = yield* HttpBinding.sse.decode(Stream.make(': keepalive\n\nid: evt-17\nevent: com.example.order\nda', `ta: ${wire}\n`, '\n')).pipe(Stream.runCollect);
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
        assert.deepStrictEqual(yield* Schema.decodeEffect(Json)(line.replace(/^data: /v, '')), { ...attributes, specversion: '1.0', datacontenttype: 'application/json', data });
    }),
);

it.effect(
    'dispatches single and batched CloudEvents through HttpBinding.route and returns handler responses or 204',
    Effect.fnUntraced(function* () {
        const seen = yield* Ref.make<readonly string[]>([]);
        const routes = HttpRouter.addAll([HttpBinding.route('/accepted', (incoming) => Ref.update(seen, Array.append(incoming.id)).pipe(Effect.as(HttpServerResponse.empty({ status: 202 })))), HttpBinding.route('/void', (incoming) => Ref.update(seen, Array.append(incoming.id)))]);
        const served = yield* Effect.acquireRelease(
            Effect.sync(() => HttpRouter.toWebHandler(routes, { disableLogger: true })),
            ({ dispose }) => Effect.promise(dispose),
        );
        const batchWire = yield* Schema.encodeEffect(Json)([
            { ...attributes, specversion: '1.0', id: 'evt-1' },
            { ...attributes, specversion: '1.0', id: 'evt-2' },
        ]);
        const batchResponse = yield* Effect.promise(() => served.handler(new Request('https://example.org/accepted', { method: 'POST', headers: { 'content-type': 'application/cloudevents-batch+json' }, body: batchWire })));
        assert.strictEqual(batchResponse.status, 202);
        const binaryResponse = yield* Effect.promise(() => served.handler(new Request('https://example.org/void', { method: 'POST', headers: binaryHeaders, body: '{"quantity":12,"sku":"SKU-3"}' })));
        assert.strictEqual(binaryResponse.status, 204);
        assert.deepStrictEqual(yield* Ref.get(seen), ['evt-1', 'evt-2', 'evt-17']);
    }),
);

it.effect.each([
    { contentType: 'application/cloudevents+json', body: '{}', maxBodySize: undefined, status: 400, title: 'Bad Request' },
    { contentType: 'application/cloudevents+cbor', body: '{}', maxBodySize: undefined, status: 415, title: 'Unsupported Media Type' },
    { contentType: 'application/cloudevents+json', body: '{"specversion":"1.0","id":"i","source":"/","type":"t"}', maxBodySize: ByteSize.bytes(4), status: 413, title: 'Content Too Large' },
])(
    'responds with RFC 9457 problem details for refused event content ($status)',
    Effect.fnUntraced(function* ({ contentType, body, maxBodySize, status, title }) {
        const routes = HttpRouter.addAll([HttpBinding.route('/events', () => Effect.die('refused content reached handler'), maxBodySize === undefined ? undefined : { maxBodySize })]);
        const served = yield* Effect.acquireRelease(
            Effect.sync(() => HttpRouter.toWebHandler(routes, { disableLogger: true })),
            ({ dispose }) => Effect.promise(dispose),
        );
        const response = yield* Effect.promise(() => served.handler(new Request('https://example.org/events', { method: 'POST', headers: { 'content-type': contentType }, body })));
        assert.strictEqual(response.status, status);
        assert.strictEqual(response.headers.get('content-type'), 'application/problem+json');
        assert.deepInclude(yield* Effect.promise(() => response.json()), { type: 'about:blank', status, title });
    }),
);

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
