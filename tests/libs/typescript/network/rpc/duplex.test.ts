import { layerNet } from '@effect/platform-node/NodeSocket';
import { make } from '@effect/platform-node/NodeSocketServer';
import { assert, describe, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { Duplex } from '@rasm/rpc/transport/duplex';
import { Cause, Deferred, Duration, Effect, Exit, Fiber, Layer, Queue, Ref, Schema, Stream } from 'effect';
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
    it.effect.each([
        { label: 'ndjson', serialization: RpcSerialization.layerNdjson },
        { label: 'ndJsonRpc', serialization: RpcSerialization.layerNdJsonRpc({ controlMessages: true }) },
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
        'delivers concurrent replies to their respective calls even when the second completes first',
        Effect.fnUntraced(function* () {
            const [leftSocket, rightSocket] = yield* makeSocketPair();
            const [entered, release] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
            const local = ClientRpcs.toLayer({ notify: ({ text }) => Effect.succeed(text) });
            const remote = ServerRpcs.toLayer({
                greet: ({ name }) => (name === 'first' ? Deferred.succeed(entered, undefined).pipe(Effect.andThen(Deferred.await(release)), Effect.as('first done')) : Effect.succeed('second done')),
            });
            const left = yield* Duplex.connect(leftSocket, { local: ClientRpcs, remote: ServerRpcs }).pipe(Effect.provide([local, RpcSerialization.layerNdjson]));
            yield* Duplex.connect(rightSocket, { local: ServerRpcs, remote: ClientRpcs }).pipe(Effect.provide([remote, RpcSerialization.layerNdjson]));
            const first = yield* Effect.forkChild(left.client.greet({ name: 'first' }));
            yield* Deferred.await(entered);
            assert.strictEqual(yield* left.client.greet({ name: 'second' }), 'second done');
            assert.isUndefined(first.pollUnsafe());
            yield* Deferred.succeed(release, undefined);
            assert.strictEqual(yield* Fiber.join(first), 'first done');
        }),
    );

    it.effect(
        'interrupts the remote stream when the caller stops consuming and leaves later calls usable',
        Effect.fnUntraced(function* () {
            const [leftSocket, rightSocket] = yield* makeSocketPair();
            const finalized = yield* Deferred.make<void>();
            const feed = RpcGroup.make(Rpc.make('events', { success: Schema.String, stream: true }), Rpc.make('ping', { success: Schema.String }));
            const local = ClientRpcs.toLayer({ notify: ({ text }) => Effect.succeed(text) });
            const remote = feed.toLayer({
                events: () => Stream.concat(Stream.make('first'), Stream.never).pipe(Stream.ensuring(Deferred.succeed(finalized, undefined))),
                ping: () => Effect.succeed('pong'),
            });
            const serialization = RpcSerialization.layerNdJsonRpc({ controlMessages: true });
            const left = yield* Duplex.connect(leftSocket, { local: ClientRpcs, remote: feed }).pipe(Effect.provide([local, serialization]));
            yield* Duplex.connect(rightSocket, { local: feed, remote: ClientRpcs }).pipe(Effect.provide([remote, serialization]));
            assert.deepStrictEqual(yield* left.client.events().pipe(Stream.take(1), Stream.runCollect), ['first']);
            yield* Deferred.await(finalized);
            assert.strictEqual(yield* left.client.ping(), 'pong');
        }),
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

            const serverEnv = yield* Layer.build(Layer.mergeAll(serverHandlers, RpcSerialization.layerNdjson));
            yield* Duplex.listen({
                local: ServerRpcs,
                remote: ClientRpcs,
                onPeer: (peer) =>
                    peer.client.notify({ text: 'welcome' }).pipe(
                        Effect.flatMap((reply) => Deferred.succeed(received, reply)),
                        Effect.asVoid,
                    ),
            }).pipe(Effect.provide(serverEnv), Effect.provideService(SocketServer.SocketServer, server), Effect.forkScoped({ startImmediately: true }));

            const clientEnv = yield* Layer.build(Layer.mergeAll(layerNet({ host: '127.0.0.1', port: server.address.port }), clientHandlers, RpcSerialization.layerNdjson));
            const peer = yield* Duplex.dial({ local: ClientRpcs, remote: ServerRpcs }).pipe(Effect.provide(clientEnv));
            const [greeted, pushed] = yield* Effect.all([peer.client.greet({ name: 'duplex' }), Deferred.await(received)], { concurrency: 2 }).pipe(Effect.timeoutOrElse({ duration: '5 seconds', orElse: () => Effect.fail(new Cause.UnknownError(undefined, 'TCP duplex round-trip timed out')) }));
            assert.deepStrictEqual([greeted, pushed], ['tcp:duplex', 'ack:welcome']);
        }, Effect.scoped),
    );
});
