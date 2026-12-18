import { assert, it } from '@effect/vitest';
import { WebSocketBinding } from '@rasm/cloudevents/bindings/websocket';
import { CloudEvent } from '@rasm/cloudevents/event';
import { JsonFormat } from '@rasm/cloudevents/formats/json';
import { ProtobufFormat } from '@rasm/cloudevents/formats/protobuf';
import { Array, Effect, Option, Ref, Schema, Stream } from 'effect';
import { Socket } from 'effect/socket';

// --- [CONSTANTS] -----------------------------------------------------------------------

const attributes = { id: 'evt-17', source: '/orders', type: 'com.example.order' };
const data = { quantity: 12, sku: 'SKU-3' };
const Json = Schema.fromJsonString(Schema.Json);
const event = CloudEvent.make({ ...attributes, datacontenttype: 'application/json', data: Option.some(data) });

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { offered: 'other, cloudevents.proto, cloudevents.json', expected: Option.some(ProtobufFormat.event) },
    { offered: ['other', 'cloudevents.json'], expected: Option.some(JsonFormat.event) },
    { offered: 'cloudevents.avro, other', expected: Option.none() },
])('negotiates the first offered supported WebSocket subprotocol %j', ({ offered, expected }) => {
    assert.deepStrictEqual(WebSocketBinding.negotiate(offered), expected);
});

it.effect(
    'reads independent WebSocket frames and writes event envelopes in order',
    Effect.fnUntraced(function* () {
        const received = '{"specversion":"1.0","id":"remote-8","source":"/sensors","type":"com.example.temperature","data":{"celsius":15}}';
        const written = yield* Ref.make<readonly (string | Uint8Array | Socket.CloseEvent)[]>([]);
        const socket = Socket.make({ reader: Effect.succeed({ pull: Effect.succeed([received] as const), upgrade: Socket.SocketUpgradeError.unsupported }), writer: Effect.succeed({ write: (frame) => Ref.update(written, Array.append(frame)), writeAll: (frames) => Ref.update(written, Array.appendAll(frames)) }) });
        const incoming = yield* WebSocketBinding.stream(JsonFormat.event, socket).pipe(Stream.take(1), Stream.runCollect);
        assert.deepStrictEqual(
            incoming.map(({ id, data: payload }) => ({ id, payload })),
            [{ id: 'remote-8', payload: Option.some({ celsius: 15 }) }],
        );
        yield* WebSocketBinding.send(JsonFormat.event, socket, [event, CloudEvent.make({ ...attributes, id: 'evt-18' })]);
        const frames = yield* Ref.get(written);
        assert.deepStrictEqual(yield* Effect.forEach(frames, (frame) => Schema.decodeUnknownEffect(Json)(frame)), [
            { specversion: '1.0', ...attributes, datacontenttype: 'application/json', data },
            { specversion: '1.0', ...attributes, id: 'evt-18' },
        ]);
    }),
);
