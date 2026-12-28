import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { assert, it } from '@effect/vitest';
import { assertNone, assertTrue } from '@effect/vitest/utils';
import { OriginPolicy } from '@rasm/http/policy/origin';
import { RpcError } from '@rasm/rpc/errors';
import { PeerRegistry } from '@rasm/rpc/transport/peer-registry';
import { withCircuitBreaker } from '@rasm/rpc/with-circuit-breaker';
import { Arbitrary, Array, Cause, Clock, Context, Deferred, Duration, Effect, Exit, Fiber, Function, HashMap, Layer, Logger, Number, Option, Predicate, Queue, Ref, References, Schedule, Schema, Scope, Stream, Struct } from 'effect';
import { HttpClient, HttpRouter, HttpServer } from 'effect/http';
import { NetAddress } from 'effect/net';
import { CircuitBreaker } from 'effect/persistence';
import { Rpc, RpcGroup, RpcMessage, RpcSerialization } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { TestClock, TestConsole } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const ORIGIN = 'http://app.example';
const PATH = '/peers';

const Device = RpcGroup.make(Rpc.make('instance', { success: Schema.String }), Rpc.make('watch', { success: Schema.String, stream: true }), Rpc.make('crash'));

const Step = Schema.TaggedUnion({ Connect: { key: Schema.Natural }, Leave: { key: Schema.Natural }, Close: { key: Schema.Natural } });

const devicesByName = PeerRegistry.make(Device, { path: PATH, origin: OriginPolicy.make({ trustedOrigins: [ORIGIN] }), identity: { schema: Schema.Struct({ name: Schema.String, instance: Schema.String }), key: Struct.get('name') } });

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
    {
        identity = Effect.succeed({ name: 'phone', instance }),
        retryPolicy,
        watch = Stream.empty,
        serialization = RpcSerialization.layerJson,
    }: { readonly identity?: Effect.Effect<Readonly<Record<string, string>>>; readonly retryPolicy?: Schedule.Schedule<unknown>; readonly watch?: Stream.Stream<string>; readonly serialization?: Layer.Layer<RpcSerialization.RpcSerialization> } = {},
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
    const serving = yield* PeerRegistry.dial(Device, { url, identity, retryPolicy, server: { concurrency: 'unbounded' } }).pipe(Effect.provide([handlers, sockets, serialization]), Effect.forkScoped);
    return { closes, serving };
});

const dialUnanswered = Effect.fnUntraced(function* (options: { readonly identity?: Effect.Effect<never, Cause.NoSuchElementError>; readonly retryPolicy?: Schedule.Schedule<unknown> }) {
    const [attempts, clock] = yield* Effect.all([Queue.unbounded<EventTarget & { readonly dialedAt: number }>(), Clock.Clock]);
    const sockets = Layer.succeed(Socket.WebSocketConstructor)(() => {
        const socket = Object.assign(new EventTarget(), { dialedAt: clock.currentTimeMillisUnsafe(), readyState: 0, close: Function.constVoid, send: Function.constVoid });
        Queue.offerUnsafe(attempts, socket);
        return socket;
    });
    const handlers = Device.toLayer({ instance: () => Effect.never, watch: () => Stream.never, crash: () => Effect.never });
    const serving = yield* PeerRegistry.dial(Device, { url: new URL(PATH, 'ws://peers.example'), ...options }).pipe(Effect.provide([handlers, sockets, RpcSerialization.layerJson]), Effect.forkScoped);
    return { serving, attempts, next: Queue.take(attempts).pipe(Effect.tap(() => TestClock.adjust(Duration.zero))) };
});

const logged = (text: string) => Effect.map(TestConsole.logLines, (lines) => lines.filter(Predicate.isString).filter((line) => line.includes(text)));

// --- [TESTS] ---------------------------------------------------------------------------

// --- [LISTENING]

it.live.each([
    { refusal: 'a foreign origin', headers: { origin: 'http://foreign.example' }, authorize: Effect.void, status: 403, retryAfter: undefined },
    { refusal: 'a missing origin', headers: {}, authorize: Effect.void, status: 403, retryAfter: undefined },
    { refusal: 'Unauthorized', authorize: RpcError.of({ _tag: 'Unauthorized' }, PATH), status: 401 },
    { refusal: 'RateLimited', authorize: RpcError.of({ _tag: 'RateLimited', retryAfter: Duration.seconds(15) }, PATH), status: 429, retryAfter: '15' },
    { refusal: 'RateLimited without an end', authorize: RpcError.of({ _tag: 'RateLimited', retryAfter: Duration.infinity }, PATH), status: 429 },
    { refusal: 'InvalidArgument', authorize: RpcError.of({ _tag: 'InvalidArgument', detail: 'missing device' }, PATH), status: 400, detail: 'missing device' },
    { refusal: 'Unavailable', authorize: RpcError.of({ _tag: 'Unavailable', retryAfter: Duration.millis(1500) }, PATH), status: 503, retryAfter: '2' },
])(
    'listen answers $refusal with $status before the WebSocket handshake',
    Effect.fnUntraced(function* ({ headers = { origin: ORIGIN }, authorize, status, retryAfter, detail }) {
        const { http } = yield* serve(PeerRegistry.make(Device, { path: PATH, origin: OriginPolicy.make({ trustedOrigins: [ORIGIN] }), authorize: () => authorize }));
        const response = yield* http.get(PATH, { headers });
        assert.strictEqual(response.status, status);
        assert.strictEqual(response.headers['retry-after'], retryAfter);
        assert.match(response.headers['content-type'] ?? '', /^application\/problem\+json\b/v);
        assert.deepInclude(yield* response.json, { type: 'about:blank', status, ...(detail !== undefined && { detail }) });
    }),
);

it.effect.prop(
    'lists the peers a plain map holds after any run of connecting, replacing, leaving and closing, and ends the call each held by how its connection ended',
    { steps: Arbitrary.array(Arbitrary.schema(Step), { maxLength: 10 }) },
    Effect.fnUntraced(function* ({ steps }) {
        const { listener, url } = yield* serve(devicesByName);
        const start = Effect.fnUntraced(function* (key: string, instance: string) {
            const scope = yield* Effect.flatMap(Effect.scope, Scope.fork);
            const { serving } = yield* dial(url, instance, { identity: Effect.succeed({ name: key, instance }), watch: Stream.never }).pipe(Scope.provide(scope));
            const { client, disconnect } = yield* listener.waitFor(({ identity }) => identity.instance === instance);
            const held = yield* client.watch().pipe(Stream.runDrain, Effect.flip, Effect.forkIn(scope));
            yield* client.instance();
            return { instance, disconnect, held, serving, leave: Scope.close(scope, Exit.void) };
        });
        const ended = Effect.fnUntraced(function* ({ held }: Effect.Success<ReturnType<typeof start>>, code: number) {
            assert.propertyVal((yield* Fiber.join(held)).reason, 'code', code);
        });
        yield* Effect.reduce(
            steps.map((step, at) => ({ step, instance: `${at}` })),
            () => HashMap.empty<string, Effect.Success<ReturnType<typeof start>>>(),
            Effect.fnUntraced(function* (model, { step, instance }) {
                const key = `${step.key % 3}`;
                const present = HashMap.get(model, key);
                const next = yield* Step.match(step, {
                    Connect: Effect.fnUntraced(function* () {
                        const program = yield* start(key, instance);
                        yield* Effect.forEach(Option.toArray(present), (older) => Effect.andThen(ended(older, 4000), Fiber.join(older.serving)), { discard: true });
                        return HashMap.set(model, key, program);
                    }),
                    Leave: () =>
                        Effect.as(
                            Effect.forEach(Option.toArray(present), ({ leave }) => leave),
                            HashMap.remove(model, key),
                        ),
                    Close: () =>
                        Effect.as(
                            Effect.forEach(Option.toArray(present), (peer) => Effect.andThen(peer.disconnect(new Socket.CloseEvent(4001)), ended(peer, 4001))),
                            HashMap.remove(model, key),
                        ),
                });
                const expected = HashMap.toEntries(next).map(([name, program]) => ({ name, instance: program.instance }));
                yield* listener.changes.pipe(
                    Stream.filter((peers) => peers.length === expected.length),
                    Stream.runHead,
                );
                assert.sameDeepMembers(
                    (yield* listener.current).map(({ identity }) => identity),
                    expected,
                );
                assert.deepStrictEqual(
                    HashMap.toValues(next).filter(({ held }) => held.pollUnsafe() !== undefined),
                    [],
                );
                return next;
            }),
        );
    }),
    { arbitrary: { runs: 40 } },
);

it.live(
    'listen hands out the client its transform makes of each peer, told apart by key',
    Effect.fnUntraced(function* () {
        const breaker = yield* CircuitBreaker.make({ tripPolicy: CircuitBreaker.consecutive(1), openDuration: '1 minute' }).pipe(Effect.provide(CircuitBreaker.layerStoreMemory()));
        const { listener, url } = yield* serve(PeerRegistry.make(Device, { path: PATH, identity: { schema: Schema.Struct({ name: Schema.String }), key: Struct.get('name') }, transformClient: (client, { key }) => withCircuitBreaker(Device, client, { breaker, key: () => key }) }));
        yield* Effect.all([dial(url, 'first', { identity: Effect.succeed({ name: 'phone' }) }), dial(url, 'second', { identity: Effect.succeed({ name: 'tablet' }) })]);
        const [phone, tablet] = yield* Effect.all([listener.waitFor(({ key }) => key === 'phone'), listener.waitFor(({ key }) => key === 'tablet')]);
        yield* Effect.exit(phone.client.crash());
        assert.propertyVal((yield* Effect.flip(phone.client.instance())).reason, '_tag', 'Unavailable');
        assert.strictEqual(yield* tablet.client.instance(), 'second');
    }),
);

it.live(
    'listen names the key of a peer in its log lines, and nothing else the peer sent',
    Effect.fnUntraced(function* () {
        const lines = yield* Queue.unbounded<string>();
        yield* Effect.gen(function* () {
            const { listener, url } = yield* serve(devicesByName);
            yield* dial(url, 'first');
            yield* listener.waitFor(({ identity }) => identity.instance === 'first');
            yield* dial(url, 'second', { identity: Effect.succeed({ name: 'phone', instance: 'second', token: 'sent-in-the-query' }) });
            const line = yield* Stream.fromQueue(lines).pipe(
                Stream.filter((text) => text.includes('peer replaced by a newer one of its key')),
                Stream.runHead,
                Effect.flatMap(Effect.fromOption),
            );
            assert.match(line, /\bpeer=phone\b/v);
            assert.notMatch(line, /requests|sent-in-the-query/v);
        }).pipe(Effect.provide(Logger.layer([Logger.map(Logger.formatLogFmt, (text) => Queue.offerUnsafe(lines, text))])), Effect.provideService(References.MinimumLogLevel, 'Debug'));
    }),
);

it.live(
    'listen keeps peers without an identity apart',
    Effect.fnUntraced(function* () {
        const { listener, url } = yield* serve(PeerRegistry.make(Device, { path: PATH }));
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
            PeerRegistry.make(Device, {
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
        const { listener, url } = yield* serve(PeerRegistry.make(Device, { path: PATH, client: { generateRequestId: () => RpcMessage.RequestId(requestId) } }), RpcSerialization.layerNdjsonWith({ maxBufferSize: line.length - 1 }));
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
        const { listener, url } = yield* serve(PeerRegistry.make(Device, { path: PATH, pingInterval }));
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
        yield* dial(url, 'phone', { retryPolicy: Schedule.spaced('10 millis'), identity: Ref.updateAndGet(dials, Number.increment).pipe(Effect.map((count) => ({ name: 'phone', instance: `${count}` }))) });
        const first = yield* listener.waitFor(({ identity }) => identity.instance === '1');
        yield* first.disconnect();
        const second = yield* listener.waitFor(({ identity }) => identity.instance === '2');
        assert.strictEqual(yield* second.client.instance(), 'phone');
    }),
);

it.effect.prop(
    'dial keeps the delay of its policy between two sockets, replaces one that lasted longer as it ends, and stops where a newer peer took over',
    { connections: Schema.NonEmptyArray(Schema.Struct({ millis: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 2000 })), end: Schema.Literals(['error', 1000, 1006, 1008]) })).check(Schema.isMaxLength(6)) },
    Effect.fnUntraced(function* ({ connections }) {
        const { attempts, next, serving } = yield* dialUnanswered({ retryPolicy: Schedule.spaced('1 second') });
        const held = yield* Effect.forEach(
            [...connections, { millis: 5000, end: 4000 } as const],
            Effect.fnUntraced(function* ({ millis, end }) {
                const socket = yield* next;
                socket.dispatchEvent(new Event('open'));
                yield* Effect.andThen(TestClock.adjust(Duration.zero), TestClock.adjust(millis));
                const endedAt = yield* Clock.currentTimeMillis;
                socket.dispatchEvent(end === 'error' ? new Event('error') : new CloseEvent('close', { code: end }));
                yield* TestClock.adjust('1 second');
                return { dialedAt: socket.dialedAt, endedAt };
            }),
        );
        assert.deepStrictEqual(
            Array.zipWith(held, held.slice(1), ({ endedAt }, { dialedAt }) => dialedAt - endedAt),
            connections.map(({ millis }) => Math.max(0, 1000 - millis)),
        );
        assert.deepStrictEqual([serving.pollUnsafe(), yield* Queue.size(attempts)], [Exit.void, 0]);
    }),
);

it.effect(
    'dial spends its policy on refusals and connections cut short, restores it after one that outlasts its delay, logs each failure once, and fails with the last',
    Effect.fnUntraced(function* () {
        const { attempts, next, serving } = yield* dialUnanswered({ retryPolicy: Schedule.max([Schedule.recurs(2), Schedule.spaced('1 second')]) });
        const refuse = Effect.andThen(
            Effect.map(next, (socket) => socket.dispatchEvent(new Event('error'))),
            TestClock.adjust('1 second'),
        );
        const connect = Effect.fnUntraced(function* (lasted: Duration.Input) {
            const socket = yield* next;
            socket.dispatchEvent(new Event('open'));
            yield* TestClock.adjust(lasted);
            socket.dispatchEvent(new CloseEvent('close', { code: 1000 }));
            yield* TestClock.adjust('1 second');
        });
        yield* Effect.all([refuse, connect('10 millis'), connect('1 hour'), connect('10 millis'), refuse], { discard: true });
        yield* TestClock.adjust('1 minute');
        assert.strictEqual(yield* Queue.size(attempts), 0);
        assert.lengthOf(yield* logged('peer connection failed'), 1);
        assert.deepStrictEqual(
            Option.fromUndefinedOr(serving.pollUnsafe()).pipe(
                Option.flatMap(Exit.findErrorOption),
                Option.filter(Socket.isSocketError),
                Option.map(({ reason }) => reason._tag),
            ),
            Option.some('SocketOpenError'),
        );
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
