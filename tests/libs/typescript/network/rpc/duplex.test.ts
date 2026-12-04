import { NodeSocket, NodeSocketServer } from '@effect/platform-node';
import { assert, describe, it } from '@effect/vitest';
import { Duplex } from '@rasm/rpc/duplex';
import { Serialization } from '@rasm/rpc/serialization';
import { Cause, Context, Deferred, Duration, Effect, Exit, Fiber, Layer, Queue, Ref, Schema } from 'effect';
import { Rpc, RpcGroup, RpcSerialization } from 'effect/rpc';
import { Socket, SocketServer } from 'effect/socket';
import { TestClock } from 'effect/testing';

// --- [MODELS] --------------------------------------------------------------------------

const Bound = Schema.Struct({ port: Schema.Int });
const ClientRpcs = RpcGroup.make(Rpc.make('notify', { payload: { text: Schema.String }, success: Schema.String }));
const ServerRpcs = RpcGroup.make(Rpc.make('greet', { payload: { name: Schema.String }, success: Schema.String }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeSocketPair = Effect.fnUntraced(function* () {
    const [aToB, bToA] = yield* Effect.all([Queue.unbounded<Uint8Array | string, Cause.Done>(), Queue.unbounded<Uint8Array | string, Cause.Done>()]);
    const closeError = (code: number, closeReason?: string) => Socket.SocketError.make({ reason: Socket.SocketCloseError.make({ code, closeReason }) });
    const makeHalf = (incoming: Queue.Queue<Uint8Array | string, Cause.Done>, outgoing: Queue.Queue<Uint8Array | string, Cause.Done>): Socket.Socket => {
        const pull = Queue.take(incoming).pipe(
            Effect.map((item) => [item] as const),
            Effect.catchCause((cause) => (Cause.hasInterruptsOnly(cause) ? Effect.failCause(cause) : closeError(1000))),
        );
        const write = (chunk: Uint8Array | string | Socket.CloseEvent) => (Socket.isCloseEvent(chunk) ? Queue.end(outgoing).pipe(Effect.asVoid) : Queue.offer(outgoing, chunk).pipe(Effect.asVoid));
        return Socket.make({
            reader: Effect.succeed({ pull, upgrade: Socket.SocketUpgradeError.unsupported }),
            writer: Effect.succeed({
                write,
                writeAll: (chunks) => Effect.forEach(chunks, write, { discard: true }),
            }),
        });
    };
    return [makeHalf(bToA, aToB), makeHalf(aToB, bToA), () => Effect.all([Queue.end(aToB), Queue.end(bToA)], { discard: true })] as const;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Duplex', () => {
    for (const [label, serialization] of [
        ['ndjson', RpcSerialization.layerNdjson],
        ['ndJsonRpc', RpcSerialization.layerNdJsonRpc({ controlMessages: true })],
        ['msgpack', Serialization.layerMsgpack()],
        ['contentLength', Serialization.layerContentLength({ controlMessages: true })],
        ['schemaBinary', RpcSerialization.layerSchemaBinary()],
    ] as const) {
        it.live(
            `supports simultaneous bidirectional RPC calls over ${label}`,
            Effect.fnUntraced(function* () {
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
    }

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

            const callFiber = yield* Effect.forkChild(Effect.exit(connection.client.greet({ name: 'silent' })));
            yield* TestClock.adjust(Duration.seconds(1));
            yield* TestClock.adjust(Duration.seconds(2));
            yield* connection.closed;
            const exit = yield* Fiber.join(callFiber);
            assert.isTrue(Exit.isFailure(exit));
            assert.isTrue(yield* Ref.get(timedOut));
        }, Effect.scoped),
    );

    it.live(
        'accepts TCP peers via Duplex.listen, runs onPeer, and closes peer when onPeer fails',
        Effect.fnUntraced(function* () {
            const received = yield* Deferred.make<string>();
            const serverHandlers = ServerRpcs.toLayer({ greet: ({ name }) => Effect.succeed(`tcp:${name}`) });
            const clientHandlers = ClientRpcs.toLayer({ notify: ({ text }) => Effect.succeed(`ack:${text}`) });
            const serverLayer = NodeSocketServer.layer({ port: 0, host: '127.0.0.1' });
            const serverCtx = yield* Layer.build(serverLayer);
            const { port } = yield* Schema.decodeUnknownEffect(Bound)(Context.get(serverCtx, SocketServer.SocketServer).address);

            const serverEnv = yield* Layer.build(Layer.mergeAll(serverHandlers, Serialization.layerMsgpack()));
            yield* Duplex.listen({
                local: ServerRpcs,
                remote: ClientRpcs,
                onPeer: (peer) =>
                    peer.client.notify({ text: 'welcome' }).pipe(
                        Effect.flatMap((reply) => Deferred.succeed(received, reply)),
                        Effect.asVoid,
                    ),
            }).pipe(Effect.provide(Context.merge(serverCtx, serverEnv)), Effect.forkScoped({ startImmediately: true }));

            const clientEnv = yield* Layer.build(Layer.mergeAll(NodeSocket.layerNet({ host: '127.0.0.1', port }), clientHandlers, Serialization.layerMsgpack()));
            const peer = yield* Duplex.dial({ local: ClientRpcs, remote: ServerRpcs }).pipe(Effect.provide(clientEnv));
            const [greeted, pushed] = yield* Effect.all([peer.client.greet({ name: 'duplex' }), Deferred.await(received)], { concurrency: 2 }).pipe(Effect.timeoutOrElse({ duration: '5 seconds', orElse: () => Effect.fail(new Cause.UnknownError(undefined, 'TCP duplex round-trip timed out')) }));
            assert.deepStrictEqual([greeted, pushed], ['tcp:duplex', 'ack:welcome']);
        }, Effect.scoped),
    );
});
