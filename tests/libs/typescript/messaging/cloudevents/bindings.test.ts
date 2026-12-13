import { assert, it } from '@effect/vitest';
import { HttpBinding } from '@rasm/cloudevents/bindings/http';
import { ProtocolBinding } from '@rasm/cloudevents/bindings/protocol';
import { WebSocketBinding } from '@rasm/cloudevents/bindings/websocket';
import { CloudEvent } from '@rasm/cloudevents/event';
import { JsonFormat } from '@rasm/cloudevents/formats/json';
import { ProtobufFormat } from '@rasm/cloudevents/formats/protobuf';
import cloudevents, { HTTP } from 'cloudevents';
import { Array, ByteSize, Effect, Option, Ref, Result, Schema, Stream } from 'effect';
import { HttpClientRequest, HttpRouter, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { Socket } from 'effect/socket';

// --- [CONSTANTS] -----------------------------------------------------------------------

const attributes = { id: 'evt-17', source: '/orders', type: 'com.example.order' };
const binaryHeaders = { 'ce-id': attributes.id, 'ce-source': attributes.source, 'ce-type': attributes.type, 'ce-specversion': '1.0', 'content-type': 'application/json' };
const data = { quantity: 12, sku: 'SKU-3' };
const encoder = new TextEncoder();
const decoder = new TextDecoder();
const event = CloudEvent.make({ ...attributes, datacontenttype: 'application/json', data: Option.some(data) });

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { binding: ProtocolBinding.http, headers: binaryHeaders },
    { binding: ProtocolBinding.kafka, headers: { ce_id: attributes.id, ce_source: attributes.source, ce_type: attributes.type, ce_specversion: '1.0', 'content-type': 'application/json' } },
    { binding: ProtocolBinding.nats, headers: { 'ce-id': attributes.id, 'ce-source': attributes.source, 'ce-type': attributes.type, 'ce-specversion': '1.0', 'ce-datacontenttype': 'application/json' } },
    { binding: ProtocolBinding.mqtt5, headers: { ...attributes, specversion: '1.0', 'content-type': 'application/json' } },
    { binding: ProtocolBinding.amqp, headers: { cloudEvents_id: attributes.id, cloudEvents_source: attributes.source, cloudEvents_type: attributes.type, cloudEvents_specversion: '1.0', 'content-type': 'application/json' } },
])('maps binary event attributes to the binding header namespace $headers', ({ binding, headers }) => {
    const encoded = Result.getOrThrow(binding.encode(event));
    assert.deepStrictEqual(encoded.headers, headers);
    assert.strictEqual(decoder.decode(Option.getOrThrow(encoded.body)), '{"quantity":12,"sku":"SKU-3"}');
    assert.strictEqual(binding.mode(headers), 'Binary');
    const incoming = Result.getOrThrow(binding.decode(headers, encoder.encode('{"quantity":12,"sku":"SKU-3"}')));
    assert.deepStrictEqual(incoming.attributes, { ...attributes, specversion: '1.0', datacontenttype: 'application/json' });
    assert.deepStrictEqual(incoming.data, Option.some(data));
});

it('interoperates in HTTP binary mode with the independent CNCF SDK', () => {
    const reference = new cloudevents.CloudEvent({ ...attributes, time: '2018-04-05T17:31:00Z', datacontenttype: 'application/json', data });
    const { headers, body } = HTTP.binary(reference);
    const incoming = Result.getOrThrow(ProtocolBinding.http.decode(headers, encoder.encode(Schema.decodeUnknownSync(Schema.String)(body))));
    assert.deepStrictEqual(incoming.data, Option.some(data));
    assert.strictEqual(incoming.id, attributes.id);
    const outgoing = Result.getOrThrow(ProtocolBinding.http.encode(incoming));
    const decoded = HTTP.toEvent({ headers: outgoing.headers, body: decoder.decode(Option.getOrThrow(outgoing.body)) });
    assert.deepInclude(decoded, { ...attributes, specversion: '1.0', datacontenttype: 'application/json', data });
});

it('uses native AMQP attribute values and accepts the alternate colon prefix', () => {
    const enriched = CloudEvent.make({ ...attributes, extensions: { attempt: 3, enabled: false } });
    const { headers } = Result.getOrThrow(ProtocolBinding.amqp.encodeNative(enriched));
    assert.deepStrictEqual(headers, { cloudEvents_id: attributes.id, cloudEvents_source: attributes.source, cloudEvents_type: attributes.type, cloudEvents_specversion: '1.0', cloudEvents_attempt: 3, cloudEvents_enabled: false });
    const decoded = Result.getOrThrow(ProtocolBinding.amqp.decode({ 'cloudEvents:id': attributes.id, 'cloudEvents:source': attributes.source, 'cloudEvents:type': attributes.type, 'cloudEvents:specversion': '1.0', 'cloudEvents:attempt': 3, 'cloudEvents:enabled': false }));
    assert.deepStrictEqual(decoded.extensions, { attempt: 3, enabled: false });
});

it('percent-encodes the HTTP spec Unicode vector and decodes quoted headers case-insensitively', () => {
    const enriched = CloudEvent.make({ ...attributes, subject: 'Euro € 😀', extensions: { note: '50% "off"' } });
    const { headers } = Result.getOrThrow(ProtocolBinding.http.encode(enriched));
    assert.strictEqual(headers['ce-subject'], 'Euro%20%E2%82%AC%20%F0%9F%98%80');
    assert.strictEqual(headers['ce-note'], '50%25%20%22off%22');
    const decoded = Result.getOrThrow(ProtocolBinding.http.decode({ ...binaryHeaders, 'CE-SUBJECT': '\t "Euro%20%e2%82%ac%20%f0%9f%98%80" \t', 'ce-note': String.raw`"50%25 \"off\""` }));
    assert.strictEqual(decoded.subject, 'Euro € 😀');
    assert.deepStrictEqual(decoded.extensions, { note: '50% "off"' });
});

it.each([
    { header: 'ce-subject', value: '%ZZ', subject: 'subject' },
    { header: 'ce-subject', value: '"unclosed', subject: 'subject' },
    { header: 'ce-subject', value: ' \t"unclosed', subject: 'subject' },
    { header: 'ce-datacontenttype', value: 'application/json', subject: 'ce-datacontenttype' },
])('rejects malformed HTTP attribute $header $value with its field name', ({ header, value, subject }) => {
    const error = ProtocolBinding.http.decode({ ...binaryHeaders, [header]: value }).pipe(Result.getFailure, Option.getOrThrow);
    assert.strictEqual(error.reason._tag, 'Malformed');
    assert.strictEqual(error.subject, subject);
});

it.each([
    { headers: { 'Content-Type': 'application/cloudevents+json; charset=utf-8', ...attributes }, mode: 'Structured' },
    { headers: { ...binaryHeaders, 'content-type': 'application/cloudevents-batch+protobuf' }, mode: 'Batched' },
    { headers: binaryHeaders, mode: 'Binary' },
    { headers: { 'content-type': 'application/json' }, mode: 'Unknown' },
])('identifies HTTP mode $mode from metadata', ({ headers, mode }) => {
    assert.strictEqual(ProtocolBinding.http.mode(headers), mode);
});

it.effect(
    'decodes both HTTP structured and batched envelopes with media-type parameters',
    Effect.fnUntraced(function* () {
        const reference = new cloudevents.CloudEvent({ ...attributes, time: '2018-04-05T17:31:00Z', data, datacontenttype: 'application/json' });
        const wire = yield* Schema.decodeUnknownEffect(Schema.String)(HTTP.structured(reference).body);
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
        const wire = yield* Schema.encodeEffect(Schema.fromJsonString(Schema.Json))({ ...attributes, specversion: '1.0', datacontenttype: 'application/json', data });
        const decoded = yield* HttpBinding.sse.decode(Stream.make('id: evt-17\nevent: com.example.order\nda', `ta: ${wire}\n`, '\n')).pipe(Stream.runCollect);
        assert.deepStrictEqual(
            decoded.map(({ id, data: payload }) => ({ id, payload })),
            [{ id: 'evt-17', payload: Option.some(data) }],
        );
        const encoded = yield* HttpBinding.sse.encode(Stream.make(event)).pipe(Stream.runCollect);
        const text = encoded.join('');
        assert.include(text, 'id: evt-17\n');
        assert.include(text, 'event: com.example.order\n');
        assert.match(text, /\n\n$/u);
    }),
);

it.each([
    { offered: 'other, cloudevents.proto, cloudevents.json', expected: Option.some(ProtobufFormat.event) },
    { offered: ['other', 'cloudevents.json'], expected: Option.some(JsonFormat.event) },
    { offered: 'cloudevents.avro, other', expected: Option.none() },
])('negotiates the first offered supported WebSocket subprotocol %j', ({ offered, expected }) => {
    assert.deepStrictEqual(WebSocketBinding.negotiate(offered), expected);
});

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

it.effect(
    'reads independent WebSocket frames and writes event envelopes in order',
    Effect.fnUntraced(function* () {
        const received = '{"specversion":"1.0","id":"remote-8","source":"/sensors","type":"com.example.temperature","data":{"celsius":15}}';
        const written = yield* Ref.make<readonly (string | Uint8Array | Socket.CloseEvent)[]>([]);
        const socket = Socket.make({
            reader: Effect.succeed({ pull: Effect.succeed([received] as const), upgrade: Socket.SocketUpgradeError.unsupported }),
            writer: Effect.succeed({
                write: (frame) => Ref.update(written, Array.append(frame)),
                writeAll: (frames) => Ref.update(written, Array.appendAll(frames)),
            }),
        });
        const incoming = yield* WebSocketBinding.stream(JsonFormat.event, socket).pipe(Stream.take(1), Stream.runCollect);
        assert.deepStrictEqual(
            incoming.map(({ id, data: payload }) => ({ id, payload })),
            [{ id: 'remote-8', payload: Option.some({ celsius: 15 }) }],
        );
        yield* WebSocketBinding.send(JsonFormat.event, socket, [event, CloudEvent.make({ ...attributes, id: 'evt-18' })]);
        const frames = yield* Ref.get(written);
        assert.deepStrictEqual(yield* Effect.forEach(frames, (frame) => Schema.decodeUnknownEffect(Schema.fromJsonString(Schema.Json))(frame)), [
            { specversion: '1.0', ...attributes, datacontenttype: 'application/json', data },
            { specversion: '1.0', ...attributes, id: 'evt-18' },
        ]);
    }),
);
