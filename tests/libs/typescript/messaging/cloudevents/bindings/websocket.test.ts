import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { WebSocketBinding } from '@rasm/cloudevents/bindings/websocket';
import { CloudEventError } from '@rasm/cloudevents/errors';
import { CloudEvent } from '@rasm/cloudevents/event';
import { AvroFormat } from '@rasm/cloudevents/formats/avro';
import { JsonFormat } from '@rasm/cloudevents/formats/json';
import { ProtobufFormat } from '@rasm/cloudevents/formats/protobuf';
import { Array, Deferred, Effect, Option, Ref, Schema, Stream } from 'effect';
import { Socket } from 'effect/socket';

// --- [CONSTANTS] -----------------------------------------------------------------------

const attributes = { id: 'evt-17', source: '/orders', type: 'com.example.order' };
const data = { quantity: 12, sku: 'SKU-3' };
const Json = Schema.fromJsonString(Schema.Json);
const event = CloudEvent.make({ ...attributes, datacontenttype: 'application/json', data: Option.some(data) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const receiving = (frame: string) => Socket.make({ reader: Effect.succeed({ pull: Effect.succeed([frame] as const), upgrade: Socket.SocketUpgradeError.unsupported }), writer: Effect.never });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    { offered: 'other, cloudevents.proto, cloudevents.json', supported: undefined, expected: Option.some(ProtobufFormat.event) },
    { offered: ['other', 'cloudevents.json'], supported: undefined, expected: Option.some(JsonFormat.event) },
    { offered: 'cloudevents.avro, other', supported: undefined, expected: Option.none() },
    { offered: 'other, cloudevents.avro', supported: [AvroFormat], expected: Option.some(AvroFormat) },
])('negotiates the first offered supported WebSocket subprotocol %j', ({ offered, supported, expected }) => {
    assert.deepStrictEqual(WebSocketBinding.negotiate(offered, supported), expected);
});

it.effect(
    'reads an envelope from a text frame',
    Effect.fnUntraced(function* () {
        const socket = receiving('{"specversion":"1.0","id":"remote-8","source":"/sensors","type":"com.example.temperature","data":{"celsius":15}}');
        const received = yield* WebSocketBinding.stream(JsonFormat.event, socket).pipe(Stream.take(1), Stream.runCollect);
        assert.deepStrictEqual(received, [CloudEvent.make({ id: 'remote-8', source: '/sensors', type: 'com.example.temperature', data: Option.some({ celsius: 15 }) })]);
    }),
);

it.effect(
    'fails on a frame that holds no envelope',
    Effect.fnUntraced(function* () {
        const error = yield* WebSocketBinding.stream(JsonFormat.event, receiving('{not-json')).pipe(Stream.runCollect, Effect.flip);
        assertInstanceOf(error, CloudEventError);
        assert.deepStrictEqual([error.reason, error.subject], [{ _tag: 'Malformed' }, 'application/cloudevents+json']);
    }),
);

it.effect(
    'writes one envelope frame per event in order',
    Effect.fnUntraced(function* () {
        const written = yield* Ref.make<readonly (string | Uint8Array | Socket.CloseEvent)[]>([]);
        const socket = Socket.make({ reader: Effect.never, writer: Effect.succeed({ write: (frame) => Ref.update(written, Array.append(frame)), writeAll: (frames) => Ref.update(written, Array.appendAll(frames)) }) });
        yield* WebSocketBinding.send(JsonFormat.event, socket, [event, CloudEvent.make({ ...attributes, id: 'evt-18' })]);
        assert.deepStrictEqual(yield* Effect.forEach(yield* Ref.get(written), (frame) => Schema.decodeUnknownEffect(Json)(frame)), [
            { specversion: '1.0', ...attributes, datacontenttype: 'application/json', data },
            { specversion: '1.0', ...attributes, id: 'evt-18' },
        ]);
    }),
);

it.effect(
    'carries events, a close and the reply across one channel',
    Effect.fnUntraced(function* () {
        const received = '{"specversion":"1.0","id":"remote-9","source":"/sensors","type":"com.example.temperature","data":{"celsius":21}}';
        const closeEvent = new Socket.CloseEvent(1000, 'done');
        const closed = yield* Deferred.make<void>();
        const written = yield* Ref.make<readonly (string | Uint8Array | Socket.CloseEvent)[]>([]);
        const socket = Socket.make({
            reader: Effect.succeed({ pull: Deferred.await(closed).pipe(Effect.as([received] as const)), upgrade: Socket.SocketUpgradeError.unsupported }),
            writer: Effect.succeed({ write: (frame) => Ref.update(written, Array.append(frame)).pipe(Effect.andThen(Socket.isCloseEvent(frame) ? Deferred.succeed(closed, undefined) : Effect.void)), writeAll: (frames) => Ref.update(written, Array.appendAll(frames)) }),
        });
        const decoded = yield* Stream.fromIterable<CloudEvent | Socket.CloseEvent>([event, closeEvent]).pipe(Stream.pipeThroughChannel(WebSocketBinding.channel(JsonFormat.event, socket)), Stream.take(1), Stream.runCollect);
        assert.deepStrictEqual(
            decoded.map(({ id, data: payload }) => ({ id, payload })),
            [{ id: 'remote-9', payload: Option.some({ celsius: 21 }) }],
        );
        const [encodedFrame, forwardedClose] = yield* Ref.get(written);
        assert.deepStrictEqual(yield* Schema.decodeUnknownEffect(Json)(encodedFrame), { specversion: '1.0', ...attributes, datacontenttype: 'application/json', data });
        assert.strictEqual(forwardedClose, closeEvent);
    }),
);
