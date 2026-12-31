import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { layerWebSocketConstructor } from '@effect/platform-node/NodeWS';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { WebSocketBinding } from '@rasm/cloudevents/bindings/websocket';
import { CloudEventError } from '@rasm/cloudevents/errors';
import { CloudEvent } from '@rasm/cloudevents/event';
import { AvroFormat } from '@rasm/cloudevents/formats/avro';
import { JsonFormat } from '@rasm/cloudevents/formats/json';
import { ProtobufFormat } from '@rasm/cloudevents/formats/protobuf';
import { Array, Deferred, Effect, Layer, Option, Ref, Result, Schedule, type Scope, Stream, Struct } from 'effect';
import { HttpRouter, HttpServer, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { NetAddress } from 'effect/net';
import { Socket } from 'effect/socket';

// --- [FIXTURES] ------------------------------------------------------------------------

const events: Array.NonEmptyArray<CloudEvent> = [CloudEvent.make({ id: 'evt-17', source: '/orders', type: 'com.example.order', datacontenttype: 'application/json', data: Option.some(null) }), CloudEvent.make({ id: 'evt-18', source: '/orders', type: 'com.example.order' })];

const layer = Layer.merge(layerTest, layerWebSocketConstructor);

const serve = Effect.fnUntraced(function* <E>(connected: Effect.Effect<unknown, E, HttpServerRequest.HttpServerRequest | Scope.Scope>) {
    yield* HttpRouter.serve(HttpRouter.add('GET', '/events', Effect.as(connected, HttpServerResponse.empty())), { disableLogger: true, disableListenLog: true }).pipe(Layer.build);
    return yield* HttpServer.HttpServer.useSync(({ address }) => `${NetAddress.formatUrlUnsafe(address, 'ws')}/events`);
});

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { subprotocols: ['other', 'cloudevents.proto', 'cloudevents.json'], negotiation: Result.succeed(ProtobufFormat) },
    { subprotocols: 'other, cloudevents.proto', negotiation: Result.succeed(ProtobufFormat) },
    { subprotocols: ['other,cloudevents.proto ', 'cloudevents.json'], negotiation: Result.succeed(ProtobufFormat) },
    { subprotocols: new Set(['cloudevents.json', 'cloudevents.proto']), negotiation: Result.succeed(JsonFormat) },
    { subprotocols: ['cloudevents.avro', 'other'], negotiation: Result.fail({ _tag: 'UnsupportedMediaType', received: Option.some('cloudevents.avro,other'), expected: ['cloudevents.json', 'cloudevents.proto'] }) },
])('agrees on the first supported subprotocol of $subprotocols', ({ subprotocols, negotiation }) => {
    assert.deepStrictEqual<unknown>(Result.mapError(WebSocketBinding.negotiate(subprotocols, [JsonFormat, ProtobufFormat]), Struct.get('reason')), negotiation);
});

it.live.each([undefined, ProtobufFormat])(
    'carries events both ways in the format a client asks for',
    Effect.fnUntraced(function* (format) {
        const url = yield* serve(
            WebSocketBinding.accept([JsonFormat, ProtobufFormat]).pipe(
                Effect.flatMap((peer) => Stream.runForEach(peer.events(), (event) => peer.send([event]))),
                Effect.ignore,
            ),
        );
        const connection = yield* WebSocketBinding.connect(url, { format });
        const [echoes] = yield* Effect.all([connection.events().pipe(Stream.take(2), Stream.runCollect), connection.send(events)], { concurrency: 'unbounded' });
        assert.deepStrictEqual(echoes, events);
    }, Effect.provide(layer)),
);

it.live(
    'fails to open for a client whose format the server does not speak',
    Effect.fnUntraced(function* () {
        const url = yield* serve(WebSocketBinding.accept());
        const connection = yield* WebSocketBinding.connect(url, { format: AvroFormat });
        const error = yield* connection.events().pipe(Stream.runCollect, Effect.flip);
        assertInstanceOf(error, Socket.SocketError);
        assert.deepInclude(error.reason, { _tag: 'SocketOpenError', status: 415 });
    }, Effect.provide(layer)),
);

it.live(
    'dials again under one binding when its dropped events are retried',
    Effect.fnUntraced(function* () {
        const remaining = yield* Ref.make<readonly CloudEvent[]>(events);
        const url = yield* serve(
            Effect.gen(function* () {
                const next = yield* Ref.modify(remaining, (pendingEvents) => [pendingEvents.slice(0, 1), pendingEvents.slice(1)]);
                yield* Stream.fromIterable([...next, new Socket.CloseEvent(1012, 'restarting')]).pipe(Stream.pipeThroughChannel((yield* WebSocketBinding.accept()).channel()), Stream.runDrain, Effect.ignore);
            }),
        );
        const connection = yield* WebSocketBinding.connect(url);
        const retriedEvents = yield* connection.events().pipe(Stream.retry(Schedule.recurs(1)), Stream.take(2), Stream.runCollect);
        assert.deepStrictEqual(retriedEvents, events);
    }, Effect.provide(layer)),
);

it.live(
    'fails on a frame that holds no envelope',
    Effect.fnUntraced(function* () {
        const url = yield* serve(
            HttpServerRequest.HttpServerRequest.use(({ upgrade }) => upgrade).pipe(
                Effect.flatMap((socket) => Stream.make('{not-json').pipe(Stream.pipeThroughChannel(Socket.toChannel(socket)), Stream.runDrain)),
                Effect.ignore,
            ),
        );
        const connection = yield* WebSocketBinding.connect(url);
        const error = yield* connection.events().pipe(Stream.runCollect, Effect.flip);
        assertInstanceOf(error, CloudEventError);
        assert.deepStrictEqual([error.reason, error.subject], [{ _tag: 'Malformed' }, 'application/cloudevents+json']);
    }, Effect.provide(layer)),
);

it.live(
    'sends events and then its close through one channel',
    Effect.fnUntraced(function* () {
        const peerEvents = yield* Ref.make<readonly CloudEvent[]>([]);
        const closeSignal = yield* Deferred.make<unknown>();
        const url = yield* serve(
            WebSocketBinding.accept().pipe(
                Effect.flatMap((peer) => Stream.runForEach(peer.events(), (event) => Ref.update(peerEvents, Array.append(event)))),
                Effect.flip,
                Effect.flatMap((error) => Deferred.succeed(closeSignal, error)),
                Effect.ignore,
            ),
        );
        const connection = yield* WebSocketBinding.connect(url);
        yield* Stream.make(...events, new Socket.CloseEvent(4000, 'done')).pipe(Stream.pipeThroughChannel(connection.channel()), Stream.runDrain, Effect.ignore);
        const closeError = yield* Deferred.await(closeSignal);
        assertInstanceOf(closeError, Socket.SocketError);
        assert.deepInclude(closeError.reason, { _tag: 'SocketCloseError', code: 4000 });
        assert.deepStrictEqual(yield* Ref.get(peerEvents), events);
    }, Effect.provide(layer)),
);
