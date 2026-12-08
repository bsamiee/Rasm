import { layerNet } from '@effect/platform-node/NodeSocket';
import { make } from '@effect/platform-node/NodeSocketServer';
import { assert, describe, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { Serialization } from '@rasm/rpc/serialization';
import { Duplex } from '@rasm/rpc/transport/duplex';
import { Cause, Deferred, Duration, Effect, Exit, Fiber, Layer, Queue, Ref, Schema } from 'effect';
import { Rpc, RpcGroup, RpcSerialization } from 'effect/rpc';
import { Socket, SocketServer } from 'effect/socket';
import { TestClock } from 'effect/testing';

// --- [MODELS] --------------------------------------------------------------------------

const ClientRpcs = RpcGroup.make(Rpc.make('notify', { payload: { text: Schema.String }, success: Schema.String }));
const ServerRpcs = RpcGroup.make(Rpc.make('greet', { payload: { name: Schema.String }, success: Schema.String }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const queueSocket = (incoming: Queue.Queue<Uint8Array | string, Cause.Done>, outgoing: Queue.Queue<Uint8Array | string, Cause.Done>): Socket.Socket => {
    const pull = Queue.takeAll(incoming).pipe(Effect.mapError(() => Socket.SocketError.make({ reason: Socket.SocketCloseError.make({ code: 1000 }) })));
    const write = (chunk: Uint8Array | string | Socket.CloseEvent) => (Socket.isCloseEvent(chunk) ? Queue.end(outgoing).pipe(Effect.asVoid) : Queue.offer(outgoing, chunk).pipe(Effect.asVoid));
    return Socket.make({
        reader: Effect.succeed({ pull, upgrade: Socket.SocketUpgradeError.unsupported }),
        writer: Effect.succeed({
            write,
            writeAll: (chunks) => Effect.forEach(chunks, write, { discard: true }),
        }),
    });
};

const makeSocketPair = Effect.fnUntraced(function* () {
    const [aToB, bToA] = yield* Effect.all([Queue.unbounded<Uint8Array | string, Cause.Done>(), Queue.unbounded<Uint8Array | string, Cause.Done>()]);
    return [queueSocket(bToA, aToB), queueSocket(aToB, bToA), () => Effect.all([Queue.end(aToB), Queue.end(bToA)], { discard: true })] as const;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Duplex.connect, () => {
    it.live.each([
        { label: 'ndjson', serialization: RpcSerialization.layerNdjson },
        { label: 'ndJsonRpc', serialization: RpcSerialization.layerNdJsonRpc({ controlMessages: true }) },
        { label: 'msgpack', serialization: Layer.succeed(RpcSerialization.RpcSerialization, Serialization.msgpack()) },
        { label: 'contentLength', serialization: Layer.succeed(RpcSerialization.RpcSerialization, Serialization.contentLength({ controlMessages: true })) },
        { label: 'schemaBinary', serialization: RpcSerialization.layerSchemaBinary() },
    ])(
        'supports simultaneous bidirectional RPC calls over $label',
        Effect.fnUntraced(function* ({ serialization }) {
            const [leftSocket, rightSocket, closePair] = yield* makeSocketPair();
            const leftHandlers = ClientRpcs.toLayer({ notify: ({ text }) => Effect.succeed(`left:${text}`) });
            const rightHandlers = ServerRpcs.toLayer({ greet: ({ name }) => Effect.succeed(`hello:${name}`) });

            const left = yield* Duplex.connect(leftSocket, { local: ClientRpcs, remote: ServerRpcs }).pipe(Effect.provide([leftHandlers, serialization]));
            const right = yield* Duplex.connect(rightSocket, { local: ServerRpcs, remote: ClientRpcs }).pipe(Effect.provide([rightHandlers, serialization]));

            const [fromRight, fromLeft] = yield* Effect.all([left.client.greet({ name: 'world' }), right.client.notify({ text: 'ping' })], { concurrency: 2 });
            assert.deepStrictEqual([fromRight, fromLeft], ['hello:world', 'left:ping']);
            yield* closePair();
            yield* left.closed;
            yield* right.closed;
        }, Effect.scoped),
    );

    it.effect(
        'times out silent peers via TestClock pingInterval and pingTimeout',
        Effect.fnUntraced(function* () {
            const [leftSocket] = yield* makeSocketPair();
            const timedOut = yield* Ref.make(false);
            const leftHandlers = ClientRpcs.toLayer({ notify: ({ text }) => Effect.succeed(text) });
            const connection = yield* Duplex.connect(leftSocket, {
                local: ClientRpcs,
                remote: ServerRpcs,
                pingInterval: Duration.seconds(1),
                pingTimeout: Duration.seconds(2),
                onPingTimeout: Ref.set(timedOut, true),
            }).pipe(Effect.provide([leftHandlers, RpcSerialization.layerNdjson]));

            const callFiber = yield* connection.client.greet({ name: 'silent' }).pipe(Effect.exit, Effect.forkChild);
            yield* TestClock.adjust(Duration.seconds(1));
            yield* TestClock.adjust(Duration.seconds(2));
            yield* connection.closed;
            assert.isTrue(Exit.isFailure(yield* Fiber.join(callFiber)));
            assert.isTrue(yield* Ref.get(timedOut));
        }, Effect.scoped),
    );
});

describe(Duplex.listen, () => {
    it.live(
        'accepts a TCP peer Duplex.dial connects and runs onPeer against its client',
        Effect.fnUntraced(function* () {
            const received = yield* Deferred.make<string>();
            const serverHandlers = ServerRpcs.toLayer({ greet: ({ name }) => Effect.succeed(`tcp:${name}`) });
            const clientHandlers = ClientRpcs.toLayer({ notify: ({ text }) => Effect.succeed(`ack:${text}`) });
            const server = yield* make({ port: 0, host: '127.0.0.1' });
            assertTrue(server.address._tag !== 'UnixPathAddress', 'the duplex listener must bind to an IP address');

            const serverEnv = yield* Layer.build(Layer.mergeAll(serverHandlers, Layer.succeed(RpcSerialization.RpcSerialization, Serialization.msgpack())));
            yield* Duplex.listen({
                local: ServerRpcs,
                remote: ClientRpcs,
                onPeer: (peer) =>
                    peer.client.notify({ text: 'welcome' }).pipe(
                        Effect.flatMap((reply) => Deferred.succeed(received, reply)),
                        Effect.asVoid,
                    ),
            }).pipe(Effect.provide(serverEnv), Effect.provideService(SocketServer.SocketServer, server), Effect.forkScoped({ startImmediately: true }));

            const clientEnv = yield* Layer.build(Layer.mergeAll(layerNet({ host: '127.0.0.1', port: server.address.port }), clientHandlers, Layer.succeed(RpcSerialization.RpcSerialization, Serialization.msgpack())));
            const peer = yield* Duplex.dial({ local: ClientRpcs, remote: ServerRpcs }).pipe(Effect.provide(clientEnv));
            const [greeted, pushed] = yield* Effect.all([peer.client.greet({ name: 'duplex' }), Deferred.await(received)], { concurrency: 2 }).pipe(Effect.timeoutOrElse({ duration: '5 seconds', orElse: () => Effect.fail(new Cause.UnknownError(undefined, 'TCP duplex round-trip timed out')) }));
            assert.deepStrictEqual([greeted, pushed], ['tcp:duplex', 'ack:welcome']);
        }, Effect.scoped),
    );
});
