import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { assert, it } from '@effect/vitest';
import { HttpBinding } from '@rasm/cloudevents/bindings/http';
import type { CloudEventError } from '@rasm/cloudevents/errors';
import { CloudEvent } from '@rasm/cloudevents/event';
import { JsonFormat } from '@rasm/cloudevents/formats/json';
import { ProtobufFormat } from '@rasm/cloudevents/formats/protobuf';
import { Array, ByteSize, DateTime, Effect, Layer, Option, Ref, Result, Schema, Stream, Struct } from 'effect';
import { HttpBody, HttpClient, HttpClientRequest, HttpRouter, type HttpServerError, HttpServerRequest, HttpServerResponse } from 'effect/http';

// --- [TYPES] ---------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Json);

// --- [FIXTURES] ------------------------------------------------------------------------

const attributes = { id: 'evt-17', source: '/orders', type: 'com.example.order' };
const binaryHeaders = { 'ce-id': attributes.id, 'ce-source': attributes.source, 'ce-type': attributes.type, 'ce-specversion': '1.0', 'content-type': 'application/json' };
const data = { quantity: 12, sku: 'Piñón-😀' };
const target = HttpClientRequest.post('https://example.org/events');
const payload = new TextEncoder().encode('{"quantity":12,"sku":"Piñón-😀"}');
const envelope = { ...attributes, specversion: '1.0', datacontenttype: 'application/json', data };
const binding = new HttpBinding({ formats: [JsonFormat, ProtobufFormat] });
const event = CloudEvent.make({ ...attributes, datacontenttype: 'application/json', data: Option.some(data) });
const signal = CloudEvent.make({ id: 'evt-18', source: '/stock', type: 'com.example.stock' });

const serve = (...routes: readonly HttpRouter.Route<CloudEventError | HttpServerError.HttpServerError>[]) => HttpRouter.serve(HttpRouter.addAll(routes), { disableLogger: true, disableListenLog: true }).pipe(Layer.build);

// --- [TESTS] ---------------------------------------------------------------------------

it('writes an event without a format as content under its attribute headers', () => {
    const request = Result.getOrThrow(binding.request(target, event));
    assert.deepInclude(request.headers, binaryHeaders);
    assert.deepStrictEqual(request.body, HttpBody.uint8Array(payload, 'application/json'));
});

it.effect(
    'writes a batch as ordered envelopes under no event header',
    Effect.fnUntraced(function* () {
        const request = HttpServerRequest.fromClientRequest(yield* Effect.fromResult(binding.request(target, [event, signal])));
        assert.deepStrictEqual([request.headers['content-type'], request.headers['ce-id'], yield* request.json], ['application/cloudevents-batch+json', undefined, [envelope, { specversion: '1.0', ...Struct.pick(signal, ['id', 'source', 'type']) }]]);
    }),
);

it.effect(
    'reads the envelope of a structured message whose media type carries parameters over its event headers',
    Effect.fnUntraced(function* () {
        const wire = yield* Schema.encodeEffect(Json)({ ...envelope, time: '2018-04-05T17:31:00+02:00' });
        const decoded = yield* binding.decode(HttpServerRequest.fromWeb(new Request(target.url, { method: 'POST', body: wire, headers: { ...binaryHeaders, 'ce-id': 'wrong-binary-id', 'content-type': 'Application/CloudEvents+JSON; charset=utf-8' } })));
        assert.deepStrictEqual(decoded, [Result.getOrThrow(event.with({ time: DateTime.makeUnsafe('2018-04-05T15:31:00.000Z') }))]);
    }),
);

// --- [SERVER]

it.effect.each([
    { label: 'one event in headers', content: event, format: undefined },
    { label: 'one event without data', content: signal, format: undefined },
    { label: 'one Protobuf envelope', content: event, format: ProtobufFormat },
    { label: 'a JSON batch', content: [event, signal], format: undefined },
    { label: 'a Protobuf batch', content: [signal, event], format: ProtobufFormat },
])(
    'delivers $label to a route and reads it back from a response',
    Effect.fnUntraced(function* ({ content, format }) {
        const seen = yield* Ref.make<readonly CloudEvent[]>([]);
        yield* serve(
            binding.route('/events', (incoming) => Ref.update(seen, Array.append(incoming))),
            HttpRouter.route('GET', '/events', Effect.fromResult(binding.response(content, format))),
        );
        const accepted = yield* binding.send(HttpClientRequest.post('/events'), content, format);
        const answered = yield* Effect.flatMap(HttpClient.get('/events'), (response) => binding.decode(response));
        assert.deepStrictEqual([accepted.status, yield* Ref.get(seen), answered], [204, Array.ensure(content), Array.ensure(content)]);
    }, Effect.provide(layerTest)),
);

it.effect(
    'answers a batch with the first response its handler gives',
    Effect.fnUntraced(function* () {
        yield* serve(binding.route('/events', ({ id }) => (id === signal.id ? Effect.succeed(HttpServerResponse.empty({ status: 202 })) : Effect.void)));
        assert.strictEqual((yield* binding.send(HttpClientRequest.post('/events'), [event, signal])).status, 202);
    }, Effect.provide(layerTest)),
);

it.effect.each([
    { contentType: 'application/cloudevents+json', body: '{}', maxBodySize: undefined, status: 400, title: 'Bad Request' },
    { contentType: 'application/cloudevents+cbor', body: '{}', maxBodySize: undefined, status: 415, title: 'Unsupported Media Type' },
    { contentType: 'application/json', body: '{}', maxBodySize: undefined, status: 415, title: 'Unsupported Media Type' },
    { contentType: 'application/cloudevents+json', body: '{"specversion":"1.0","id":"i","source":"/","type":"t"}', maxBodySize: ByteSize.bytes(4), status: 413, title: 'Content Too Large' },
])(
    'answers $contentType content it refuses with $status before any handler runs',
    Effect.fnUntraced(function* ({ contentType, body, maxBodySize, status, title }) {
        yield* serve(new HttpBinding({ maxBodySize }).route('/events', () => Effect.die('refused content reached handler')));
        const response = yield* HttpClient.execute(HttpClientRequest.post('/events').pipe(HttpClientRequest.bodyText(body, contentType)));
        assert.deepStrictEqual([response.status, response.headers['content-type']], [status, 'application/problem+json']);
        assert.deepInclude(yield* response.json, { type: 'about:blank', status, title });
    }, Effect.provide(layerTest)),
);

// --- [LIMITS]

const limit = ByteSize.bytes(payload.byteLength - 1);

it.effect.each([
    { label: 'of undeclared length one byte over', stream: Stream.make(payload.subarray(0, -1), payload.subarray(-1)), contentLength: undefined, size: Option.none() },
    { label: 'declared over, without reading it,', stream: Stream.die('body was read'), contentLength: payload.byteLength, size: Option.some(ByteSize.bytes(payload.byteLength)) },
])(
    'refuses a body $label the limit',
    Effect.fnUntraced(function* ({ stream, contentLength, size }) {
        const request = target.pipe(HttpClientRequest.setHeaders(binaryHeaders), HttpClientRequest.bodyStream(stream, { contentType: 'application/json', contentLength }));
        const error = yield* Effect.flip(new HttpBinding({ maxBodySize: limit }).decode(HttpServerRequest.fromClientRequest(request)));
        assert.deepStrictEqual(error.reason, { _tag: 'PayloadTooLarge', size, limit });
    }),
);

it.effect(
    'holds a response to the limit and accepts a body of exactly that size',
    Effect.fnUntraced(function* () {
        yield* serve(HttpRouter.route('GET', '/events', Effect.succeed(HttpServerResponse.stream(Stream.make(payload), { headers: binaryHeaders }))));
        const read = (size: number) => Effect.flatMap(HttpClient.get('/events'), (response) => new HttpBinding({ maxBodySize: ByteSize.bytes(size) }).decode(response));
        assert.deepStrictEqual(yield* read(payload.byteLength), [event]);
        const error = yield* Effect.flip(read(payload.byteLength - 1));
        assert.strictEqual(error.reason._tag, 'PayloadTooLarge');
    }, Effect.provide(layerTest)),
);
