import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { assert, it } from '@effect/vitest';
import { assertNone, assertTrue } from '@effect/vitest/utils';
import { OriginPolicy } from '@rasm/http/policy/origin';
import { RpcError } from '@rasm/rpc/errors';
import { Peers } from '@rasm/rpc/transport/peers';
import { Array, Cause, Context, Deferred, Duration, Effect, Exit, Fiber, Function, Layer, Number, Option, Predicate, Queue, Ref, Schedule, Schema, Scope, Stream, Struct } from 'effect';
import { HttpClient, HttpRouter, HttpServer } from 'effect/http';
import { NetAddress } from 'effect/net';
import { Rpc, RpcGroup, RpcMessage, RpcSerialization } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { TestClock, TestConsole } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const ORIGIN = 'http://app.example';
const PATH = '/peers';

const Device = RpcGroup.make(Rpc.make('instance', { success: Schema.String }), Rpc.make('watch', { success: Schema.String, stream: true }), Rpc.make('crash'));

const devicesByName = Peers.make(Device, { path: PATH, origin: OriginPolicy.make({ trustedOrigins: [ORIGIN] }), identity: { schema: Schema.Struct({ name: Schema.String, instance: Schema.String }), key: Struct.get('name') } });

const serve = Effect.fnUntraced(function* <A, R>(listen: Effect.Effect<A, never, R>, serialization = RpcSerialization.layerJson) {
    const listening = yield* Deferred.make<A>();
    const routes = listen.pipe(
        Effect.flatMap((listener) => Deferred.succeed(listening, listener)),
        Layer.effectDiscard,
        Layer.provide(serialization),
    );
    const services = yield* HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layerTest), Layer.build);
    return { http: Context.get(services, HttpClient.HttpClient), listener: yield* Deferred.await(listening), url: new URL(PATH, NetAddress.formatUrlUnsafe(Context.get(services, HttpServer.HttpServer).address, 'ws')) };
});

const dial = Effect.fnUntraced(function* (
    url: URL,
    instance: string,
    { identity = Effect.succeed({ name: 'phone', instance }), watch = Stream.empty, serialization = RpcSerialization.layerJson }: { readonly identity?: Effect.Effect<Readonly<Record<string, string>>>; readonly watch?: Stream.Stream<string>; readonly serialization?: Layer.Layer<RpcSerialization.RpcSerialization> } = {},
) {
    const closes = yield* Queue.unbounded<number>();
    const sockets = Layer.succeed(Socket.WebSocketConstructor)((href) => {
        const socket = new WebSocket(href, { headers: { origin: ORIGIN } });
        socket.addEventListener('close', ({ code }) => {
            Queue.offerUnsafe(closes, code);
        });
        return socket;
    });
    const handlers = Device.toLayer({ instance: () => Effect.succeed(instance), watch: () => watch, crash: () => Effect.die('handler died') });
    const serving = yield* Peers.serve(Device, { url, identity, server: { concurrency: 'unbounded' } }).pipe(Effect.provide([handlers, sockets, serialization]), Effect.forkScoped);
    return { closes, serving };
});

const dialUnanswered = Effect.fnUntraced(function* (options: { readonly identity?: Effect.Effect<never, Cause.NoSuchElementError>; readonly redial?: Schedule.Schedule<unknown> }) {
    const attempts = yield* Queue.unbounded<EventTarget>();
    const sockets = Layer.succeed(Socket.WebSocketConstructor)(() => {
        const socket = Object.assign(new EventTarget(), { readyState: 0, close: Function.constVoid, send: Function.constVoid });
        Queue.offerUnsafe(attempts, socket);
        return socket;
    });
    const handlers = Device.toLayer({ instance: () => Effect.never, watch: () => Stream.never, crash: () => Effect.never });
    const serving = yield* Peers.serve(Device, { url: new URL(PATH, 'ws://peers.example'), ...options }).pipe(Effect.provide([handlers, sockets, RpcSerialization.layerJson]), Effect.forkScoped);
    return { serving, attempts, next: Queue.take(attempts).pipe(Effect.tap(() => TestClock.adjust(Duration.zero))) };
});

const logged = (text: string) => Effect.map(TestConsole.logLines, (lines) => lines.filter(Predicate.isString).filter((line) => line.includes(text)));

// --- [TESTS] ---------------------------------------------------------------------------

// --- [LISTENING]

it.live.each([
    { refusal: 'a foreign origin', headers: { origin: 'http://foreign.example' }, authorize: Effect.void, status: 403, retryAfter: undefined },
    { refusal: 'a missing origin', headers: {}, authorize: Effect.void, status: 403, retryAfter: undefined },
    { refusal: 'Unauthorized', authorize: RpcError.of({ _tag: 'Unauthorized' }, PATH), status: 401 },
    { refusal: 'InvalidArgument', authorize: RpcError.of({ _tag: 'InvalidArgument', detail: 'missing device' }, PATH), status: 400, detail: 'missing device' },
    { refusal: 'RateLimited', authorize: RpcError.of({ _tag: 'RateLimited', retryAfter: Duration.seconds(15) }, PATH), status: 429, retryAfter: '15' },
    { refusal: 'RateLimited without an end', authorize: RpcError.of({ _tag: 'RateLimited', retryAfter: Duration.infinity }, PATH), status: 429 },
    { refusal: 'Unavailable', authorize: RpcError.of({ _tag: 'Unavailable', retryAfter: Duration.millis(1500) }, PATH), status: 503, retryAfter: '2' },
])(
    'listen answers $refusal with $status before the WebSocket handshake',
    Effect.fnUntraced(function* ({ headers = { origin: ORIGIN }, authorize, status, retryAfter, detail }) {
        const { http } = yield* serve(Peers.make(Device, { path: PATH, origin: OriginPolicy.make({ trustedOrigins: [ORIGIN] }), authorize: () => authorize }));
        const response = yield* http.get(PATH, { headers });
        assert.strictEqual(response.status, status);
        assert.strictEqual(response.headers['retry-after'], retryAfter);
        assert.match(response.headers['content-type'] ?? '', /^application\/problem\+json\b/v);
        assert.deepInclude(yield* response.json, { type: 'about:blank', status, ...(detail !== undefined && { detail }) });
    }),
);

it.live(
    'listen replaces a peer by a newer one of its key and closes the older with code 4000, logging the replacement',
    Effect.fnUntraced(function* () {
        const { listener, url } = yield* serve(devicesByName);
        const { closes, serving } = yield* dial(url, 'first');
        yield* listener.waitFor(({ identity }) => identity.instance === 'first');
        yield* dial(url, 'second');
        assert.strictEqual(yield* Queue.take(closes), 4000);
        yield* Fiber.join(serving);
        const [peer, ...others] = yield* listener.current;
        assert.isEmpty(others);
        assert.strictEqual(yield* peer?.client.instance() ?? Effect.succeedNone, 'second');
        assert.lengthOf(yield* logged('peer replaced by a newer one of its key'), 1);
    }, Effect.provide(TestConsole.layer)),
);

it.live(
    'listen keeps peers without an identity apart',
    Effect.fnUntraced(function* () {
        const { listener, url } = yield* serve(Peers.make(Device, { path: PATH }));
        yield* Effect.all([dial(url, 'first'), dial(url, 'second')]);
        yield* listener.changes.pipe(
            Stream.filter((peers) => peers.length === 2),
            Stream.runHead,
        );
        const answers = yield* listener.current.pipe(Effect.flatMap(Effect.forEach(({ client }) => client.instance())));
        assert.sameMembers(answers, ['first', 'second']);
    }),
);

it.live(
    'listen runs onConnection with a client that can call the peer, and its finalizers once it lists the peer no longer',
    Effect.fnUntraced(function* () {
        const [connected, stopped] = yield* Effect.all([Deferred.make<string>(), Deferred.make<void>()]);
        const { listener, url } = yield* serve(
            Peers.make(Device, {
                path: PATH,
                onConnection: ({ client }) =>
                    client.instance().pipe(
                        Effect.flatMap((instance) => Deferred.succeed(connected, instance)),
                        Effect.andThen(Effect.addFinalizer(() => Deferred.succeed(stopped, undefined))),
                    ),
            }),
        );
        yield* dial(url, 'first');
        assert.strictEqual(yield* Deferred.await(connected), 'first');
        const peer = yield* listener.waitFor(Function.constTrue);
        assert.isFalse(yield* Deferred.isDone(stopped));
        yield* peer.disconnect();
        yield* Deferred.await(stopped);
        assert.notInclude(yield* listener.current, peer);
    }),
);

it.live(
    'listen lists a peer no longer once a call fails with the close of its connection',
    Effect.fnUntraced(function* () {
        const { listener, url } = yield* serve(devicesByName);
        yield* dial(url, 'first', { watch: Stream.never });
        const peer = yield* listener.waitFor(Function.constTrue);
        const listed = yield* peer.client.watch().pipe(Stream.runDrain, Effect.flip, Effect.andThen(listener.current), Effect.forkChild({ startImmediately: true }));
        yield* peer.client.instance();
        yield* peer.disconnect();
        assert.notInclude(yield* Fiber.join(listed), peer);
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
    'waitFor waits until its caller stops it when no peer matches',
    Effect.fnUntraced(function* () {
        const { listener } = yield* serve(devicesByName);
        const absent = yield* listener.waitFor(Function.constTrue).pipe(Effect.timeoutOption('2 seconds'), Effect.forkChild);
        yield* TestClock.adjust('1999 millis');
        assert.isUndefined(absent.pollUnsafe());
        yield* TestClock.adjust('1 millis');
        assertNone(yield* Fiber.join(absent));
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
        const { closes } = yield* dial(url, 'first');
        yield* listener.waitFor(Function.constTrue);
        yield* Scope.close(serving, Exit.void);
        assert.strictEqual(yield* Queue.take(closes), 1001);
    }),
);

it.live(
    'listen takes an answer of its frame limit, and closes with 1009 over one character more',
    Effect.fnUntraced(function* () {
        const requestId = '7';
        const inside = 'x'.repeat(40);
        const line = RpcSerialization.ndjson.makeUnsafe().encode({ _tag: 'Exit', requestId, exit: { _tag: 'Success', value: inside } }) ?? '';
        const { listener, url } = yield* serve(Peers.make(Device, { path: PATH, client: { generateRequestId: () => RpcMessage.RequestId(requestId) } }), RpcSerialization.layerNdjsonWith({ maxBufferSize: line.length - 1 }));
        yield* dial(url, inside, { serialization: RpcSerialization.layerNdjson });
        const first = yield* listener.waitFor(Function.constTrue);
        assert.strictEqual(yield* first.client.instance(), inside);
        const { closes } = yield* dial(url, `${inside}x`, { serialization: RpcSerialization.layerNdjson });
        const second = yield* listener.waitFor((peer) => peer !== first);
        assert.strictEqual((yield* Effect.flip(second.client.instance())).reason._tag, 'SocketReadError');
        assert.strictEqual(yield* Queue.take(closes), 1009);
        assert.isNotEmpty(yield* logged('Error decoding RPC message'));
    }, Effect.provide(TestConsole.layer)),
);

it.effect.each([
    { pingInterval: undefined, first: 'Request' },
    { pingInterval: 'Infinity', first: 'Request' },
    { pingInterval: '1 second', first: 'Ping' },
] as const)(
    'listen over a silent connection with ping interval $pingInterval sends a $first first',
    Effect.fnUntraced(function* ({ pingInterval, first }) {
        const { listener, url } = yield* serve(Peers.make(Device, { path: PATH, pingInterval }));
        const received = yield* Queue.unbounded<unknown>();
        const silent = yield* Effect.acquireRelease(
            Effect.sync(() => new WebSocket(url)),
            (socket) => Effect.sync(() => socket.close()),
        );
        silent.addEventListener('message', ({ data }) => {
            Queue.offerUnsafe(received, data);
        });
        const { client } = yield* listener.waitFor(Function.constTrue);
        yield* TestClock.adjust('1 minute');
        yield* client.instance().pipe(Effect.ignore, Effect.forkChild({ startImmediately: true }));
        assert.propertyVal(yield* Effect.flatMap(Queue.take(received), Schema.decodeUnknownEffect(Schema.fromJsonString(Schema.Unknown))), '_tag', first);
    }),
);

// --- [DIALING]

it.live(
    'dial connects again with a new identity after a close',
    Effect.fnUntraced(function* () {
        const { listener, url } = yield* serve(devicesByName);
        const dials = yield* Ref.make(0);
        yield* dial(url, 'phone', { identity: Ref.updateAndGet(dials, Number.increment).pipe(Effect.map((count) => ({ name: 'phone', instance: `${count}` }))) });
        const first = yield* listener.waitFor(({ identity }) => identity.instance === '1');
        yield* first.disconnect();
        const second = yield* listener.waitFor(({ identity }) => identity.instance === '2');
        assert.strictEqual(yield* second.client.instance(), 'phone');
    }),
);

it.effect.each([
    { code: 1000, dials: 1, ended: undefined },
    { code: 1006, dials: 1, ended: undefined },
    { code: 4000, dials: 0, ended: Exit.void },
])(
    'dial opens $dials sockets in the second after close code $code, and ends only where a newer peer took over',
    Effect.fnUntraced(function* ({ code, dials, ended }) {
        const { attempts, next, serving } = yield* dialUnanswered({});
        const socket = yield* next;
        socket.dispatchEvent(new Event('open'));
        yield* TestClock.adjust(Duration.zero);
        socket.dispatchEvent(new CloseEvent('close', { code }));
        yield* TestClock.adjust('1 second');
        assert.strictEqual(yield* Queue.size(attempts), dials);
        assert.deepStrictEqual(serving.pollUnsafe(), ended);
    }),
);

it.effect(
    'dial spends its redial schedule on refused connections, restores it after a connection, logs each refusal it retries, and fails with the last',
    Effect.fnUntraced(function* () {
        const { attempts, next, serving } = yield* dialUnanswered({ redial: Schedule.max([Schedule.recurs(1), Schedule.spaced('1 second')]) });
        const refuse = next.pipe(Effect.map((socket) => socket.dispatchEvent(new Event('error'))));
        const outcome = Effect.sync(() => Option.fromUndefinedOr(serving.pollUnsafe()).pipe(Option.map(Exit.findErrorOption), Option.map(Option.filter(Socket.isSocketError)), Option.map(Option.map(({ reason }) => reason._tag))));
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
        assert.lengthOf(yield* logged('peer connection failed'), 2);
        assert.deepStrictEqual(yield* outcome, Option.some(Option.some('SocketOpenError')));
    }),
);

it.effect(
    'dial logs a connection that fails and dials again at once',
    Effect.fnUntraced(function* () {
        const { attempts, next } = yield* dialUnanswered({});
        const socket = yield* next;
        socket.dispatchEvent(new Event('open'));
        yield* TestClock.adjust(Duration.zero);
        socket.dispatchEvent(new Event('error'));
        yield* TestClock.adjust(Duration.zero);
        assert.strictEqual(yield* Queue.size(attempts), 1);
        assert.lengthOf(yield* logged('peer connection failed'), 1);
    }),
);

it.effect(
    'dial fails with the error of its identity and opens no socket',
    Effect.fnUntraced(function* () {
        const reads = yield* Ref.make(0);
        const unnamed = new Cause.NoSuchElementError('no device name');
        const { attempts, serving } = yield* dialUnanswered({ identity: Ref.update(reads, Number.increment).pipe(Effect.andThen(unnamed)) });
        yield* TestClock.adjust('1 minute');
        assert.deepStrictEqual([yield* Ref.get(reads), yield* Queue.size(attempts)], [1, 0]);
        assert.deepStrictEqual(serving.pollUnsafe(), Exit.fail(unnamed));
    }),
);
