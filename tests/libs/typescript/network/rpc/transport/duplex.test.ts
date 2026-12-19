import { layerNet } from '@effect/platform-node/NodeSocket';
import { make } from '@effect/platform-node/NodeSocketServer';
import { assert, expect, it } from '@effect/vitest';
import { assertInstanceOf, assertTrue } from '@effect/vitest/utils';
import { Duplex } from '@rasm/rpc/transport/duplex';
import { Cause, Deferred, Effect, Fiber, Queue, Schedule, Schema, Stream } from 'effect';
import { NetAddress } from 'effect/net';
import { Rpc, RpcGroup, RpcSerialization } from 'effect/rpc';
import { Socket, SocketServer } from 'effect/socket';
import { TestClock } from 'effect/testing';

// --- [MODELS] --------------------------------------------------------------------------

const Display = RpcGroup.make(Rpc.make('show', { payload: { text: Schema.String }, success: Schema.String }));
const Catalog = RpcGroup.make(Rpc.make('find', { payload: { name: Schema.String }, success: Schema.String }), Rpc.make('wait'), Rpc.make('watch', { success: Schema.Int, stream: true }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const link = () => {
    const sent = new TransformStream<Uint8Array, Uint8Array>();
    const received = new TransformStream<Uint8Array, Uint8Array>();
    return { near: { readable: received.readable, writable: sent.writable }, far: { readable: sent.readable, writable: received.writable } };
};

const display = Effect.fnUntraced(
    function* (end: Socket.InputTransformStream, options?: Pick<Parameters<typeof Duplex.connect>[1], 'pingInterval' | 'pingTimeout'>) {
        return yield* Duplex.connect(yield* Socket.fromTransformStream(Effect.succeed(end)), { local: Display, remote: Catalog, ...options });
    },
    Effect.provide(Display.toLayer({ show: ({ text }) => Effect.succeed(`shown ${text}`) })),
);

const catalog = Effect.fnUntraced(function* (end: Socket.InputTransformStream, watch: Stream.Stream<number> = Stream.empty) {
    const socket = yield* Socket.fromTransformStream(Effect.succeed(end));
    const { client } = yield* Duplex.connect(socket, { local: Catalog, remote: Display }).pipe(Effect.provide(Catalog.toLayer({ find: ({ name }) => Effect.succeed(`found ${name}`), wait: () => Effect.never, watch: () => watch })));
    return {
        client,
        hangUp: socket.writer.pipe(
            Effect.flatMap(({ write }) => write(new Socket.CloseEvent(1000))),
            Effect.scoped,
        ),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { format: 'NDJSON', serialization: RpcSerialization.layerNdjson },
    { format: 'binary', serialization: RpcSerialization.layerSchemaBinary() },
])(
    'both ends call each other at once over $format',
    Effect.fnUntraced(function* ({ serialization }) {
        const { near, far } = link();
        const [{ client }, { client: remoteDisplay }] = yield* Effect.all([display(near), catalog(far)]).pipe(Effect.provide(serialization));
        assert.deepStrictEqual(yield* Effect.all([client.find({ name: 'Ada' }), remoteDisplay.show({ text: 'ready' })], { concurrency: 2 }), ['found Ada', 'shown ready']);
    }),
);

it.effect(
    'a later call finishes while an earlier one waits',
    Effect.fnUntraced(function* () {
        const { near, far } = link();
        const { client } = yield* display(near);
        yield* catalog(far);
        const waiting = yield* client.wait().pipe(Effect.forkChild({ startImmediately: true }));
        assert.strictEqual(yield* client.find({ name: 'Ada' }), 'found Ada');
        assert.isUndefined(waiting.pollUnsafe());
    }, Effect.provide(RpcSerialization.layerNdjson)),
);

it.effect(
    'stops the remote stream once the caller has enough elements, and keeps the connection usable',
    Effect.fnUntraced(function* () {
        const { near, far } = link();
        const stopped = yield* Deferred.make<void>();
        const { client } = yield* display(near);
        yield* catalog(far, Stream.concat(Stream.make(1), Stream.never).pipe(Stream.ensuring(Deferred.succeed(stopped, undefined))));
        assert.deepStrictEqual(yield* client.watch().pipe(Stream.take(1), Stream.runCollect), [1]);
        yield* Deferred.await(stopped);
        assert.strictEqual(yield* client.find({ name: 'Ada' }), 'found Ada');
    }, Effect.provide(RpcSerialization.layerNdjson)),
);

it.effect(
    'fails waiting and later calls with the close of the other end',
    Effect.fnUntraced(function* () {
        const { near, far } = link();
        const { client, closed } = yield* display(near);
        const { hangUp } = yield* catalog(far);
        yield* client.find({ name: 'Ada' });
        const waiting = yield* client.wait().pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
        yield* hangUp;
        yield* closed;
        const expected = Socket.SocketCloseError.make({ code: 1000 });
        assert.deepStrictEqual([(yield* Fiber.join(waiting)).reason, (yield* Effect.flip(client.wait())).reason], [expected, expected]);
    }, Effect.provide(RpcSerialization.layerNdjson)),
);

it.effect.each(['not json', '[1]', '{}', '{"_tag":"Unknown"}', '{"_tag":"Exit","requestId":"1"}', '{"_tag":"Chunk","requestId":"1","values":2}'])(
    'answers frame %s with a defect, then serves the next request',
    Effect.fnUntraced(function* (frame) {
        const { near, far } = link();
        yield* display(near);
        const writer = far.writable.getWriter();
        const replies = far.readable.getReader();
        const decode = Schema.decodeEffect(Schema.fromJsonString(Schema.Unknown));
        const exchange = (sent: string) =>
            Effect.promise(async () => {
                const [, { value }] = await Promise.all([writer.write(new TextEncoder().encode(`${sent}\n`)), replies.read()]);
                return new TextDecoder().decode(value);
            }).pipe(Effect.flatMap(decode));

        expect(yield* exchange(frame)).toMatchObject({ _tag: 'Defect' });
        expect(yield* exchange('{"_tag":"Request","id":"153","tag":"show","payload":{"text":"ready"},"headers":[]}')).toStrictEqual({ _tag: 'Exit', requestId: '153', exit: { _tag: 'Success', value: 'shown ready' } });
    }, Effect.provide(RpcSerialization.layerNdjson)),
);

it.effect(
    'closes when the other end answers no ping within the timeout',
    Effect.fnUntraced(function* () {
        const { near, far } = link();
        yield* Effect.promise(() => far.readable.pipeTo(new WritableStream())).pipe(Effect.forkScoped);
        const { client, closed } = yield* display(near, { pingInterval: '1 second', pingTimeout: '2 seconds' });
        const waiting = yield* client.wait().pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
        yield* TestClock.adjust('1 second');
        yield* TestClock.adjust('999 millis');
        assert.isUndefined(waiting.pollUnsafe());
        yield* TestClock.adjust('1 millis');
        yield* closed;
        const { reason } = yield* Fiber.join(waiting);
        assertTrue(reason._tag === 'SocketReadError');
        assertInstanceOf(reason.cause, Cause.TimeoutError);
    }, Effect.provide(RpcSerialization.layerNdjson)),
);

it.effect(
    'dial connects again after the retry delay when the other end closes',
    Effect.fnUntraced(function* () {
        const first = link();
        const second = link();
        const ends = yield* Queue.unbounded<Socket.InputTransformStream>();
        yield* Queue.offerAll(ends, [first.near, second.near]);
        const { hangUp } = yield* catalog(first.far);
        yield* catalog(second.far);
        const socket = yield* Socket.fromTransformStream(Queue.take(ends));
        const { client } = yield* Duplex.dial({ local: Display, remote: Catalog, retryPolicy: Schedule.spaced('1 second') }).pipe(Effect.provide(Display.toLayer({ show: () => Effect.die('unused') })), Effect.provideService(Socket.Socket, socket));
        yield* client.find({ name: 'Ada' });
        const waiting = yield* client.wait().pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
        yield* hangUp;
        yield* Fiber.join(waiting);
        yield* TestClock.adjust('999 millis');
        assert.strictEqual((yield* Effect.flip(client.wait())).reason._tag, 'SocketCloseError');
        yield* TestClock.adjust('1 millis');
        assert.strictEqual(yield* client.find({ name: 'Ada' }), 'found Ada');
    }, Effect.provide(RpcSerialization.layerNdjson)),
);

it.live(
    'listen hands each TCP connection to onPeer while answering its calls',
    Effect.fnUntraced(function* () {
        const shown = yield* Deferred.make<string>();
        const server = yield* make({ port: 0, host: '127.0.0.1' });
        assertTrue(NetAddress.isInetAddress(server.address));
        yield* Duplex.listen({
            local: Catalog,
            remote: Display,
            onPeer: ({ client }) =>
                client.show({ text: 'ready' }).pipe(
                    Effect.flatMap((reply) => Deferred.succeed(shown, reply)),
                    Effect.asVoid,
                ),
        }).pipe(Effect.provide(Catalog.toLayer({ find: ({ name }) => Effect.succeed(`found ${name}`), wait: () => Effect.never, watch: () => Stream.empty })), Effect.provideService(SocketServer.SocketServer, server), Effect.forkScoped({ startImmediately: true }));
        const { client } = yield* Duplex.dial({ local: Display, remote: Catalog }).pipe(Effect.provide([layerNet({ host: '127.0.0.1', port: server.address.port }), Display.toLayer({ show: ({ text }) => Effect.succeed(`shown ${text}`) })]));
        assert.deepStrictEqual(yield* Effect.all([client.find({ name: 'Ada' }), Deferred.await(shown)], { concurrency: 2 }), ['found Ada', 'shown ready']);
    }, Effect.provide(RpcSerialization.layerNdjson)),
);
