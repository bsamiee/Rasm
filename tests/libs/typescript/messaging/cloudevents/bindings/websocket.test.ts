import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { WebSocketBinding } from '@rasm/cloudevents/bindings/websocket';
import { CloudEventError } from '@rasm/cloudevents/errors';
import { CloudEvent } from '@rasm/cloudevents/event';
import { AvroFormat } from '@rasm/cloudevents/formats/avro';
import { JsonFormat } from '@rasm/cloudevents/formats/json';
import { ProtobufFormat } from '@rasm/cloudevents/formats/protobuf';
import { Array, Effect, Option, Queue, Schema, Stream } from 'effect';
import { Socket } from 'effect/socket';

// --- [TYPES] ---------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Json);

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseFrame = Schema.decodeUnknownSync(Json);
const encodeFrame = Schema.encodeSync(Json);

// --- [FIXTURES] ------------------------------------------------------------------------

const attributes = { id: 'evt-17', source: '/orders', type: 'com.example.order' };
const data = { quantity: 12, sku: 'SKU-3' };
const envelope = { specversion: '1.0', ...attributes, datacontenttype: 'application/json', data };
const event = CloudEvent.make({ ...attributes, datacontenttype: 'application/json', data: Option.some(data) });

const open = Effect.fnUntraced(function* (pull: Socket.Reader['pull']) {
    const sent = yield* Queue.unbounded<string | Uint8Array | Socket.CloseEvent>();
    const socket = Socket.make({ reader: Effect.succeed({ pull, upgrade: Socket.SocketUpgradeError.unsupported }), writer: Effect.succeed({ write: (frame) => Queue.offer(sent, frame).pipe(Effect.asVoid), writeAll: (frames) => Queue.offerAll(sent, frames).pipe(Effect.asVoid) }) });
    return { socket, sent };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { offered: 'other, cloudevents.proto, cloudevents.json', supported: undefined, expected: Option.some(ProtobufFormat.event) },
    { offered: ['other', 'cloudevents.json'], supported: undefined, expected: Option.some(JsonFormat.event) },
    { offered: 'cloudevents.avro, other', supported: undefined, expected: Option.none() },
    { offered: 'other, cloudevents.avro', supported: [AvroFormat], expected: Option.some(AvroFormat) },
])('negotiates the first offered supported WebSocket subprotocol %j', ({ offered, supported, expected }) => {
    assert.deepStrictEqual(WebSocketBinding.negotiate(offered, supported), expected);
});

it.effect(
    'reads separate text frames in order and distinguishes absent data from null',
    Effect.fnUntraced(function* () {
        const { socket } = yield* open(Effect.succeed(['{"specversion":"1.0","id":"remote-8","source":"/sensors","type":"com.example.temperature","data":null}', '{"specversion":"1.0","id":"remote-9","source":"/alerts","type":"com.example.warning"}']));
        const received = yield* WebSocketBinding.stream(JsonFormat.event, socket).pipe(Stream.take(2), Stream.runCollect);
        assert.deepStrictEqual(
            received.map(({ attributes: metadata, data: payload }) => [metadata, payload]),
            [
                [{ specversion: '1.0', id: 'remote-8', source: '/sensors', type: 'com.example.temperature' }, Option.some(null)],
                [{ specversion: '1.0', id: 'remote-9', source: '/alerts', type: 'com.example.warning' }, Option.none()],
            ],
        );
    }),
);

it.effect(
    'fails on a frame that holds no envelope',
    Effect.fnUntraced(function* () {
        const { socket } = yield* open(Effect.succeed([encodeFrame(envelope), '{not-json']));
        const error = yield* WebSocketBinding.stream(JsonFormat.event, socket).pipe(Stream.runCollect, Effect.flip);
        assertInstanceOf(error, CloudEventError);
        assert.deepStrictEqual([error.reason, error.subject], [{ _tag: 'Malformed' }, 'application/cloudevents+json']);
    }),
);

it.effect(
    'writes one envelope frame per event in order',
    Effect.fnUntraced(function* () {
        const { socket, sent } = yield* open(Effect.never);
        yield* WebSocketBinding.send(JsonFormat.event, socket, [event, CloudEvent.make({ ...attributes, id: 'evt-18' })]);
        assert.deepStrictEqual(
            (yield* Queue.clear(sent)).map((frame) => parseFrame(frame)),
            [envelope, { specversion: '1.0', ...attributes, id: 'evt-18' }],
        );
    }),
);

it.effect(
    'carries events, a close and the reply across one channel',
    Effect.fnUntraced(function* () {
        const reply = { specversion: '1.0', id: 'remote-9', source: '/sensors', type: 'com.example.temperature', data: { celsius: 21 } };
        const incoming = yield* Queue.unbounded<string>();
        const { socket, sent } = yield* open(Queue.take(incoming).pipe(Effect.map(Array.of)));
        const decoded = Stream.make(event, new Socket.CloseEvent(1000, 'done')).pipe(Stream.pipeThroughChannel(WebSocketBinding.channel(JsonFormat.event, socket)), Stream.take(1), Stream.runCollect);
        const exchange = Effect.gen(function* () {
            assert.deepStrictEqual(parseFrame(yield* Queue.take(sent)), envelope);
            assert.deepStrictEqual(yield* Queue.take(sent), new Socket.CloseEvent(1000, 'done'));
            yield* Queue.offer(incoming, encodeFrame(reply));
        });
        const [received] = yield* Effect.all([decoded, exchange], { concurrency: 'unbounded' });
        assert.deepStrictEqual(
            received.map(({ attributes: metadata, data: payload }) => [metadata, payload]),
            [[{ specversion: '1.0', id: reply.id, source: reply.source, type: reply.type }, Option.some(reply.data)]],
        );
    }),
);
