import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { assert, it } from '@effect/vitest';
import { assertNone, assertTrue } from '@effect/vitest/utils';
import { OriginPolicy } from '@rasm/http/policy/origin';
import { RpcError } from '@rasm/rpc/errors';
import { Peer } from '@rasm/rpc/transport/peer';
import { Array, Cause, Context, Deferred, Duration, Effect, Exit, Fiber, Function, Layer, Number, Queue, Ref, Schedule, Schema, Scope, Stream, Struct } from 'effect';
import { HttpClient, HttpRouter, HttpServer } from 'effect/http';
import { NetAddress } from 'effect/net';
import { Rpc, RpcGroup, RpcSerialization } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { TestClock } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ORIGIN = 'http://app.example';
const PATH = '/peers';

// --- [MODELS] --------------------------------------------------------------------------

const Device = RpcGroup.make(Rpc.make('instance', { success: Schema.String }), Rpc.make('watch', { success: Schema.String, stream: true }), Rpc.make('crash'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const devicesByName = Peer.listen(Device, { path: PATH, origin: OriginPolicy.make({ trustedOrigins: [ORIGIN] }), peer: Schema.Struct({ name: Schema.String, instance: Schema.String }), key: Struct.get('name') });

const serve = Effect.fnUntraced(function* <A, R>(listen: Effect.Effect<A, never, R>) {
    const listening = yield* Deferred.make<A>();
    const routes = listen.pipe(
        Effect.flatMap((listener) => Deferred.succeed(listening, listener)),
        Layer.effectDiscard,
        Layer.provide(RpcSerialization.layerJson),
    );
    const services = yield* HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layerTest), Layer.build);
    return { http: Context.get(services, HttpClient.HttpClient), listener: yield* Deferred.await(listening), url: new URL(PATH, NetAddress.formatUrlUnsafe(Context.get(services, HttpServer.HttpServer).address, 'ws')) };
});

const dial = Effect.fnUntraced(function* (url: URL, instance: string, { peer = Effect.succeed({ name: 'phone', instance }), watch = Stream.empty }: { readonly peer?: Effect.Effect<Readonly<Record<string, string>>>; readonly watch?: Stream.Stream<string> } = {}) {
    const closes = yield* Queue.unbounded<number>();
    const sockets = Layer.succeed(Socket.WebSocketConstructor)((href) => {
        const socket = new WebSocket(href, { headers: { origin: ORIGIN } });
        socket.addEventListener('close', ({ code }) => {
            Queue.offerUnsafe(closes, code);
        });
        return socket;
    });
    const handlers = Device.toLayer({ instance: () => Effect.succeed(instance), watch: () => watch, crash: () => Effect.die('handler died') });
    yield* Peer.dial(Device, { url, peer, concurrency: 'unbounded' }).pipe(Layer.provide([handlers, sockets, RpcSerialization.layerJson]), Layer.build);
    return closes;
});

const dialUnanswered = Effect.fnUntraced(function* (options: { readonly peer?: Effect.Effect<never, Cause.NoSuchElementError>; readonly redial?: Schedule.Schedule<unknown> }) {
    const attempts = yield* Queue.unbounded<EventTarget>();
    const sockets = Layer.succeed(Socket.WebSocketConstructor)(() => {
        const socket = Object.assign(new EventTarget(), { readyState: 0, close: Function.constVoid, send: Function.constVoid });
        Queue.offerUnsafe(attempts, socket);
        return socket;
    });
    const handlers = Device.toLayer({ instance: () => Effect.never, watch: () => Stream.never, crash: () => Effect.never });
    yield* Peer.dial(Device, { url: new URL(PATH, 'ws://peers.example'), ...options }).pipe(Layer.provide([handlers, sockets, RpcSerialization.layerJson]), Layer.build);
    return { attempts, next: Queue.take(attempts).pipe(Effect.tap(() => TestClock.adjust(Duration.zero))) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.live.each([
    { refusal: 'a foreign origin', headers: { origin: 'http://foreign.example' }, authorize: Effect.void, status: 403, retryAfter: undefined },
    { refusal: 'a missing origin', headers: {}, authorize: Effect.void, status: 403, retryAfter: undefined },
    { refusal: 'Unauthorized', headers: { origin: ORIGIN }, authorize: RpcError.of({ _tag: 'Unauthorized' }, PATH), status: 401, retryAfter: undefined },
    { refusal: 'RateLimited', headers: { origin: ORIGIN }, authorize: RpcError.of({ _tag: 'RateLimited', retryAfter: Duration.seconds(15) }, PATH), status: 429, retryAfter: '15' },
    { refusal: 'RateLimited without an end', headers: { origin: ORIGIN }, authorize: RpcError.of({ _tag: 'RateLimited', retryAfter: Duration.infinity }, PATH), status: 429, retryAfter: undefined },
    { refusal: 'Unavailable', headers: { origin: ORIGIN }, authorize: RpcError.of({ _tag: 'Unavailable', retryAfter: Duration.millis(1500) }, PATH), status: 503, retryAfter: '2' },
])(
    'listen answers $refusal with $status before the WebSocket handshake',
    Effect.fnUntraced(function* ({ headers, authorize, status, retryAfter }) {
        const { http } = yield* serve(Peer.listen(Device, { path: PATH, origin: OriginPolicy.make({ trustedOrigins: [ORIGIN] }), authorize: () => authorize }));
        const response = yield* http.get(PATH, { headers });
        assert.strictEqual(response.status, status);
        assert.strictEqual(response.headers['retry-after'], retryAfter);
        assert.match(response.headers['content-type'] ?? '', /^application\/problem\+json\b/v);
    }),
);

it.live(
    'listen replaces a peer by a newer one of its key and closes the older with code 4000',
    Effect.fnUntraced(function* () {
        const { listener, url } = yield* serve(devicesByName);
        const closes = yield* dial(url, 'first');
        yield* listener.waitFor(({ identity }) => identity.instance === 'first');
        yield* dial(url, 'second');
        assert.strictEqual(yield* Queue.take(closes), 4000);
        const [peer, ...others] = yield* listener.peers;
        assert.isEmpty(others);
        assert.strictEqual(yield* peer?.client.instance() ?? Effect.succeedNone, 'second');
    }),
);

it.live(
    'listen keeps peers without an identity apart',
    Effect.fnUntraced(function* () {
        const { listener, url } = yield* serve(Peer.listen(Device, { path: PATH }));
        yield* Effect.all([dial(url, 'first'), dial(url, 'second')]);
        yield* listener.changes.pipe(
            Stream.filter((peers) => peers.length === 2),
            Stream.runHead,
        );
        const answers = yield* listener.peers.pipe(Effect.flatMap(Effect.forEach(({ client }) => client.instance())));
        assert.sameMembers(answers, ['first', 'second']);
    }),
);

it.live(
    'listen runs onConnect with a client that can call the peer, and onDisconnect after the connection closes',
    Effect.fnUntraced(function* () {
        const connected = yield* Deferred.make<string>();
        const disconnected = yield* Deferred.make<string>();
        const { listener, url } = yield* serve(
            Peer.listen(Device, {
                path: PATH,
                onConnect: ({ client }) =>
                    client.instance().pipe(
                        Effect.flatMap((instance) => Deferred.succeed(connected, instance)),
                        Effect.asVoid,
                    ),
                onDisconnect: ({ key }) => disconnected.pipe(Deferred.succeed(key), Effect.asVoid),
            }),
        );
        yield* dial(url, 'first');
        assert.strictEqual(yield* Deferred.await(connected), 'first');
        const peer = yield* listener.waitFor(Function.constTrue);
        yield* peer.disconnect();
        assert.strictEqual(yield* Deferred.await(disconnected), peer.key);
    }),
);

it.live(
    'listen finds a peer by key with the methods it serves until the peer stops',
    Effect.fnUntraced(function* () {
        const { listener, url } = yield* serve(devicesByName);
        const dialing = yield* Effect.flatMap(Effect.scope, Scope.fork);
        yield* dial(url, 'first').pipe(Scope.provide(dialing));
        yield* listener.waitFor(Function.constTrue);
        const peer = yield* listener.get('phone').pipe(Effect.flatMap(Effect.fromOption));
        assertTrue(peer.serves(Device));
        assert.isFalse(peer.serves(Device.add(Rpc.make('reboot'))));
        yield* Scope.close(dialing, Exit.void);
        yield* listener.changes.pipe(Stream.filter(Array.isReadonlyArrayEmpty), Stream.runHead);
        assertNone(yield* listener.get('phone'));
    }),
);

it.effect(
    'waitFor fails at its timeout when no peer matches',
    Effect.fnUntraced(function* () {
        const { listener } = yield* serve(devicesByName);
        const absent = yield* listener.waitFor(Function.constTrue, '2 seconds').pipe(Effect.flip, Effect.forkChild);
        yield* TestClock.adjust('1999 millis');
        assert.isUndefined(absent.pollUnsafe());
        yield* TestClock.adjust('1 millis');
        assert.deepStrictEqual((yield* Fiber.join(absent)).reason, { _tag: 'DeadlineExceeded', duration: Duration.seconds(2) });
    }),
);

it.live(
    'a stream from a peer continues after another call on that peer dies',
    Effect.fnUntraced(function* () {
        const { listener, url } = yield* serve(devicesByName);
        const crashed = yield* Deferred.make<string>();
        yield* dial(url, 'first', { watch: Stream.concat(Stream.make('before'), crashed.pipe(Deferred.await, Stream.fromEffect)) });
        const { client } = yield* listener.waitFor(Function.constTrue);
        const seen = yield* client.watch().pipe(
            Stream.tap(() => Effect.exit(client.crash()).pipe(Effect.flatMap((exit) => Deferred.succeed(crashed, Exit.hasDies(exit) ? 'after' : 'unexpected')))),
            Stream.runCollect,
        );
        assert.deepStrictEqual(seen, ['before', 'after']);
    }),
);

it.live(
    'listen closes its peers with going away when its scope ends',
    Effect.fnUntraced(function* () {
        const serving = yield* Effect.flatMap(Effect.scope, Scope.fork);
        const { listener, url } = yield* serve(devicesByName).pipe(Scope.provide(serving));
        const closes = yield* dial(url, 'first');
        yield* listener.waitFor(Function.constTrue);
        yield* Scope.close(serving, Exit.void);
        assert.strictEqual(yield* Queue.take(closes), 1001);
    }),
);

it.live(
    'dial connects again with a new identity after a close',
    Effect.fnUntraced(function* () {
        const { listener, url } = yield* serve(devicesByName);
        const dials = yield* Ref.make(0);
        yield* dial(url, 'phone', { peer: Ref.updateAndGet(dials, Number.increment).pipe(Effect.map((count) => ({ name: 'phone', instance: `${count}` }))) });
        const first = yield* listener.waitFor(({ identity }) => identity.instance === '1');
        yield* first.disconnect();
        const second = yield* listener.waitFor(({ identity }) => identity.instance === '2');
        assert.strictEqual(yield* second.client.instance(), 'phone');
    }),
);

it.effect.each([
    { code: 1000, dials: 1 },
    { code: 1006, dials: 1 },
    { code: 4000, dials: 0 },
])(
    'dial opens $dials sockets in the second after close code $code',
    Effect.fnUntraced(function* ({ code, dials }) {
        const { attempts, next } = yield* dialUnanswered({});
        const socket = yield* next;
        socket.dispatchEvent(new Event('open'));
        yield* TestClock.adjust(Duration.zero);
        socket.dispatchEvent(new CloseEvent('close', { code }));
        yield* TestClock.adjust('1 second');
        assert.strictEqual(yield* Queue.size(attempts), dials);
    }),
);

it.effect(
    'dial spends its redial schedule on refused connections and restores it after a connection',
    Effect.fnUntraced(function* () {
        const { attempts, next } = yield* dialUnanswered({ redial: Schedule.max([Schedule.recurs(1), Schedule.spaced('1 second')]) });
        const refuse = next.pipe(Effect.map((socket) => socket.dispatchEvent(new Event('error'))));
        yield* refuse;
        yield* TestClock.adjust('999 millis');
        assert.strictEqual(yield* Queue.size(attempts), 0);
        yield* TestClock.adjust('1 millis');
        const connected = yield* next;
        connected.dispatchEvent(new Event('open'));
        yield* TestClock.adjust(Duration.zero);
        connected.dispatchEvent(new CloseEvent('close', { code: 1000 }));
        yield* refuse;
        yield* TestClock.adjust('1 second');
        yield* refuse;
        yield* TestClock.adjust('1 minute');
        assert.strictEqual(yield* Queue.size(attempts), 0);
    }),
);

it.effect(
    'dial opens no socket when its identity cannot be read',
    Effect.fnUntraced(function* () {
        const reads = yield* Ref.make(0);
        const { attempts } = yield* dialUnanswered({ peer: Ref.update(reads, Number.increment).pipe(Effect.andThen(new Cause.NoSuchElementError('no device name'))) });
        yield* TestClock.adjust('1 minute');
        assert.deepStrictEqual([yield* Ref.get(reads), yield* Queue.size(attempts)], [1, 0]);
    }),
);
