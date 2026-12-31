import { layerNet } from '@effect/platform-node/NodeSocket';
import { make, makeWebSocket } from '@effect/platform-node/NodeSocketServer';
import { assert, expect, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { Duplex } from '@rasm/rpc/transport/duplex';
import { Array, Context, Deferred, Effect, Exit, Fiber, Layer, Option, Predicate, Queue, Ref, Schedule, Scheduler, Schema, Scope, Stream } from 'effect';
import { NetAddress } from 'effect/net';
import { Rpc, RpcClient, RpcGroup, RpcSerialization } from 'effect/rpc';
import { Socket, SocketServer } from 'effect/socket';
import { TestClock, TestConsole } from 'effect/testing';
import { TestPeer } from '#/transport/test-peer';

// --- [TYPES] ---------------------------------------------------------------------------

const Catalog = RpcGroup.make(Rpc.make('find', { payload: { name: Schema.String }, success: Schema.String }), Rpc.make('wait'), Rpc.make('watch', { success: Schema.Int, stream: true }));
const Display = RpcGroup.make(Rpc.make('show', { payload: { text: Schema.String }, success: Schema.String }));

// --- [FIXTURES] ------------------------------------------------------------------------

const catalogHandlers = (watch: Stream.Stream<number> = Stream.empty) => Catalog.toLayer({ find: ({ name }) => Effect.succeed(`found ${name}`), wait: () => Effect.never, watch: () => watch });
const displayHandlers = Display.toLayer({ show: ({ text }) => Effect.succeed(`shown ${text}`) });

const catalog = Effect.fnUntraced(function* (end: Socket.InputTransformStream, watch?: Stream.Stream<number>) {
    const socket = yield* Socket.fromTransformStream(Effect.succeed(end));
    const { client, disconnect } = yield* Duplex.make({ local: Catalog, remote: Display, retryPolicy: Schedule.recurs(0) }).pipe(Effect.provideService(Socket.Socket, socket), Effect.provide(catalogHandlers(watch)));
    return { client, hangUp: Effect.andThen(Effect.scoped(socket.writer), disconnect()) };
});

const display = (end: Socket.InputTransformStream, options?: Pick<Parameters<typeof Duplex.make>[0], 'pingInterval' | 'pingTimeout' | 'onPingTimeout'>) =>
    Duplex.make({ local: Display, remote: Catalog, retryPolicy: Schedule.recurs(0), ...options }).pipe(Effect.provideServiceEffect(Socket.Socket, Socket.fromTransformStream(Effect.succeed(end))), Effect.provide(displayHandlers));

const displayRequest = (id = '153') => `{"_tag":"Request","id":"${id}","tag":"show","payload":{"text":"ready"},"headers":[]}`;

const rawEnd = ({ readable, writable }: ReturnType<typeof TestPeer.link>['far']) => {
    const writer = writable.getWriter();
    const reader = readable.getReader();
    return { send: (frame: string) => Effect.promise(() => writer.write(new TextEncoder().encode(frame))).pipe(Effect.forkScoped({ startImmediately: true })), receive: Effect.promise(() => reader.read()).pipe(Effect.flatMap(({ value }) => TestPeer.readJson(new TextDecoder().decode(value)))) };
};

const retryLink = Effect.gen(function* () {
    const first = TestPeer.link();
    const second = TestPeer.link();
    const ends = yield* Queue.unbounded<Socket.InputTransformStream>();
    yield* Queue.offerAll(ends, [first.near, second.near]);
    return { first: first.far, second: second.far, socket: yield* Socket.fromTransformStream(Queue.take(ends)) };
});

const serveRaw = Effect.fnUntraced(function* (options: Pick<Parameters<typeof Duplex.serve>[0], 'pingInterval'>, onConnection: (client: Effect.Success<ReturnType<typeof catalog>>['client']) => Effect.Effect<void>) {
    const server = yield* makeWebSocket({ port: 0, host: '127.0.0.1' });
    yield* Duplex.serve({ local: Catalog, remote: Display, ...options }, ({ client }) => onConnection(client)).pipe(Effect.provide(catalogHandlers()), Effect.provideService(SocketServer.SocketServer, server), Effect.forkScoped({ startImmediately: true }));
    return yield* TestPeer.open(NetAddress.formatUrlUnsafe(server.address, 'ws'));
});

// --- [TESTS] ---------------------------------------------------------------------------

// --- [CALLS]

it.effect.each([
    { format: 'NDJSON', serialization: RpcSerialization.layerNdjson },
    { format: 'binary', serialization: RpcSerialization.layerSchemaBinary() },
])(
    'both ends call each other at once over $format',
    Effect.fnUntraced(function* ({ serialization }) {
        const { near, far } = TestPeer.link();
        const [{ client }, { client: remoteDisplay }] = yield* Effect.all([display(near), catalog(far)]).pipe(Effect.provide(serialization));
        assert.deepStrictEqual(yield* Effect.all([client.find({ name: 'Ada' }), remoteDisplay.show({ text: 'ready' })], { concurrency: 2 }), ['found Ada', 'shown ready']);
    }),
);

it.effect(
    'a later call finishes while an earlier one waits',
    Effect.fnUntraced(function* () {
        const { near, far } = TestPeer.link();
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
        const { near, far } = TestPeer.link();
        const stopped = yield* Deferred.make<void>();
        const { client } = yield* display(near);
        yield* catalog(far, Stream.concat(Stream.make(1), Stream.never).pipe(Stream.ensuring(Deferred.succeed(stopped, undefined))));
        assert.deepStrictEqual(yield* client.watch().pipe(Stream.take(1), Stream.runCollect), [1]);
        yield* Deferred.await(stopped);
        assert.strictEqual(yield* client.find({ name: 'Ada' }), 'found Ada');
    }, Effect.provide(RpcSerialization.layerNdjson)),
);

it.effect(
    'answers the request that waits on its socket first, wherever the fiber making the connection yields',
    Effect.fnUntraced(
        function* () {
            const firstAnswered = Effect.fnUntraced(function* (operations: number) {
                const [incoming, outgoing] = yield* Effect.all([Queue.make<Uint8Array | string, Socket.SocketError>(), Queue.unbounded<unknown>()]);
                const write = (frame: unknown) => Effect.asVoid(Queue.offer(outgoing, frame));
                const socket = Socket.make({ reader: Effect.succeed({ pull: Queue.takeAll(incoming), upgrade: Socket.SocketUpgradeError.unsupported }), writer: Effect.succeed({ write, writeAll: write }) });
                yield* Queue.offer(incoming, `${displayRequest('early')}\n`);
                yield* Effect.yieldNow;
                yield* Effect.forEach(Array.range(0, operations), (step) => Effect.sync(() => step), { discard: true });
                yield* Duplex.make({ local: Display, remote: Catalog, retryPolicy: Schedule.recurs(0) }).pipe(Effect.provideService(Socket.Socket, socket));
                yield* Queue.offer(incoming, `${displayRequest('late')}\n`);
                return yield* Effect.flatMap(Queue.take(outgoing), TestPeer.readJson);
            }, Effect.scoped);
            const answers = yield* Effect.forEach(Array.range(0, 600), firstAnswered).pipe(Effect.provideService(Scheduler.MaxOpsBeforeYield, 600));
            assert.lengthOf(
                answers.filter((answer) => !Predicate.hasProperty(answer, 'requestId') || answer.requestId !== 'early'),
                0,
            );
        },
        Effect.provide([RpcSerialization.layerNdjson, displayHandlers]),
    ),
);

it.live(
    'serve hands on each TCP connection while answering its calls',
    Effect.fnUntraced(function* () {
        const shown = yield* Deferred.make<string>();
        const server = yield* make({ port: 0, host: '127.0.0.1' });
        assertTrue(NetAddress.isInetAddress(server.address));
        yield* Duplex.serve({ local: Catalog, remote: Display }, ({ client }) =>
            client.show({ text: 'ready' }).pipe(
                Effect.flatMap((reply) => Deferred.succeed(shown, reply)),
                Effect.asVoid,
            ),
        ).pipe(Effect.provide(catalogHandlers()), Effect.provideService(SocketServer.SocketServer, server), Effect.forkScoped({ startImmediately: true }));
        const { client } = yield* Duplex.make({ local: Display, remote: Catalog }).pipe(Effect.provide([layerNet({ host: '127.0.0.1', port: server.address.port }), displayHandlers]));
        assert.deepStrictEqual(yield* Effect.all([client.find({ name: 'Ada' }), Deferred.await(shown)], { concurrency: 2 }), ['found Ada', 'shown ready']);
    }, Effect.provide(RpcSerialization.layerNdjson)),
);

// --- [FRAMING]

it.effect.each(['not json', 'null', '7', '[1]', '{}', '{"_tag":"Unknown"}', '{"_tag":"Exit","requestId":"1"}', '{"_tag":"Chunk","requestId":"1","values":2}'])(
    'answers frame %s with a defect, then serves the next request',
    Effect.fnUntraced(function* (frame) {
        const { near, far } = TestPeer.link();
        yield* display(near);
        const { send, receive } = rawEnd(far);
        yield* send(`${frame}\n`);
        yield* send(`${displayRequest()}\n`);
        assert.propertyVal(yield* receive, '_tag', 'Defect');
        assert.deepStrictEqual(yield* receive, { _tag: 'Exit', requestId: '153', exit: { _tag: 'Success', value: 'shown ready' } });
    }, Effect.provide(RpcSerialization.layerNdjson)),
);

it.effect(
    'fails waiting calls after a frame that is no JSON, then keeps serving both ends',
    Effect.fnUntraced(function* () {
        const { near, far } = TestPeer.link();
        const { client } = yield* display(near);
        const { send, receive } = rawEnd(far);
        const waiting = yield* client.wait().pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
        const request = yield* receive;
        yield* send('not json');
        const { reason } = yield* Fiber.join(waiting);
        const defect = yield* receive;
        yield* send(displayRequest());
        const answers = [request, reason, defect, yield* receive];

        expect(answers).toMatchObject([{ _tag: 'Request', tag: 'wait' }, { _tag: 'RpcClientDefect' }, { _tag: 'Defect' }, { _tag: 'Exit', requestId: '153', exit: { _tag: 'Success', value: 'shown ready' } }]);
    }, Effect.provide(RpcSerialization.layerJson)),
);

it.live.each([
    { format: 'NDJSON', framing: 1, unlimited: RpcSerialization.layerNdjson, options: (limit: number) => RpcSerialization.layerNdjsonWith({ maxBufferSize: limit }) },
    { format: 'binary', framing: 2, unlimited: RpcSerialization.layerSchemaBinary(), options: (limit: number) => RpcSerialization.layerSchemaBinary({ maxFrameSize: limit }) },
])(
    'serve takes a $format frame of its limit, and closes with 1009 over one byte more, failing the call it held',
    Effect.fnUntraced(function* ({ framing, unlimited, options }) {
        const { encode } = Context.get(yield* Layer.build(unlimited), RpcSerialization.RpcSerialization).makeUnsafe();
        const ping = { _tag: 'Ping' };
        const ack = (length: number) => ({ _tag: 'Ack', requestId: 'x'.repeat(length) });
        const frame = (message: Parameters<typeof encode>[0]) => Option.getOrThrow(Option.fromUndefinedOr(encode(message)));
        const opening = frame(ping);
        const frameAtLimit = frame(ack(200));
        const secondPing = frame(ping);
        const frameOverLimit = frame(ack(201));
        assert.strictEqual(frameOverLimit.length, frameAtLimit.length + 1);
        const failureReason = yield* Deferred.make<string>();
        const { socket, received, closes } = yield* serveRaw({}, (client) =>
            client.show({ text: 'held' }).pipe(
                Effect.flip,
                Effect.flatMap(({ reason }) => Deferred.succeed(failureReason, reason._tag)),
                Effect.ignore,
            ),
        ).pipe(Effect.provide(options(frameAtLimit.length - framing)));
        [opening, frameAtLimit, secondPing].forEach((data) => socket.send(data));
        yield* Queue.takeN(received, 3);
        assert.strictEqual(yield* Queue.size(closes), 0);
        socket.send(frameOverLimit);
        assert.deepStrictEqual(yield* Queue.take(closes).pipe(Effect.timeoutOption('2 seconds')), Option.some(1009));
        assert.strictEqual(yield* Deferred.await(failureReason), 'SocketReadError');
        assert.include(yield* TestConsole.logLines, 'Error decoding RPC message');
    }, Effect.provide(TestConsole.layer)),
);

// --- [HEARTBEAT]

it.effect.each(TestPeer.silences)(
    'make over a silent connection with ping interval $pingInterval sends a $first first',
    Effect.fnUntraced(function* ({ pingInterval, first }) {
        const { near, far } = TestPeer.link();
        const { receive } = rawEnd(far);
        const { client } = yield* display(near, { pingInterval });
        yield* TestClock.adjust('1 minute');
        yield* client.wait().pipe(Effect.ignore, Effect.forkChild({ startImmediately: true }));
        assert.propertyVal(yield* receive, '_tag', first);
    }, Effect.provide(RpcSerialization.layerNdjson)),
);

it.effect.each(TestPeer.silences)(
    'serve over a silent connection with ping interval $pingInterval sends a $first first',
    Effect.fnUntraced(function* ({ pingInterval, first }) {
        const [connected, waited] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
        const { message } = yield* serveRaw({ pingInterval }, (client) => Deferred.succeed(connected, undefined).pipe(Effect.andThen(Deferred.await(waited)), Effect.andThen(client.show({ text: 'ready' })), Effect.ignore));
        yield* Deferred.await(connected);
        yield* TestClock.adjust('1 minute');
        yield* Deferred.succeed(waited, undefined);
        assert.propertyVal(yield* message, '_tag', first);
    }, Effect.provide(RpcSerialization.layerNdjson)),
);

it.effect(
    'closes when the other end answers no ping within the timeout',
    Effect.fnUntraced(function* () {
        const { near, far } = TestPeer.link();
        yield* Effect.promise((signal) => far.readable.pipeTo(new WritableStream(), { signal })).pipe(Effect.forkScoped);
        const silent = yield* Ref.make(false);
        const { client, closed } = yield* display(near, { pingInterval: '1 second', pingTimeout: '2 seconds', onPingTimeout: Ref.set(silent, true) });
        const waiting = yield* client.wait().pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
        yield* TestClock.adjust('2 seconds');
        assert.isUndefined(waiting.pollUnsafe());
        yield* TestClock.adjust('1 second');
        yield* closed;
        assert.strictEqual((yield* Fiber.join(waiting)).reason._tag, 'SocketReadError');
        assert.isTrue(yield* Ref.get(silent));
    }, Effect.provide(RpcSerialization.layerNdjson)),
);

// --- [LIFECYCLE]

it.effect(
    'fails a call that waits for a socket that never opens, and closes',
    Effect.fnUntraced(function* () {
        const openError = Socket.SocketOpenError.make({ kind: 'Unknown', cause: 'refused' });
        const socket = yield* Socket.SocketError.make({ reason: openError }).pipe(Effect.fail, Socket.fromTransformStream);
        const { client, closed } = yield* Duplex.make({ local: RpcGroup.make(), remote: Catalog, retryPolicy: Schedule.recurs(0) }).pipe(Effect.provideService(Socket.Socket, socket));
        assert.deepStrictEqual((yield* Effect.flip(client.wait())).reason, openError);
        yield* closed;
    }, Effect.provide(RpcSerialization.layerNdjson)),
);

it.effect(
    'fails waiting and later calls with the close of the other end',
    Effect.fnUntraced(function* () {
        const { near, far } = TestPeer.link();
        const { client, closed } = yield* display(near);
        const { hangUp } = yield* catalog(far);
        yield* client.find({ name: 'Ada' });
        const waiting = yield* client.wait().pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
        yield* hangUp;
        const expected = Socket.SocketCloseError.make({ code: 1000 });
        assert.deepStrictEqual([(yield* closed).reason, (yield* Fiber.join(waiting)).reason, (yield* Effect.flip(client.wait())).reason], [expected, expected, expected]);
    }, Effect.provide(RpcSerialization.layerNdjson)),
);

it.live(
    'closes while the other end reads none of its answer',
    Effect.fnUntraced(function* () {
        const blocked = Promise.withResolvers<void>();
        const { near, far } = TestPeer.link({
            size: () => {
                blocked.resolve();
                return 1;
            },
        });
        const connection = yield* Effect.flatMap(Effect.scope, Scope.fork);
        yield* display(near).pipe(Scope.provide(connection));
        yield* rawEnd(far).send(`${displayRequest()}\n`);
        yield* Effect.promise(() => blocked.promise);
        const closing = yield* Scope.close(connection, Exit.void).pipe(Effect.forkChild);
        assert.deepStrictEqual(yield* Fiber.await(closing).pipe(Effect.timeoutOption('2 seconds')), Option.some(Exit.void));
    }, Effect.provide(RpcSerialization.layerNdjson)),
);

it.effect(
    'interrupts the calls of the other end when its connection closes, and serves its next connection',
    Effect.fnUntraced(function* () {
        const { first, second, socket } = yield* retryLink;
        const [started, stopped] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
        const show = ({ text }: { readonly text: string }) =>
            text === 'hold'
                ? Deferred.succeed(started, undefined).pipe(
                      Effect.andThen(Effect.never),
                      Effect.onInterrupt(() => Deferred.succeed(stopped, undefined)),
                  )
                : Effect.succeed(`shown ${text}`);
        yield* Duplex.make({ local: Display, remote: Catalog, retryPolicy: Schedule.spaced('1 second') }).pipe(Effect.provide(Display.toLayer({ show })), Effect.provideService(Socket.Socket, socket));
        const { client, hangUp } = yield* catalog(first);
        yield* client.show({ text: 'hold' }).pipe(Effect.forkChild);
        yield* Deferred.await(started);
        yield* hangUp;
        yield* Deferred.await(stopped);
        const again = yield* catalog(second);
        yield* TestClock.adjust('1 second');
        assert.strictEqual(yield* again.client.show({ text: 'ready' }), 'shown ready');
    }, Effect.provide(RpcSerialization.layerNdjson)),
);

it.effect(
    'connects again after the retry delay when the other end closes, and runs the hooks of each connection',
    Effect.fnUntraced(function* () {
        const { first, second, socket } = yield* retryLink;
        const { hangUp } = yield* catalog(first);
        yield* catalog(second);
        const hooked = yield* Ref.make<readonly string[]>([]);
        const hook = (name: string) => Ref.update(hooked, Array.append(name));
        const { client } = yield* Duplex.make({ local: Display, remote: Catalog, retryPolicy: Schedule.spaced('1 second') }).pipe(
            Effect.provide(Display.toLayer({ show: () => Effect.die('unused') })),
            Effect.provideService(Socket.Socket, socket),
            Effect.provideService(RpcClient.ConnectionHooks, { onConnect: hook('connected'), onDisconnect: hook('disconnected') }),
        );
        yield* client.find({ name: 'Ada' });
        const waiting = yield* client.wait().pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
        yield* hangUp;
        yield* Fiber.join(waiting);
        yield* TestClock.adjust('999 millis');
        assert.strictEqual((yield* Effect.flip(client.wait())).reason._tag, 'SocketCloseError');
        yield* TestClock.adjust('1 millis');
        assert.strictEqual(yield* client.find({ name: 'Ada' }), 'found Ada');
        assert.deepStrictEqual(yield* Ref.get(hooked), ['connected', 'disconnected', 'connected']);
    }, Effect.provide(RpcSerialization.layerNdjson)),
);
