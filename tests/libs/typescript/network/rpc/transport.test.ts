import { once } from 'node:events';
import { createServer, request } from 'node:http';
import { layer } from '@effect/platform-node/NodeHttpServer';
import { assert, describe, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { OriginPolicy } from '@rasm/http/policy/origin';
import { RpcError } from '@rasm/rpc/errors';
import { Peer } from '@rasm/rpc/transport/peer';
import { Subprocess } from '@rasm/rpc/transport/subprocess';
import { Array, Cause, Clock, Context, Deferred, Duration, Effect, Exit, Fiber, Function, flow, Layer, MutableRef, Number, Option, PlatformError, Predicate, Queue, Ref, Schedule, Schema, Scope, Sink, Stdio, Stream, Struct } from 'effect';
import { Headers, HttpRouter, HttpServer, ProblemDetails } from 'effect/http';
import { NetAddress } from 'effect/net';
import { ChildProcessSpawner } from 'effect/process';
import { Rpc, RpcClient, RpcGroup, RpcSerialization } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { TestClock } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ORIGIN = 'http://suite.test';
const PATH = '/link';
const REDIAL = Duration.millis(1);
const ROUND_TRIPS = 5;

// --- [MODELS] --------------------------------------------------------------------------

class Identity extends Schema.Opaque<Identity>()(Schema.Struct({ name: Schema.String, instance: Schema.String })) {}
const Asked = RpcGroup.make(Rpc.make('instance', { success: Schema.String }), Rpc.make('notices', { success: Schema.String, stream: true }), Rpc.make('crash'));
const Unserved = RpcGroup.make(Rpc.make('other', { success: Schema.String }));
const Closed = Schema.Tuple([Schema.Struct({ code: Schema.Int })]);
const RequestFrame = Schema.TaggedStruct('Request', { id: Schema.Union([Schema.String, Schema.Finite]) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const linked = Peer.listen(Asked, { path: PATH, origin: OriginPolicy.make({ trustedOrigins: [ORIGIN] }), peer: Identity, key: Struct.get('name') });
const listening = Effect.fnUntraced(function* <A, R>(listener: Effect.Effect<A, never, R>, serialization = RpcSerialization.layerJson) {
    const ready = yield* Deferred.make<A>();
    const routes = listener.pipe(
        Effect.provide(serialization),
        Effect.flatMap((links) => Deferred.succeed(ready, links)),
        Layer.effectDiscard,
    );
    const services = yield* HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layer(createServer, { port: 0 })), Layer.build);
    const { address } = Context.get(services, HttpServer.HttpServer);
    assertTrue(NetAddress.isInetAddress(address), 'the peer listener must bind to an IP address');
    return { links: yield* Deferred.await(ready), port: address.port };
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
    const dials = yield* Ref.make(0);
    const read = yield* Deferred.make<void>();
    const opened = yield* Deferred.make<void>();
    const notices = yield* Queue.unbounded<string>();
    const closes = MutableRef.make<readonly Promise<unknown>[]>([]);
    const sockets = Layer.succeed(Socket.WebSocketConstructor)((url) => {
        const socket = new globalThis.WebSocket(url, { headers: { origin: ORIGIN } });
        MutableRef.update(closes, Array.append(once(socket, 'close')));
        return socket;
    });
    const peer = Ref.update(dials, Number.increment).pipe(Effect.andThen(Deferred.succeed(read, undefined)), Effect.andThen(identity));
    const handlers = Asked.toLayer({ instance: () => Effect.succeed(instance), notices: () => Deferred.succeed(opened, undefined).pipe(Effect.as(Stream.fromQueue(notices)), Stream.unwrap, Rpc.fork), crash: () => Effect.die('handler died') });
    yield* Layer.build(Peer.dial(Asked, { url: new URL(PATH, `ws://${host}:${port}`), redial: REDIAL, peer, concurrency: 1 }).pipe(Layer.provide([handlers, sockets, serialization])));
    const closed = Effect.suspend(() => Effect.forEach(closes.current, (close) => Effect.promise(Function.constant(close)).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Closed))), { concurrency: 'unbounded' })).pipe(Effect.map(Array.map(([{ code }]) => code)));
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
const makeResponder = Effect.fnUntraced(function* (answer: (n: number) => string) {
    const [spawns, killFirst, restarted] = yield* Effect.all([Ref.make(0), Deferred.make<void>(), Deferred.make<void>()]);
    const spawn = Effect.gen(function* () {
        const count = yield* Ref.updateAndGet(spawns, Number.increment);
        const [requests, exit] = yield* Effect.all([Queue.unbounded<unknown, Cause.Done>(), Deferred.make<ChildProcessSpawner.ExitCode>()]);
        if (count === 1) {
            yield* Deferred.await(killFirst).pipe(Effect.andThen(Deferred.succeed(exit, ChildProcessSpawner.ExitCode(1))), Effect.andThen(Queue.end(requests)), Effect.forkScoped);
        }
        const parser = RpcSerialization.ndjson.makeUnsafe();
        if (count === 2) {
            yield* Deferred.succeed(restarted, undefined);
        }
        return {
            stdin: Sink.forEach((bytes: Uint8Array) => Queue.offerAll(requests, parser.decode(bytes))),
            stdout: Stream.fromQueue(requests).pipe(
                Stream.filterMap(Schema.decodeUnknownResult(RequestFrame)),
                Stream.map(({ id }) => parser.encode({ _tag: 'Exit', requestId: id, exit: { _tag: 'Success', value: answer(count) } })),
                Stream.filter(Predicate.isString),
                Stream.encodeText,
            ),
            exitCode: Deferred.await(exit),
        };
    });
    return { spawns: Ref.get(spawns), spawn, crashFirst: Deferred.succeed(killFirst, undefined), restarted: Deferred.await(restarted) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Peer.listen, () => {
    it.live(
        'closes the socket of a peer a newer peer of its key replaces with private code 4000, and the replaced peer dials no more',
        Effect.fnUntraced(function* () {
            const { links, port } = yield* listening(linked);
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
        'refuses a WebSocket upgrade from a foreign or absent origin with 403, and upgrades one from its own origin',
        Effect.fnUntraced(function* () {
            const { port } = yield* listening(linked);
            const statuses = yield* Effect.all({ foreign: upgraded(port, { origin: 'http://foreign.test' }), absent: upgraded(port, {}), own: upgraded(port, { origin: ORIGIN }) });
            assert.deepStrictEqual(statuses, { foreign: 403, absent: 403, own: 101 });
        }),
    );

    it.live(
        'keeps a notice stream of a peer open when another call on that peer dies',
        Effect.fnUntraced(function* () {
            const { links, port } = yield* listening(linked);
            const peer = yield* dialing(port, 'notified');
            yield* answering(links, 'notified');
            const { client } = yield* firstPeer(links);
            const heard = yield* client.notices().pipe(Stream.take(1), Stream.runCollect, Effect.forkScoped);
            yield* Effect.timeoutOrElse(peer.opened, { duration: '5 seconds', orElse: () => Effect.fail(new Cause.UnknownError(undefined, 'the notice stream never opened on the dialing peer')) });
            const died = yield* Effect.exit(client.crash());
            yield* Queue.offer(peer.notices, 'after');
            const notices = yield* heard.pipe(Fiber.join, Effect.timeoutOrElse({ duration: '5 seconds', orElse: () => Effect.fail(new Cause.UnknownError(undefined, 'the notice offered after the dead call never arrived')) }));
            assert.deepStrictEqual([Exit.isFailure(died) && Cause.hasDies(died.cause), notices], [true, ['after']]);
        }),
    );

    it.live(
        'dials a DNS hostname, exposes advertised requests and get lookup, and removes the peer on disconnect',
        Effect.fnUntraced(function* () {
            const { links, port } = yield* listening(linked);
            yield* dialing(port, 'dns', { host: 'localhost' });
            yield* answering(links, 'dns');
            const found = yield* links.get('extension');
            const session = yield* Effect.fromOption(found);
            const inspected = [session.key, session.requests, session.serves(Asked), Peer.serves(Unserved)(session)];
            yield* session.disconnect();
            yield* links.changes.pipe(Stream.filter(Array.isReadonlyArrayEmpty), Stream.runHead, Effect.timeoutOrElse({ duration: '5 seconds', orElse: () => Effect.fail(new Cause.UnknownError(undefined, 'disconnected peer remained registered')) }));
            assert.deepStrictEqual([inspected, yield* links.get('extension')], [['extension', new Set(['instance', 'notices', 'crash']), true, false], Option.none()]);
        }),
    );

    it.live(
        'serves RPC calls over binary Schema serialization',
        Effect.fnUntraced(function* () {
            const binary = RpcSerialization.layerSchemaBinary();
            const { links, port } = yield* listening(linked, binary);
            yield* dialing(port, 'binary', { serialization: binary });
            const answered = yield* answering(links, 'binary');
            assert.deepStrictEqual(answered, Option.some(Option.some('binary')));
        }),
    );

    it.live(
        'accepts anonymous peers with no origin check or identity codec',
        Effect.fnUntraced(function* () {
            const { links, port } = yield* listening(Peer.listen(Asked, { path: PATH }));
            const handlers = Asked.toLayer({ instance: () => Effect.succeed('anon'), notices: () => Stream.empty, crash: () => Effect.void });
            yield* Layer.build(Peer.dial(Asked, { url: new URL(PATH, `ws://127.0.0.1:${port}`), redial: REDIAL }).pipe(Layer.provide([handlers, Socket.layerWebSocketConstructorGlobal, RpcSerialization.layerJson])));
            const session = yield* links.waitFor(Function.constTrue, '5 seconds');
            assert.deepStrictEqual([session.identity, typeof session.key, yield* session.client.instance()], [undefined, 'string', 'anon']);
        }),
    );

    it.live(
        'rejects unauthorized WebSocket upgrades before handshake with RpcError status and runs onConnect RPC calls without deadlocking',
        Effect.fnUntraced(function* () {
            const greeted = yield* Deferred.make<string>();
            const listener = Peer.listen(Asked, {
                path: PATH,
                origin: OriginPolicy.make({ trustedOrigins: [ORIGIN] }),
                peer: Identity,
                key: Struct.get('name'),
                authorize: (req) => (Option.contains(Headers.get(req.headers, 'x-token'), 'valid') ? Effect.void : RpcError.of({ _tag: 'Unauthorized', detail: 'bad token' }, PATH)).pipe(Effect.asVoid),
                onConnect: (peer) =>
                    peer.client.instance().pipe(
                        Effect.flatMap((value) => Deferred.succeed(greeted, value)),
                        Effect.asVoid,
                    ),
            });
            const { links, port } = yield* listening(listener);

            const denied = yield* upgraded(port, { origin: ORIGIN, 'x-token': 'wrong' });
            assert.strictEqual(denied, 401);

            assert.deepStrictEqual(yield* links.peers, []);

            const sockets = Layer.succeed(Socket.WebSocketConstructor)((url) => new globalThis.WebSocket(url, { headers: { origin: ORIGIN, 'x-token': 'valid' } }));
            const handlers = Asked.toLayer({ instance: () => Effect.succeed('authed'), notices: () => Stream.empty, crash: () => Effect.void });
            yield* Layer.build(Peer.dial(Asked, { url: new URL(PATH, `ws://127.0.0.1:${port}`), redial: Schedule.spaced(REDIAL), peer: Effect.succeed({ name: 'extension', instance: 'authed' }) }).pipe(Layer.provide([handlers, sockets, RpcSerialization.layerJson])));

            const matched = yield* links.waitFor((peer) => peer.key === 'extension', Duration.seconds(5));
            const hookResult = yield* Deferred.await(greeted);
            assert.deepStrictEqual([matched.identity.instance, hookResult], ['authed', 'authed']);
        }),
    );

    it.effect(
        'waitFor expires at its requested deadline for an absent peer',
        Effect.fnUntraced(function* () {
            const listener = yield* Deferred.make<Effect.Success<typeof linked>>();
            const routes = linked.pipe(
                Effect.tap((links) => Deferred.succeed(listener, links)),
                Layer.effectDiscard,
                Layer.provide(RpcSerialization.layerJson),
            );
            const web = HttpRouter.toWebHandler(routes);
            yield* Effect.acquireRelease(Effect.promise(web.ready), () => Effect.promise(web.dispose));
            const links = yield* Deferred.await(listener);
            const wait = yield* links.waitFor(({ key }) => key === 'extension', '2 seconds').pipe(Effect.flip, Effect.forkChild);
            yield* TestClock.adjust('1999 millis');
            assert.isUndefined(wait.pollUnsafe());
            yield* TestClock.adjust('1 millis');
            assert.deepStrictEqual([(yield* Fiber.join(wait)).reason, yield* Clock.currentTimeMillis], [{ _tag: 'DeadlineExceeded', duration: Duration.seconds(2) }, 2000]);
        }),
    );

    it.effect.each([
        { reason: { _tag: 'Unauthorized', detail: 'bad token' } as const, status: 401, retryAfter: null },
        { reason: { _tag: 'Forbidden', detail: 'missing scope' } as const, status: 403, retryAfter: null },
        { reason: { _tag: 'NotFound', resource: 'doc/1' } as const, status: 404, retryAfter: null },
        { reason: { _tag: 'InvalidArgument', detail: 'negative limit' } as const, status: 400, retryAfter: null },
        { reason: { _tag: 'DeadlineExceeded', duration: Duration.seconds(5) } as const, status: 504, retryAfter: null },
        { reason: { _tag: 'RateLimited', retryAfter: Duration.seconds(15) } as const, status: 429, retryAfter: '15' },
        { reason: { _tag: 'RateLimited', retryAfter: Duration.infinity } as const, status: 429, retryAfter: null },
        { reason: { _tag: 'Unavailable', detail: 'circuit open', retryAfter: Duration.seconds(4) } as const, status: 503, retryAfter: '4' },
    ] as const)(
        'answers RpcError $reason._tag authorize refusal with status $status ProblemDetails and retry-after $retryAfter',
        Effect.fnUntraced(function* ({ reason, status, retryAfter }) {
            const routes = Peer.listen(Asked, { path: PATH, authorize: () => RpcError.of(reason, PATH) }).pipe(Effect.asVoid, Layer.effectDiscard, Layer.provide(RpcSerialization.layerJson));
            const { handler, dispose } = HttpRouter.toWebHandler(routes);
            const response = yield* Effect.promise(() => handler(new Request(`${ORIGIN}${PATH}`))).pipe(Effect.ensuring(Effect.promise(dispose)));
            const body = yield* Effect.promise(() => response.json());
            assert.strictEqual(response.status, status);
            assert.strictEqual(response.headers.get('content-type')?.startsWith(ProblemDetails.contentType), true);
            assert.strictEqual(response.headers.get('retry-after'), retryAfter);
            assert.deepStrictEqual(Schema.is(Schema.Struct({ type: Schema.Literal(ProblemDetails.blankType), status: Schema.Literal(status), title: Schema.String }))(body), true);
        }),
    );
});

describe(Peer.dial, () => {
    it.live(
        'redials immediately after a normal close and publishes the replacement identity',
        Effect.fnUntraced(function* () {
            const disconnected = yield* Deferred.make<Identity>();
            const listener = Peer.listen(Asked, { path: PATH, origin: OriginPolicy.make({ trustedOrigins: [ORIGIN] }), peer: Identity, key: Struct.get('name'), onDisconnect: ({ identity }) => Deferred.succeed(disconnected, identity).pipe(Effect.asVoid) });
            const { links, port } = yield* listening(listener);
            const count = yield* Ref.make(0);
            yield* dialing(port, 'kept', { identity: Ref.updateAndGet(count, Number.increment).pipe(Effect.map((attempt) => ({ name: 'extension', instance: String(attempt) }))) });
            const first = yield* links.waitFor(({ identity }) => identity.instance === '1', '5 seconds');
            assert.strictEqual(yield* first.client.instance(), 'kept');
            yield* first.disconnect();
            assert.deepStrictEqual(yield* Deferred.await(disconnected), { name: 'extension', instance: '1' });
            const second = yield* links.waitFor(({ identity }) => identity.instance === '2', '5 seconds');
            assert.strictEqual(yield* second.client.instance(), 'kept');
        }),
    );

    it.live(
        'sends the going-away close code when the listener scope ends',
        Effect.fnUntraced(function* () {
            const server = yield* Effect.flatMap(Effect.scope, Scope.fork);
            const { links, port } = yield* listening(linked).pipe(Scope.provide(server));
            const { closed } = yield* dialing(port, 'closing');
            yield* answering(links, 'closing');
            const closing = yield* closed.pipe(Effect.forkChild({ startImmediately: true }));
            yield* Scope.close(server, Exit.void);
            assert.deepStrictEqual(yield* Fiber.join(closing), [1001]);
        }),
    );

    it.effect(
        'restarts an exhausted retry budget after a successful connection closes',
        Effect.fnUntraced(function* () {
            const attempts = yield* Queue.unbounded<EventTarget>();
            const sockets = Layer.succeed(Socket.WebSocketConstructor)(() => {
                const events = Object.assign(new EventTarget(), { readyState: 0, close: Function.constVoid, send: Function.constVoid });
                Queue.offerUnsafe(attempts, events);
                return events;
            });
            const handlers = Asked.toLayer({ instance: () => Effect.succeed('unused'), notices: () => Stream.empty, crash: () => Effect.void });
            yield* Layer.build(Peer.dial(Asked, { url: new URL(PATH, 'ws://suite.test'), redial: Schedule.recurs(1).pipe(Schedule.addDelay(() => Effect.succeed('1 second'))) }).pipe(Layer.provide([handlers, sockets, RpcSerialization.layerJson])));
            const next = Queue.take(attempts).pipe(Effect.tap(() => TestClock.adjust(Duration.zero)));
            const refused = yield* next;
            refused.dispatchEvent(new Event('error'));
            yield* TestClock.adjust('999 millis');
            assert.deepStrictEqual(yield* Queue.poll(attempts), Option.none());
            yield* TestClock.adjust('1 millis');
            const connected = yield* next;
            connected.dispatchEvent(new Event('open'));
            yield* TestClock.adjust(Duration.zero);
            connected.dispatchEvent(new CloseEvent('close', { code: 1000 }));
            const again = yield* next;
            again.dispatchEvent(new Event('error'));
            yield* TestClock.adjust('1 second');
            const last = yield* next;
            last.dispatchEvent(new Event('error'));
            yield* TestClock.adjust('10 seconds');
            assert.deepStrictEqual(yield* Queue.poll(attempts), Option.none());
        }),
    );

    it.effect(
        'reads a failing peer identity once and dials no more',
        Effect.fnUntraced(function* () {
            const peer = yield* dialing(1, 'broken', { identity: Effect.fail(new Cause.UnknownError(undefined, 'host module absent')) });
            yield* peer.read;
            yield* REDIAL.pipe(Duration.times(1000), TestClock.adjust);
            assert.strictEqual(yield* peer.dials, 1);
        }),
    );
});

describe(Subprocess.layerProtocol, () => {
    it.effect(
        'completes RPC calls over subprocess stdio',
        Effect.fnUntraced(function* () {
            const { spawn, spawns } = yield* makeResponder(() => 'stdio');
            const protocol = yield* Layer.build(Subprocess.layerProtocol(spawn).pipe(Layer.provide(RpcSerialization.layerNdjson)));
            const client = yield* RpcClient.make(Asked).pipe(Effect.provide(protocol));
            assert.deepStrictEqual([yield* client.instance(), yield* spawns], ['stdio', 1]);
        }, Effect.scoped),
    );

    it.effect(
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

    it.effect(
        'respawns after a post-answer crash and serves the next call',
        Effect.fnUntraced(function* () {
            const { spawn, spawns, crashFirst, restarted } = yield* makeResponder((count) => `spawn-${count}`);
            const protocol = yield* Layer.build(Subprocess.layerProtocol(spawn).pipe(Layer.provide(RpcSerialization.layerNdjson)));
            const client = yield* RpcClient.make(Asked).pipe(Effect.provide(protocol));
            const first = yield* client.instance();
            yield* crashFirst;
            yield* TestClock.adjust('100 millis');
            yield* restarted;
            const second = yield* client.instance();
            assert.deepStrictEqual([first, second, yield* spawns], ['spawn-1', 'spawn-2', 2]);
        }, Effect.scoped),
    );
});

describe(Subprocess.socket, () => {
    it.effect.each([
        { limit: 0, reason: 'exit code 2' },
        { limit: 4, reason: 'exit code 2: tail' },
        { limit: 6, reason: 'exit code 2: tail' },
        { limit: 64, reason: 'exit code 2: prefix🌞tail' },
    ])(
        'drains all stderr but reports only $limit tail bytes, discarding a truncated codepoint',
        Effect.fnUntraced(function* ({ limit, reason }) {
            const stderr = ['prefix', '🌞tail'].map((text) => new TextEncoder().encode(text));
            const seen = yield* Ref.make<readonly Uint8Array[]>([]);
            const sock = yield* Subprocess.socket(Effect.succeed({ stdin: Sink.drain, stdout: Stream.empty, stderr: Stream.fromIterable(stderr), exitCode: Effect.succeed(ChildProcessSpawner.ExitCode(2)) }), { stderrTailBytes: limit, onStderr: (chunk) => Ref.update(seen, Array.append(chunk)) });
            const reader = yield* sock.reader;
            const failed = yield* Effect.flip(reader.pull);
            assert.deepStrictEqual(failed.reason, Socket.SocketCloseError.make({ code: 1006, closeReason: reason }));
            assert.deepStrictEqual(yield* Ref.get(seen), stderr);
        }),
    );

    it.effect(
        'reports the underlying broken pipe when the child stops accepting input',
        Effect.fnUntraced(function* () {
            const failure = PlatformError.systemError({ _tag: 'WriteZero', module: 'ChildProcessSpawner', method: 'stdin', syscall: 'write', description: 'fixture pipe closed' });
            const socket = yield* Subprocess.socket(Effect.succeed({ stdin: Sink.fail(failure), stdout: Stream.never, exitCode: Effect.never }));
            yield* socket.reader;
            const writer = yield* socket.writer;
            yield* TestClock.adjust(Duration.zero);
            const refused = yield* Effect.flip(writer.write('request'));
            assert.deepStrictEqual(refused.reason, Socket.SocketWriteError.make({ cause: failure }));
        }),
    );

    it.effect(
        'closes stdio normally at stdin EOF',
        Effect.fnUntraced(function* () {
            const stdioSocket = yield* Subprocess.stdio.pipe(Effect.provide(Stdio.layerTest({ stdin: Stream.empty })));
            const reader = yield* stdioSocket.reader;
            const failed = yield* Effect.flip(reader.pull);
            assert.deepStrictEqual(failed.reason, Socket.SocketCloseError.make({ code: 1000 }));
        }),
    );
});
