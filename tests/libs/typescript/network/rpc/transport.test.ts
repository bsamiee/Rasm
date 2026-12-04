import { once } from 'node:events';
import { createServer, request } from 'node:http';
import { layer as served } from '@effect/platform-node/NodeHttpServer';
import { assert, describe, it } from '@effect/vitest';
import { RpcError } from '@rasm/rpc/error';
import { Peer } from '@rasm/rpc/peer';
import { Subprocess } from '@rasm/rpc/subprocess';
import { Array, Cause, Context, Deferred, Duration, Effect, Exit, Fiber, flow, Layer, MutableRef, Number, Option, Predicate, Queue, Ref, Schedule, Schema, Scope, Sink, Stdio, Stream, Struct } from 'effect';
import { Headers, HttpRouter, HttpServer } from 'effect/http';
import { ChildProcessSpawner } from 'effect/process';
import { Rpc, RpcClient, RpcGroup, RpcSerialization } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { TestClock } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ORIGIN = 'http://suite.test';
const PATH = '/link';
const REDIAL = Duration.millis(1);
const ROUND_TRIPS = 5;
const ENCODER = new TextEncoder();

// --- [MODELS] --------------------------------------------------------------------------

class Identity extends Schema.Opaque<Identity>()(Schema.Struct({ name: Schema.String, instance: Schema.String })) {}
const Asked = RpcGroup.make(Rpc.make('instance', { success: Schema.String }), Rpc.make('notices', { success: Schema.String, stream: true }), Rpc.make('crash'));
const Unserved = RpcGroup.make(Rpc.make('other', { success: Schema.String }));
const Bound = Schema.Struct({ port: Schema.Int });
const Closed = Schema.Tuple([Schema.Struct({ code: Schema.Int })]);
const RequestFrame = Schema.Struct({ _tag: Schema.Literal('Request'), id: Schema.Union([Schema.String, Schema.Finite]) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const linked = Peer.listen(Asked, { path: PATH, origin: ORIGIN, peer: Identity, key: Struct.get('name') }).pipe(Effect.provide(RpcSerialization.layerJson));
const listening = Effect.fnUntraced(function* (port: number, serialization: Layer.Layer<RpcSerialization.RpcSerialization> = RpcSerialization.layerJson) {
    const ready = yield* Deferred.make<Effect.Success<typeof linked>>();
    const listener = Peer.listen(Asked, { path: PATH, origin: ORIGIN, peer: Identity, key: Struct.get('name') }).pipe(Effect.provide(serialization));
    const routes = Layer.effectDiscard(Effect.flatMap(listener, (links) => Deferred.succeed(ready, links)));
    const services = yield* Layer.build(Layer.provideMerge(HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }), served(createServer, { port })));
    const bound = yield* Schema.decodeUnknownEffect(Bound)(Context.get(services, HttpServer.HttpServer).address);
    return { links: yield* Deferred.await(ready), port: bound.port };
});
const dialing = Effect.fnUntraced(function* (
    port: number,
    instance: string,
    {
        identity = Effect.succeed({ name: 'extension', instance }),
        host = '127.0.0.1',
        serialization = RpcSerialization.layerJson,
    }: {
        readonly identity?: Effect.Effect<Identity, Cause.UnknownError>;
        readonly host?: string;
        readonly serialization?: Layer.Layer<RpcSerialization.RpcSerialization>;
    } = {},
) {
    const [dials, read, opened, notices, closes] = [yield* Ref.make(0), yield* Deferred.make<void>(), yield* Deferred.make<void>(), yield* Queue.unbounded<string>(), MutableRef.make<readonly Promise<unknown>[]>([])];
    const sockets = Layer.succeed(Socket.WebSocketConstructor)((url) => {
        const socket = new globalThis.WebSocket(url, { headers: { origin: ORIGIN } });
        MutableRef.update(closes, Array.append(once(socket, 'close')));
        return socket;
    });
    const peer = Ref.update(dials, Number.increment).pipe(Effect.andThen(Deferred.succeed(read, undefined)), Effect.andThen(identity));
    const handlers = Asked.toLayer({ instance: () => Effect.succeed(instance), notices: () => Rpc.fork(Deferred.succeed(opened, undefined).pipe(Effect.as(Stream.fromQueue(notices)), Stream.unwrap)), crash: () => Effect.die('handler died') });
    yield* Layer.build(Peer.dial(Asked, { url: new URL(PATH, `ws://${host}:${port}`), redial: REDIAL, peer, concurrency: 1 }).pipe(Layer.provide([handlers, sockets, serialization])));
    const closed = Effect.promise(() => Promise.all(MutableRef.get(closes))).pipe(Effect.flatMap(Effect.forEach((event) => Schema.decodeUnknownEffect(Closed)(event))), Effect.map(Array.map(([{ code }]) => code)));
    return { dials: Ref.get(dials), read: Deferred.await(read), opened: Deferred.await(opened), notices, closed };
});
const upgraded = (port: number, origin: Readonly<Record<string, string>>) =>
    Effect.callback<number | undefined>((resume) => {
        const handshake = { connection: 'Upgrade', upgrade: 'websocket', 'sec-websocket-version': '13', 'sec-websocket-key': 'dGhlIHNhbXBsZSBub25jZQ==', ...origin };
        const sent = request({ host: '127.0.0.1', port, path: `${PATH}?name=extension&instance=probe`, headers: handshake });
        sent.once('response', (response) => resume(Effect.succeed(response.resume().statusCode)));
        sent.once('upgrade', (response, socket) => resume(Effect.sync(() => socket.destroy()).pipe(Effect.as(response.statusCode))));
        sent.once('error', (cause) => resume(Effect.die(cause)));
        sent.end();
        return Effect.sync(() => sent.destroy());
    }).pipe(Effect.timeoutOrElse({ duration: '5 seconds', orElse: () => Effect.fail(new Cause.UnknownError(origin, 'the WebSocket upgrade drew no answer within 5 seconds')) }));
const firstPeer = (links: Pick<Effect.Success<typeof linked>, 'peers'>) => links.peers.pipe(Effect.flatMap(flow(Array.head, Effect.fromOption)));
const asked = (links: Pick<Effect.Success<typeof linked>, 'peers'>) => firstPeer(links).pipe(Effect.flatMap(({ client }) => client.instance()));
const answering = (links: Pick<Effect.Success<typeof linked>, 'peers' | 'changes'>, instance: string) =>
    links.changes.pipe(
        Stream.mapEffect(() => Effect.option(asked(links))),
        Stream.filter(Option.contains(instance)),
        Stream.runHead,
        Effect.timeoutOrElse({ duration: '5 seconds', orElse: () => Effect.fail(new Cause.UnknownError(instance, `peer ${instance} never answered over the link within 5 seconds`)) }),
    );
const encodeFrame = (frame: unknown) => {
    const encoded = RpcSerialization.ndjson.makeUnsafe().encode(frame);
    return Predicate.isString(encoded) ? ENCODER.encode(encoded) : (encoded ?? new Uint8Array());
};
const makeResponder = (answer: (n: number) => string) =>
    Effect.gen(function* () {
        const [spawns, killFirst] = yield* Effect.all([Ref.make(0), Deferred.make<void>()]);
        const spawn = Effect.gen(function* () {
            const count = yield* Ref.updateAndGet(spawns, Number.increment);
            const [stdout, exit] = yield* Effect.all([Queue.unbounded<Uint8Array, Cause.Done>(), Deferred.make<ChildProcessSpawner.ExitCode>()]);
            if (count === 1) {
                yield* Deferred.await(killFirst).pipe(Effect.andThen(Deferred.succeed(exit, ChildProcessSpawner.ExitCode(1))), Effect.andThen(Queue.end(stdout)), Effect.forkScoped);
            }
            const parser = RpcSerialization.ndjson.makeUnsafe();
            const stdin = Sink.forEach<Uint8Array>((bytes) =>
                Effect.forEach(
                    parser.decode(bytes),
                    Effect.fnUntraced(function* (frame) {
                        const decoded = Schema.decodeUnknownOption(RequestFrame)(frame);
                        if (Option.isNone(decoded)) {
                            return;
                        }
                        yield* Queue.offer(stdout, encodeFrame({ _tag: 'Exit', requestId: decoded.value.id, exit: { _tag: 'Success', value: answer(count) } }));
                    }),
                    { discard: true },
                ),
            );
            return { stdin, stdout: Stream.fromQueue(stdout), exitCode: Deferred.await(exit) };
        });
        return { spawns: Ref.get(spawns), spawn, crashFirst: Deferred.succeed(killFirst, undefined) };
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Peer', () => {
    it.live(
        'closes the socket of a peer a newer peer of its key replaces with private code 4000, and the replaced peer dials no more',
        Effect.fnUntraced(function* () {
            const { links, port } = yield* listening(0);
            const first = yield* dialing(port, 'first');
            yield* answering(links, 'first');
            const second = yield* dialing(port, 'second');
            yield* answering(links, 'second');
            const codes = yield* Effect.timeoutOrElse(first.closed, { duration: '5 seconds', orElse: () => Effect.fail(new Cause.UnknownError(undefined, 'socket of the replaced peer stays open')) });
            const answers = yield* Effect.forEach(Array.range(1, ROUND_TRIPS), () => asked(links));
            assert.deepStrictEqual([codes, answers, yield* first.dials, yield* second.dials, Array.map(yield* links.peers, Struct.get('identity'))], [[4000], Array.replicate('second', ROUND_TRIPS), 1, 1, [{ name: 'extension', instance: 'second' }]]);
        }),
    );

    it.live(
        'dials again, reading its identity again, after its server closes and another listens on the port',
        Effect.fnUntraced(function* () {
            const first = yield* Effect.flatMap(Effect.scope, Scope.fork);
            const { links, port } = yield* Scope.provide(listening(0), first);
            const peer = yield* dialing(port, 'kept');
            yield* answering(links, 'kept');
            yield* Scope.close(first, Exit.void);
            const second = yield* listening(port);
            const answered = yield* answering(second.links, 'kept');
            assert.deepStrictEqual([answered, Number.isGreaterThan(yield* peer.dials, 1)], [Option.some(Option.some('kept')), true]);
        }),
    );

    it.live(
        'refuses a WebSocket upgrade from a foreign or absent origin with 403, and upgrades one from its own origin',
        Effect.fnUntraced(function* () {
            const { port } = yield* listening(0);
            const statuses = yield* Effect.all({ foreign: upgraded(port, { origin: 'http://foreign.test' }), absent: upgraded(port, {}), own: upgraded(port, { origin: ORIGIN }) });
            assert.deepStrictEqual(statuses, { foreign: 403, absent: 403, own: 101 });
        }),
    );

    it.live(
        'keeps a notice stream of a peer open when another call on that peer dies',
        Effect.fnUntraced(function* () {
            const { links, port } = yield* listening(0);
            const peer = yield* dialing(port, 'notified');
            yield* answering(links, 'notified');
            const { client } = yield* firstPeer(links);
            const heard = yield* client.notices().pipe(Stream.take(1), Stream.runCollect, Effect.forkScoped);
            yield* Effect.timeoutOrElse(peer.opened, { duration: '5 seconds', orElse: () => Effect.fail(new Cause.UnknownError(undefined, 'the notice stream never opened on the dialing peer')) });
            const died = yield* Effect.exit(client.crash());
            yield* Queue.offer(peer.notices, 'after');
            const notices = yield* Effect.timeoutOrElse(Fiber.join(heard), { duration: '5 seconds', orElse: () => Effect.fail(new Cause.UnknownError(undefined, 'the notice offered after the dead call never arrived')) });
            assert.deepStrictEqual([Exit.isFailure(died) && Cause.hasDies(died.cause), notices], [true, ['after']]);
        }),
    );

    it.effect(
        'reads a failing peer identity once and dials no more',
        Effect.fnUntraced(function* () {
            const peer = yield* dialing(1, 'broken', { identity: Effect.fail(new Cause.UnknownError(undefined, 'host module absent')) });
            yield* peer.read;
            yield* TestClock.adjust(Duration.times(REDIAL, 1000));
            assert.strictEqual(yield* peer.dials, 1);
        }),
    );

    it.live(
        'dials a DNS hostname, exposes advertised requests and get lookup, and removes the peer on disconnect',
        Effect.fnUntraced(function* () {
            const { links, port } = yield* listening(0);
            yield* dialing(port, 'dns', { host: 'localhost' });
            yield* answering(links, 'dns');
            const found = yield* links.get('extension');
            const session = yield* Effect.fromOption(found);
            const inspected = [session.key, session.requests, session.serves(Asked), Peer.serves(Unserved)(session)];
            yield* session.disconnect();
            yield* links.changes.pipe(Stream.filter(Array.isArrayEmpty), Stream.runHead, Effect.timeoutOrElse({ duration: '5 seconds', orElse: () => Effect.fail(new Cause.UnknownError(undefined, 'disconnected peer remained registered')) }));
            assert.deepStrictEqual([inspected, yield* links.get('extension')], [['extension', new Set(['instance', 'notices', 'crash']), true, false], Option.none()]);
        }),
    );

    it.live(
        'serves RPC calls over binary Schema serialization',
        Effect.fnUntraced(function* () {
            const binary = RpcSerialization.layerSchemaBinary();
            const { links, port } = yield* listening(0, binary);
            yield* dialing(port, 'binary', { serialization: binary });
            const answered = yield* answering(links, 'binary');
            assert.deepStrictEqual(answered, Option.some(Option.some('binary')));
        }),
    );

    it.live(
        'accepts anonymous peers with no origin check or identity codec',
        Effect.fnUntraced(function* () {
            const anon = Peer.listen(Asked, { path: PATH }).pipe(Effect.provide(RpcSerialization.layerJson));
            const ready = yield* Deferred.make<Effect.Success<typeof anon>>();
            const routes = Layer.effectDiscard(Effect.flatMap(anon, (links) => Deferred.succeed(ready, links)));
            const services = yield* Layer.build(Layer.provideMerge(HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }), served(createServer, { port: 0 })));
            const [{ port }, links] = yield* Effect.all([Schema.decodeUnknownEffect(Bound)(Context.get(services, HttpServer.HttpServer).address), Deferred.await(ready)]);
            const handlers = Asked.toLayer({ instance: () => Effect.succeed('anon'), notices: () => Stream.empty, crash: () => Effect.void });
            yield* Layer.build(Peer.dial(Asked, { url: new URL(PATH, `ws://127.0.0.1:${port}`), redial: REDIAL }).pipe(Layer.provide([handlers, Socket.layerWebSocketConstructorGlobal, RpcSerialization.layerJson])));
            yield* answering(links, 'anon');
            const [session] = yield* links.peers;
            assert.deepStrictEqual([session?.identity, typeof session?.key, yield* asked(links)], [undefined, 'string', 'anon']);
        }),
    );

    it.live(
        'rejects unauthorized WebSocket upgrades before handshake with RpcError status and runs onConnect RPC calls without deadlocking',
        Effect.fnUntraced(function* () {
            const greeted = yield* Deferred.make<string>();
            const ready = yield* Deferred.make<Effect.Success<typeof linked>>();
            const listener = Peer.listen(Asked, {
                path: PATH,
                origin: ORIGIN,
                peer: Identity,
                key: Struct.get('name'),
                authorize: (req) => (Option.contains(Headers.get(req.headers, 'x-token'), 'valid') ? Effect.void : RpcError.of({ _tag: 'Unauthorized', detail: 'bad token' }, PATH)()),
                onConnect: (peer) =>
                    peer.client.instance().pipe(
                        Effect.flatMap((value) => Deferred.succeed(greeted, value)),
                        Effect.asVoid,
                    ),
            }).pipe(Effect.provide(RpcSerialization.layerJson));
            const routes = Layer.effectDiscard(Effect.flatMap(listener, (links) => Deferred.succeed(ready, links)));
            const services = yield* Layer.build(Layer.provideMerge(HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }), served(createServer, { port: 0 })));
            const [{ port }, links] = yield* Effect.all([Schema.decodeUnknownEffect(Bound)(Context.get(services, HttpServer.HttpServer).address), Deferred.await(ready)]);

            const denied = yield* upgraded(port, { origin: ORIGIN, 'x-token': 'wrong' });
            assert.strictEqual(denied, 401);

            const timedOut = yield* Effect.flip(links.waitFor((peer) => peer.key === 'extension', Duration.millis(20)));
            assert.strictEqual(timedOut._tag, 'RpcError');
            assert.strictEqual(timedOut.reason._tag, 'DeadlineExceeded');

            const sockets = Layer.succeed(Socket.WebSocketConstructor)((url) => new globalThis.WebSocket(url, { headers: { origin: ORIGIN, 'x-token': 'valid' } }));
            const handlers = Asked.toLayer({ instance: () => Effect.succeed('authed'), notices: () => Stream.empty, crash: () => Effect.void });
            yield* Layer.build(Peer.dial(Asked, { url: new URL(PATH, `ws://127.0.0.1:${port}`), redial: Schedule.spaced(REDIAL), peer: Effect.succeed({ name: 'extension', instance: 'authed' }) }).pipe(Layer.provide([handlers, sockets, RpcSerialization.layerJson])));

            const matched = yield* links.waitFor((peer) => peer.key === 'extension', Duration.seconds(5));
            const hookResult = yield* Deferred.await(greeted);
            assert.deepStrictEqual([matched.identity.instance, hookResult], ['authed', 'authed']);
        }),
    );
});

describe('Subprocess', () => {
    it.live(
        'completes RPC calls over subprocess stdio',
        Effect.fnUntraced(function* () {
            const { spawn, spawns } = yield* makeResponder(() => 'stdio');
            const protocol = yield* Layer.build(Subprocess.layerProtocol(spawn).pipe(Layer.provide(RpcSerialization.layerNdjson)));
            const client = yield* RpcClient.make(Asked).pipe(Effect.provide(protocol));
            assert.deepStrictEqual([yield* client.instance(), yield* spawns], ['stdio', 1]);
        }, Effect.scoped),
    );

    it.live(
        'stops with SocketOpenError and does not respawn when the child exits before answering',
        Effect.fnUntraced(function* () {
            const spawns = yield* Ref.make(0);
            const spawn = Ref.update(spawns, Number.increment).pipe(Effect.as({ stdin: Sink.drain, stdout: Stream.empty, exitCode: Effect.succeed(ChildProcessSpawner.ExitCode(1)) }));
            const protocol = yield* Layer.build(Subprocess.layerProtocol(spawn).pipe(Layer.provide(RpcSerialization.layerNdjson)));
            const client = yield* RpcClient.make(Asked).pipe(Effect.provide(protocol));
            const failed = yield* Effect.flip(client.instance());
            assert.deepStrictEqual([Schema.is(Socket.SocketOpenError)(failed.reason), yield* Ref.get(spawns)], [true, 1]);
        }, Effect.scoped),
    );

    it.live(
        'respawns after a post-answer crash and serves the next call',
        Effect.fnUntraced(function* () {
            const { spawn, spawns, crashFirst } = yield* makeResponder((count) => `spawn-${count}`);
            const protocol = yield* Layer.build(Subprocess.layerProtocol(spawn).pipe(Layer.provide(RpcSerialization.layerNdjson)));
            const client = yield* RpcClient.make(Asked).pipe(Effect.provide(protocol));
            const first = yield* client.instance();
            yield* crashFirst;
            const second = yield* client.instance().pipe(Effect.retry({ times: 20, schedule: Schedule.spaced('20 millis') }));
            assert.deepStrictEqual([first, second, yield* spawns], ['spawn-1', 'spawn-2', 2]);
        }, Effect.scoped),
    );

    it.live(
        'captures bounded stderr crash tail, invokes onStderr, and closes Subprocess.stdio cleanly on stdin EOF',
        Effect.fnUntraced(function* () {
            const seenStderr = yield* Ref.make('');
            const spawn = Effect.succeed({
                stdin: Sink.drain,
                stdout: Stream.empty,
                stderr: Stream.make(ENCODER.encode('fatal: boom')),
                exitCode: Effect.succeed(ChildProcessSpawner.ExitCode(2)),
            });
            const sock = yield* Subprocess.socket(spawn, {
                stderrTailBytes: 1024,
                onStderr: (chunk) => Ref.update(seenStderr, (prev) => prev + new TextDecoder().decode(chunk)),
            });
            const reader = yield* sock.reader;
            const failed = yield* Effect.flip(reader.pull);
            assert.strictEqual(failed.reason._tag, 'SocketCloseError');
            assert.isTrue(failed.reason._tag === 'SocketCloseError' && (failed.reason.closeReason ?? '').includes('fatal: boom'));
            assert.strictEqual(yield* Ref.get(seenStderr), 'fatal: boom');

            const stdioSocket = yield* Subprocess.stdio.pipe(Effect.provide(Stdio.layerTest({ stdin: Stream.empty })));
            const stdioReader = yield* stdioSocket.reader;
            const eof = yield* Effect.flip(stdioReader.pull);
            assert.strictEqual(eof.reason._tag, 'SocketCloseError');
        }, Effect.scoped),
    );
});
