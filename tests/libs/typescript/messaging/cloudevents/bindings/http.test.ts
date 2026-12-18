import { assert, it } from '@effect/vitest';
import { HttpBinding } from '@rasm/cloudevents/bindings/http';
import { CloudEvent } from '@rasm/cloudevents/event';
import { JsonFormat } from '@rasm/cloudevents/formats/json';
import { ByteSize, Effect, Option, Result, Schema, Stream } from 'effect';
import { HttpClientRequest, HttpRouter, HttpServerRequest, HttpServerResponse } from 'effect/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const attributes = { id: 'evt-17', source: '/orders', type: 'com.example.order' };
const binaryHeaders = { 'ce-id': attributes.id, 'ce-source': attributes.source, 'ce-type': attributes.type, 'ce-specversion': '1.0', 'content-type': 'application/json' };
const data = { quantity: 12, sku: 'SKU-3' };
const encoder = new TextEncoder();
const Json = Schema.fromJsonString(Schema.Json);
const event = CloudEvent.make({ ...attributes, datacontenttype: 'application/json', data: Option.some(data) });

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'decodes both HTTP structured and batched envelopes with media-type parameters',
    Effect.fnUntraced(function* () {
        const wire = yield* Schema.encodeEffect(Json)({ ...attributes, specversion: '1.0', time: '2018-04-05T17:31:00Z', datacontenttype: 'application/json', data });
        const structured = HttpServerRequest.fromClientRequest(HttpClientRequest.post('https://example.org/events').pipe(HttpClientRequest.bodyText(wire, 'application/cloudevents+json; charset=utf-8')));
        const first = yield* HttpBinding.decode(structured);
        assert.deepStrictEqual(first.data, Option.some(data));
        const outgoing = Result.getOrThrow(HttpBinding.request(HttpClientRequest.post('https://example.org/events'), [event, CloudEvent.make({ ...attributes, id: 'evt-18' })], JsonFormat.batch));
        const batch = yield* HttpBinding.decodeAny(HttpServerRequest.fromClientRequest(outgoing));
        assert.deepStrictEqual(
            batch.map(({ id, data: payload }) => ({ id, payload })),
            [
                { id: 'evt-17', payload: Option.some(data) },
                { id: 'evt-18', payload: Option.none() },
            ],
        );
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
    'accepts the exact byte limit and rejects an oversized stream with no known length',
    Effect.fnUntraced(function* () {
        const request = Result.getOrThrow(HttpBinding.request(HttpClientRequest.post('https://example.org/events'), event));
        const payload = encoder.encode('{"quantity":12,"sku":"SKU-3"}');
        const size = payload.byteLength;
        const accepted = yield* HttpBinding.decode(HttpServerRequest.fromClientRequest(request), { maxBodySize: ByteSize.bytes(size) });
        assert.deepStrictEqual(accepted.data, Option.some(data));
        const streaming = HttpClientRequest.post('https://example.org/events').pipe(HttpClientRequest.setHeaders(binaryHeaders), HttpClientRequest.bodyStream(Stream.make(payload), { contentType: 'application/json' }));
        assert.strictEqual(streaming.headers['content-length'], undefined);
        const error = yield* Effect.flip(HttpBinding.decode(HttpServerRequest.fromClientRequest(streaming), { maxBodySize: ByteSize.bytes(size - 1) }));
        assert.deepStrictEqual(error.reason, { _tag: 'PayloadTooLarge', size: Option.none(), limit: ByteSize.bytes(size - 1) });
    }),
);

it.effect(
    'decodes fragmented SSE events and emits event id and type as SSE fields',
    Effect.fnUntraced(function* () {
        const wire = yield* Schema.encodeEffect(Json)({ ...attributes, specversion: '1.0', datacontenttype: 'application/json', data });
        const decoded = yield* HttpBinding.sse.decode(Stream.make('id: evt-17\nevent: com.example.order\nda', `ta: ${wire}\n`, '\n')).pipe(Stream.runCollect);
        assert.deepStrictEqual(
            decoded.map(({ id, data: payload }) => ({ id, payload })),
            [{ id: 'evt-17', payload: Option.some(data) }],
        );
        const encoded = yield* HttpBinding.sse.encode(Stream.make(event)).pipe(Stream.runCollect);
        const text = encoded.join('');
        assert.include(text, 'id: evt-17\n');
        assert.include(text, 'event: com.example.order\n');
        assert.match(text, /\n\n$/v);
    }),
);

it.effect.each([
    { contentType: 'application/cloudevents+json', body: '{}', status: 400, title: 'Bad Request' },
    { contentType: 'application/cloudevents+cbor', body: '{}', status: 415, title: 'Unsupported Media Type' },
])(
    'responds with RFC 9457 problem details for refused event content ($status)',
    Effect.fnUntraced(function* ({ contentType, body, status, title }) {
        const routes = HttpRouter.addAll([HttpBinding.route('/events', () => Effect.succeed(HttpServerResponse.empty({ status: 202 })))]);
        const { handler, dispose } = HttpRouter.toWebHandler(routes, { disableLogger: true });
        const response = yield* Effect.promise(() => handler(new Request('https://example.org/events', { method: 'POST', headers: { 'content-type': contentType }, body }))).pipe(Effect.ensuring(Effect.promise(dispose)));
        assert.strictEqual(response.status, status);
        assert.strictEqual(response.headers.get('content-type'), 'application/problem+json');
        assert.deepInclude(yield* Effect.promise(() => response.json()), { type: 'about:blank', status, title });
    }),
);
