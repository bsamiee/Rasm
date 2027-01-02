import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { assertDefined, assertInstanceOf, assertNone, assertSome, assertTrue, assertUndefined } from '@effect/vitest/utils';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { Array, type Cause, DateTime, Deferred, Duration, Effect, Fiber, Logger, Option, PlatformError, Queue, Ref, References, Result, Schema, Sink, Stream, Struct } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { RpcSchema, RpcSerialization } from 'effect/rpc';
import { TestClock } from 'effect/testing';
import messages from '#/server-messages.json' with { type: 'json' };

// --- [TYPES] ---------------------------------------------------------------------------

type Connected = Effect.Success<typeof connectClient>;

const Request = Schema.TaggedStruct('Request', { id: Schema.Union([Schema.String, Schema.Finite]), tag: Schema.String, payload: Schema.Unknown });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeLog = Schema.decodeUnknownEffect(Schema.Array(Schema.Unknown));
const decodeRequest = Schema.decodeUnknownResult(Request);
const encodeMessage = Schema.encodeSync(Schema.fromJsonString(Schema.Json));

const rewritten = <S extends Schema.Top & { readonly DecodingServices: never; readonly EncodingServices: never }>(schema: S, message: unknown) => {
    const codec = Schema.toCodecJson(schema);
    return Schema.encodeSync(codec)(Schema.decodeUnknownSync(codec, { onExcessProperty: 'error' })(message));
};

// --- [FIXTURES] ------------------------------------------------------------------------

const SESSION = '00000000-0000-4000-8000-000000000042';
const OTHER_SESSION = '00000000-0000-4000-8000-000000000043';
const INSTANCE_42 = Schema.decodeSync(Instance.fields.instance)('42@100');
const REPLACEMENT = Schema.decodeSync(Instance.fields.instance)('42@200');
const APP = { name: 'Canvas', identifier: 'example.canvas', url: 'file:///Applications/Canvas.app/', activationPolicy: 'regular' } as const;
const RUNNING = { _tag: 'running', active: false, status: { _tag: 'responding' }, windows: [] } as const;
const PROCESS = { ...Struct.pick(APP, ['identifier', 'url']), instance: INSTANCE_42, state: RUNNING, listeningPorts: [] } as const;
const WATCHED = { ...PROCESS, language: 'en', referenceScope: SESSION } as const;
const ACTIVE = { instance: INSTANCE_42, mode: 'active' } as const;
const LISTED = { _tag: 'installations', installations: [APP], unreadable: [] } as const;
const INSTANCES = { _tag: 'instances', read: [PROCESS] } as const;
const READY = [LISTED, INSTANCES] as const;
const LAUNCHED = { _tag: 'launched', instance: PROCESS.instance, identifier: APP.identifier, created: true, replacedOnDisk: false } as const;
const FAILURE = { _tag: 'AutomationError', reason: 'notOpen', values: ['document'], message: 'document not open', recoverySuggestion: 'choose a sample', cause: { name: 'TestDomain', message: 'sandbox denied' } } as const;
const FIRST_INVENTORY_FAILURE = { _tag: 'AutomationError', reason: 'notOnConsole', values: [], message: 'instances not on console' } as const;
const SECOND_FAILURE = { _tag: 'AutomationError', reason: 'noChangeSeen', values: [], message: 'palette unchanged' } as const;
const MISSING = PlatformError.systemError({ _tag: 'NotFound', module: 'ChildProcessSpawner', method: 'spawn', description: 'automation-server absent' });
const CAPACITY = { _tag: 'JSONRPCError', reason: 'atCapacity', values: [], message: 'at capacity' } as const;
const ENDED = { domain: 'AutomationError', reason: 'ended', message: 'automation-server ended' } as const;
const SIGNALLED = { _tag: 'signal', signal: 11 } as const;
const UNDECODED = { logLevel: 'Error', text: 'server push decode failed' } as const;

const changed = (sequence: number, change: Schema.JsonObject, { referenceScope = SESSION, instance = INSTANCE_42 }: { readonly referenceScope?: string | undefined; readonly instance?: Instance['instance'] } = {}) => ({
    _tag: 'changed',
    referenceScope,
    read: { instance, sequence, at: '2026-01-02T03:04:05.000Z', change },
});

const announced = (sequence: number, from?: Parameters<typeof changed>[2]) => changed(sequence, { _tag: 'announced', text: `change ${sequence}` }, from);

const fakeServerProcess = Effect.gen(function* () {
    const [requests, output, diagnostics, exit] = yield* Effect.all([Queue.unbounded<typeof Request.Type>(), Queue.unbounded<string, Cause.Done>(), Queue.unbounded<Uint8Array, Cause.Done>(), Deferred.make<ChildProcessSpawner.ExitCode>()]);
    const parser = RpcSerialization.ndJsonRpc().makeUnsafe();
    const send = (message: Schema.Json) => Queue.offer(output, `${encodeMessage(message)}\n`);
    const stdout = Stream.fromQueue(output).pipe(Stream.encodeText);
    const exitCode = Deferred.await(exit);
    const close = exit.pipe(Deferred.succeed(ChildProcessSpawner.ExitCode(1)), Effect.andThen(Queue.end(diagnostics)), Effect.andThen(Queue.end(output)));
    const handle = ChildProcessSpawner.makeHandle({
        pid: ChildProcessSpawner.ProcessId(1),
        exitCode,
        exitStatus: Effect.map(exitCode, (code) => ({ _tag: 'Exited', code })),
        isRunning: exit.pipe(
            Deferred.isDone,
            Effect.map((done) => !done),
        ),
        kill: () => Effect.asVoid(close),
        stdin: Sink.forEach((bytes: Uint8Array) =>
            Queue.offerAll(
                requests,
                Array.filterMap(parser.decode(bytes), (value) => decodeRequest(value)),
            ),
        ),
        stdout,
        stderr: Stream.fromQueue(diagnostics),
        all: stdout,
        getInputFd: () => Sink.drain,
        getOutputFd: () => Stream.empty,
        unref: Effect.succeed(Effect.void),
    });
    return {
        handle,
        take: Queue.take(requests),
        close,
        writeDiagnostics: (...chunks: readonly Uint8Array[]) => Queue.offerAll(diagnostics, chunks),
        push: (id: string | number, ...values: readonly Schema.Json[]) => send({ jsonrpc: '2.0', id, chunk: true, result: values }),
        respond: (id: string | number, result: Schema.Json = null) => send({ jsonrpc: '2.0', id, result }),
        refuse: (id: string | number) => send({ jsonrpc: '2.0', id, error: { _tag: 'Cause', code: 0, message: CAPACITY.message, data: [{ _tag: 'Fail', error: CAPACITY }] } }),
    };
});

const makeClient = (executable: string) =>
    Effect.map(Queue.unbounded<Logger.Options<unknown>>(), (logs) => ({
        client: AutomationClient.make(executable).pipe(Effect.provideService(References.MinimumLogLevel, 'Warn'), Effect.provideService(Logger.CurrentLoggers, new Set([Logger.make((entry) => Queue.offerUnsafe(logs, entry))]))),
        log: Effect.flatMap(Queue.take(logs), ({ logLevel, message }) => Effect.map(decodeLog(message), ([text]) => ({ logLevel, text }))),
    }));

const openClient = Effect.gen(function* () {
    const [peers, command, { client, log }] = yield* Effect.all([Queue.unbounded<Effect.Success<typeof fakeServerProcess>>(), Ref.make<Effect.Effect<Effect.Success<typeof fakeServerProcess>, PlatformError.PlatformError>>(fakeServerProcess), makeClient('/Applications/Automation.app/Contents/MacOS/automation-server')]);
    const spawner = ChildProcessSpawner.make(() =>
        command.pipe(
            Ref.get,
            Effect.flatten,
            Effect.tap((peer) => Queue.offer(peers, peer)),
            Effect.map(Struct.get('handle')),
        ),
    );
    const started = yield* Effect.forkChild(Effect.provideService(client, ChildProcessSpawner.ChildProcessSpawner, spawner), { startImmediately: true });
    const peer = yield* Queue.take(peers);
    const subscription = yield* peer.take;
    assert.strictEqual(subscription.tag, 'subscribe');
    const restart = Effect.gen(function* () {
        yield* peer.close;
        assert.deepStrictEqual(yield* log, { logLevel: 'Warn', text: 'server connection ended, resubscribing' });
        assert.strictEqual(yield* Queue.size(peers), 0);
        yield* TestClock.adjust('5 seconds');
    });
    return { started, peer, subscription: subscription.id, peers, log, restart, removeExecutable: Ref.set(command, Effect.fail(MISSING)) };
});

const connectClient = Effect.gen(function* () {
    const opened = yield* openClient;
    yield* opened.peer.push(opened.subscription, ...READY);
    const client = yield* Fiber.join(opened.started);
    return { ...opened, client };
});

const hear = Effect.fnUntraced(function* ({ client, peer, subscription }: Pick<Connected, 'client' | 'peer' | 'subscription'>, ...pushes: readonly Schema.JsonObject[]) {
    const elsewhere = yield* client.events.pipe(
        Stream.filter(({ event }) => event.instance === REPLACEMENT),
        Stream.runHead,
        Effect.forkChild({ startImmediately: true }),
    );
    yield* peer.push(subscription, ...pushes, announced(1, { instance: REPLACEMENT }));
    yield* Fiber.join(elsewhere);
});

const launch = Effect.fnUntraced(function* (events: readonly Schema.Json[], payload?: Parameters<Effect.Success<typeof connectClient>['client']['launch']>[0]) {
    const { client, peer } = yield* connectClient;
    const notified = yield* Ref.make<readonly string[]>([]);
    const launching = yield* client.launch(payload ?? { url: new URL(APP.url) }, ({ instance }) => Ref.update(notified, Array.append(instance))).pipe(Effect.result, Effect.forkChild({ startImmediately: true }));
    const request = yield* peer.take;
    yield* Effect.forEach(events, (event) => peer.push(request.id, event), { discard: true });
    yield* peer.respond(request.id);
    const result = yield* Fiber.join(launching);
    return { request, result, notified: yield* Ref.get(notified) };
});

const watch = Effect.fnUntraced(function* ({ client, peer }: Pick<Connected, 'client' | 'peer'>, reply: Schema.JsonObject = WATCHED, request: Parameters<Connected['client']['watch']>[0] = ACTIVE) {
    const watching = yield* client.watch(request).pipe(Effect.forkChild({ startImmediately: true }));
    const { id, tag, payload } = yield* peer.take;
    assert.deepStrictEqual([tag, payload], ['watch', request]);
    yield* peer.respond(id, reply);
    const observed = yield* Fiber.join(watching);
    return { connection: observed.connection, watch: observed.watch, referenceScope: observed.watched.referenceScope };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('AutomationRpcs', () => {
    const reference = { session: SESSION, slot: 0 };
    const marker = { _tag: 'textMarker', bytes: 'AQI=' };
    const range = { _tag: 'textMarkerRange', start: 'AA==', end: 'AQ==' };
    const parameter = {
        _tag: 'list',
        values: [
            { _tag: 'scalar', value: false },
            marker,
            range,
            {
                _tag: 'list',
                values: [
                    { _tag: 'element', ref: reference },
                    { _tag: 'element', ref: 7 },
                ],
            },
        ],
    };
    const source = { _tag: 'windows', numbers: [101] };
    const presentation = { hides: true, hidesOthers: false, isForPrinting: false, promptsUserIfNeeded: true, addsToRecentItems: false, requiresUniversalLinks: true, restoresState: false };
    const stylus = { pointingDevice: 'eraser', deviceID: 1, pointingDeviceID: 2, tabletID: 3, systemTabletID: 4, vendorID: 5, vendorPointingDeviceType: 6, pointingDeviceSerialNumber: 7, uniqueID: 8 };
    const steps = [
        { _tag: 'pointer', pointer: { at: [11, 22], pressure: 0.5, tilt: [-1, 1], rotation: 40, tangentialPressure: -0.5, absoluteZ: 7 }, path: [{ at: [13, 24], rotation: 0 }], stylus, count: 2, button: 'none', modifiers: [] },
        { _tag: 'pointer', pointer: [13, 24], by: [0, 0, -2], modifiers: [] },
        { _tag: 'press', at: 7, action: 'AXRaise' },
    ];
    const requests = [
        ...messages.requests,
        { method: 'launch', params: { url: APP.url, documents: [], arguments: [], environment: {}, new: false, openParameters: {}, presentation, within: 0 } },
        { method: 'act', params: { instance: INSTANCE_42, steps, observe: ['foreground'], record: { source, keyFrameLimit: 2, maxFrameRate: 29.97 } } },
        { method: 'capture', params: { instance: INSTANCE_42, source, mode: { _tag: 'recording', keyFrameLimit: 2, duration: 500, maxFrameRate: 24 } } },
        { method: 'capture', params: { instance: INSTANCE_42, source, mode: { _tag: 'still', annotations: [], names: true, labelPolicy: { maxWords: 3 } } } },
        { method: 'query', params: { instance: INSTANCE_42, query: { matching: { subrole: 'AXDialog', attributes: { AXModal: true, AXTitle: 'Save' } } } } },
        { method: 'query', params: { instance: INSTANCE_42, query: { parameterized: { _tag: 'attribute', name: 'AXTextOperation', parameter } } } },
    ];
    const color = { _tag: 'color', value: { kCGColorSpace: 15, kCGColorContentHeadroom: 1, kCGColorComponents: [1, 0.5, 0.25, 1] } };
    const path = { _tag: 'path', elements: [{ move: { _0: [1, 2] } }, { line: { _0: [3, 4] } }, { quadratic: { control: [5, 6], end: [7, 8] } }, { cubic: { first: [9, 10], second: [11, 12], end: [13, 14] } }, { close: {} }] };
    const observation = { _tag: 'value', value: { _tag: 'list', values: [color, path, marker, range] } };
    const spaces = [{ id: '5', shown: true, name: 'Desktop', owners: [42], level: -1, compatibilityID: 17 }];
    const windows = [
        {
            number: 101,
            frame: [
                [10, 20],
                [300, 400],
            ],
            onScreen: true,
            presented: true,
            spaces,
        },
    ];
    const responses = [...messages.responses, { method: 'query', result: { matches: [], visited: 1, limits: [], parameterized: { reference, observation } } }, { method: 'watch', result: { ...WATCHED, state: { ...RUNNING, windows } } }].map(({ method, result }) => {
        const { successSchema } = Option.getOrThrow(Option.fromUndefinedOr(AutomationRpcs.requests.get(method)));
        return { method, result, schema: RpcSchema.isStreamSchema(successSchema) ? successSchema.success : successSchema };
    });

    it.each(requests)('writes a $method request as the server reads it', ({ method, params }) => {
        const rpc = AutomationRpcs.requests.get(method);
        assertDefined(rpc);
        assert.deepStrictEqual<unknown>(rewritten(rpc.payloadSchema, params), params);
    });

    it.each(responses)('reads every field of a $method response', ({ schema, result }) => {
        assert.deepStrictEqual<unknown>(rewritten(schema, result), result);
    });

    it.each(messages.pushes)('reads every field of a pushed $_tag event', (event) => {
        assert.deepStrictEqual<unknown>(rewritten(AutomationRpcs.Event, event), event);
    });

    it.each(messages.failures)('reads every field of the failure "$message"', (failure) => {
        assert.deepStrictEqual<unknown>(rewritten(AutomationError.Thrown, failure), failure);
    });
});

describe('AutomationClient subscription', () => {
    it.effect.each([
        { first: LISTED, second: INSTANCES, firstValues: ['Canvas'], secondValues: ['42@100'] },
        { first: INSTANCES, second: LISTED, firstValues: ['42@100'], secondValues: ['Canvas'] },
    ])(
        'waits for each inventory independently when $first._tag arrives first',
        Effect.fnUntraced(function* ({ first, second, firstValues, secondValues }) {
            const { peer, subscription, started } = yield* openClient;
            const client = yield* Fiber.join(started);
            const pending = yield* Effect.all({
                installations: client.installed.get.pipe(
                    Effect.map(({ installations }) => installations.map(Struct.get('name'))),
                    Effect.forkChild({ startImmediately: true }),
                ),
                instances: client.instances.get.pipe(
                    Effect.map(({ entries }) => entries.map(Struct.get('instance'))),
                    Effect.forkChild({ startImmediately: true }),
                ),
            });
            yield* peer.push(subscription, first);
            assert.deepStrictEqual(yield* Fiber.join(pending[first._tag]), firstValues);
            assertUndefined(pending[second._tag].pollUnsafe());
            yield* peer.push(subscription, second);
            assert.deepStrictEqual(yield* Fiber.join(pending[second._tag]), secondValues);
        }),
    );

    it.effect(
        'fails to start when the server process cannot open',
        Effect.fnUntraced(function* () {
            const { client } = yield* makeClient('automation-server');
            const spawner = ChildProcessSpawner.make(() => Effect.fail(MISSING));
            const error = yield* Effect.flip(Effect.provideService(client, ChildProcessSpawner.ChildProcessSpawner, spawner));
            assert.deepStrictEqual({ tag: error._tag, reason: error.reason._tag }, { tag: 'RpcClientError', reason: 'SocketOpenError' });
        }),
    );

    it.live(
        'keeps its last readings past every push it cannot read, and reads one longer than the 16 MiB a line may hold by default',
        Effect.fnUntraced(function* () {
            const { client: opening, log } = yield* makeClient(fileURLToPath(import.meta.resolve('#/sample-server')));
            const client = yield* opening;
            const listed = yield* client.installed.changes.pipe(
                Stream.filter(({ installations }) => installations.some(({ name }) => name.length === 17 * 2 ** 20)),
                Stream.runHead,
            );
            assert.isTrue(Option.isSome(listed));
            assert.deepStrictEqual(yield* Effect.all(Array.replicate(log, 4)), [{ logLevel: 'Warn', text: 'instances read failed' }, { logLevel: 'Warn', text: 'session read failed' }, { logLevel: 'Warn', text: 'event read failed' }, UNDECODED]);
            assert.deepStrictEqual((yield* client.instances.get).entries.map(Struct.get('instance')), ['42@1700000000']);
            assert.deepStrictEqual(yield* client.session, Option.some({ onConsole: false, locked: true, asleep: true, secureInput: { frontmostWhenEnabled: 4242 } }));
        }, Effect.provide(layer)),
    );

    it.effect(
        'reports the first instance failure while installations and diagnostics work, then accepts a later inventory',
        Effect.fnUntraced(function* () {
            const { peer, subscription, started, log } = yield* openClient;
            const client = yield* Fiber.join(started);
            const diagnostic = new TextEncoder().encode('{"severity_text":"INFO","body":"starting"}\r\n{"severity_text":"ERROR","body":"⌘ unavailable"}\nplain startup diagnostic\n');
            const split = diagnostic.findIndex((byte) => byte > 127) + 1;
            yield* peer.writeDiagnostics(diagnostic.subarray(0, split), diagnostic.subarray(split));
            assert.deepStrictEqual(yield* Effect.all([log, log]), [
                { logLevel: 'Error', text: '⌘ unavailable' },
                { logLevel: 'Warn', text: 'plain startup diagnostic' },
            ]);
            const reading = yield* client.instances.get.pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
            const listing = yield* client.installed.get.pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
            yield* peer.push(subscription, { ...LISTED, installations: 'malformed' });
            assert.deepStrictEqual(yield* log, UNDECODED);
            assert.deepStrictEqual((yield* Fiber.join(listing)).reason, { _tag: 'invalidReply' });
            assertUndefined(reading.pollUnsafe());
            yield* peer.push(subscription, LISTED, { _tag: 'instances', read: { $error: FIRST_INVENTORY_FAILURE } });
            assert.deepStrictEqual(yield* log, { logLevel: 'Warn', text: 'instances read failed' });
            assert.deepStrictEqual((yield* client.installed.get).installations.map(Struct.get('name')), ['Canvas']);
            const failure = yield* Fiber.join(reading);
            assert.deepStrictEqual({ reason: failure.reason, message: failure.message }, { reason: { _tag: 'notOnConsole' }, message: 'instances not on console' });
            const diagnostics = yield* client.diagnostics({ folders: [], limit: 3, find: 'app launch' }).pipe(Effect.forkChild({ startImmediately: true }));
            const request = yield* peer.take;
            assert.deepStrictEqual({ tag: request.tag, payload: request.payload }, { tag: 'diagnostics', payload: { folders: [], limit: 3, find: 'app launch' } });
            const logs = [{ file: '/tmp/app.log', text: 'app launch at 09:12' }];
            yield* peer.respond(request.id, { reports: [], samples: [], logs, unified: [], unreadable: [] });
            assert.deepStrictEqual((yield* Fiber.join(diagnostics)).logs, logs);
            yield* peer.push(subscription, INSTANCES);
            const recovered = yield* client.instances.changes.pipe(Stream.runHead);
            assert.deepStrictEqual(
                Option.map(recovered, ({ entries }) => entries.map(Struct.get('instance'))),
                Option.some(['42@100']),
            );
            assert.deepStrictEqual((yield* client.instances.get).entries.map(Struct.get('instance')), ['42@100']);
        }),
    );

    it.effect(
        'waits for one process generation to appear and then disappear',
        Effect.fnUntraced(function* () {
            const { peer, subscription, client } = yield* connectClient;
            const exit = yield* Effect.forkChild(client.awaitExit(REPLACEMENT), { startImmediately: true });
            const listed = yield* client.follow(REPLACEMENT).pipe(Stream.filter(Option.isSome), Stream.runHead, Effect.forkChild({ startImmediately: true }));
            yield* peer.push(subscription, { ...INSTANCES, read: [PROCESS, { ...PROCESS, instance: REPLACEMENT }] });
            yield* Fiber.join(listed);
            assertUndefined(exit.pollUnsafe());
            yield* peer.push(subscription, INSTANCES);
            yield* Fiber.join(exit);
        }),
    );

    it.effect.each([
        { unread: 'a failure', push: { _tag: 'instances', read: { $error: FIRST_INVENTORY_FAILURE } }, line: { logLevel: 'Warn', text: 'instances read failed' } },
        { unread: 'a push it cannot read', push: { _tag: 'instances', read: 'malformed' }, line: UNDECODED },
    ] as const)(
        'keeps the last inventory and its watches past $unread, but lists no process until the next one arrives',
        Effect.fnUntraced(function* ({ push, line }) {
            const connected = yield* connectClient;
            const { client, log } = connected;
            const held = yield* watch(connected);
            assert.isTrue((yield* client.instances.get).isRunning(INSTANCE_42));
            const listing = yield* client.instances.changes.pipe(
                Stream.map(({ entries }) => entries.map(Struct.get('instance'))),
                Stream.take(2),
                Stream.runCollect,
                Effect.forkChild({ startImmediately: true }),
            );
            assertSome(
                Option.map(client.instances.latest, ({ entries }) => entries.map(Struct.get('instance'))),
                [INSTANCE_42],
            );
            yield* hear(connected, push);
            assert.deepStrictEqual(yield* log, line);
            assert.deepStrictEqual(client.instances.latest, Option.none());
            assert.isTrue((yield* client.instances.get).isRunning(INSTANCE_42));
            assertSome(client.watchId(INSTANCE_42), held);
            yield* hear(connected, { ...INSTANCES, read: [PROCESS, { ...PROCESS, instance: REPLACEMENT }] });
            assert.deepStrictEqual(yield* Fiber.join(listing), [[INSTANCE_42], [INSTANCE_42, REPLACEMENT]]);
            assertSome(
                Option.map(client.instances.latest, ({ entries }) => entries.map(Struct.get('instance'))),
                [INSTANCE_42, REPLACEMENT],
            );
        }),
    );

    it.effect(
        'requires a source session and labels a change with the local watch only after confirmation',
        Effect.fnUntraced(function* () {
            const connected = yield* connectClient;
            const { peer, subscription, client, log } = connected;
            const waiting = client.events.pipe(Stream.runHead, Effect.flatMap(Effect.fromOption), Effect.forkChild({ startImmediately: true }));
            const expected = { connection: 1, referenceScope: SESSION, event: { instance: INSTANCE_42, sequence: 17, at: DateTime.makeUnsafe('2026-01-02T03:04:05.000Z'), change: { _tag: 'announced', text: 'change 17' } } };
            const before = yield* waiting;
            yield* peer.push(subscription, { ...INSTANCES, read: [{ ...PROCESS, language: 'en' }] }, Struct.omit(announced(15), ['referenceScope']), announced(16, { referenceScope: 'session 42' }), announced(17));
            assert.deepStrictEqual<unknown>(yield* Fiber.join(before), { ...expected, watch: Option.none() });
            assert.deepStrictEqual(yield* Effect.all([log, log]), [UNDECODED, UNDECODED]);
            assertNone(client.watchId(INSTANCE_42));
            const held = yield* watch(connected);
            const after = yield* waiting;
            yield* peer.push(subscription, announced(17));
            assert.deepStrictEqual<unknown>(yield* Fiber.join(after), { ...expected, watch: Option.some(held.watch) });
        }),
    );

    it.effect(
        'subscribes again after the server ends, publishing through the same references',
        Effect.fnUntraced(function* () {
            const connected = yield* connectClient;
            const { client, peers, restart } = connected;
            const connections = yield* client.connections.pipe(Stream.take(2), Stream.runCollect, Effect.forkChild({ startImmediately: true }));
            assert.isTrue((yield* client.instances.get).isRunning(INSTANCE_42));
            yield* watch(connected);
            yield* restart;
            assertNone(client.watchId(INSTANCE_42));
            assert.deepStrictEqual(client.instances.latest, Option.none());
            const next = yield* Queue.take(peers);
            const request = yield* next.take;
            assert.strictEqual(request.tag, 'subscribe');
            yield* next.push(request.id, { ...LISTED, installations: [{ ...APP, name: 'Canvas Restored' }] });
            const names = yield* client.installed.changes.pipe(
                Stream.map(({ installations }) => installations.map(Struct.get('name'))),
                Stream.filter((entries) => entries.includes('Canvas Restored')),
                Stream.take(1),
                Stream.runCollect,
            );
            assert.deepStrictEqual(names, [['Canvas Restored']]);
            assert.deepStrictEqual(yield* Fiber.join(connections), [1, 2]);
            const fresh = yield* Effect.forkChild(client.instances.get, { startImmediately: true });
            assertUndefined(fresh.pollUnsafe());
            yield* next.push(request.id, { ...INSTANCES, read: [{ ...PROCESS, instance: REPLACEMENT }] });
            assert.deepStrictEqual((yield* Fiber.join(fresh)).running.map(Struct.get('instance')), [REPLACEMENT]);
            assertSome(
                Option.map(client.instances.latest, ({ running }) => running.map(Struct.get('instance'))),
                [REPLACEMENT],
            );
        }),
    );

    it.effect.each([
        {
            name: 'the restarted server exits before answering',
            expected: ENDED,
            finish: Effect.fnUntraced(function* ({ peer, subscription, peers, restart }: Effect.Success<typeof openClient>) {
                yield* peer.push(subscription, LISTED);
                yield* restart;
                const next = yield* Queue.take(peers);
                yield* next.take;
                yield* next.close;
            }),
        },
        {
            name: 'the executable disappears before restart',
            expected: ENDED,
            finish: Effect.fnUntraced(function* ({ peer, subscription, removeExecutable, restart }: Effect.Success<typeof openClient>) {
                yield* peer.push(subscription, LISTED);
                yield* removeExecutable;
                yield* restart;
            }),
        },
        { name: 'the subscription finishes on a live connection', expected: ENDED, finish: ({ peer, subscription }: Effect.Success<typeof openClient>) => peer.respond(subscription) },
        { name: 'the server refuses the subscription', expected: { domain: 'JSONRPCError', reason: 'atCapacity', message: 'at capacity' }, finish: ({ peer, subscription }: Effect.Success<typeof openClient>) => peer.refuse(subscription) },
    ] as const)(
        'ends pending inventory and process waits when $name',
        Effect.fnUntraced(function* ({ finish, expected }) {
            const opened = yield* openClient;
            const client = yield* Fiber.join(opened.started);
            const watching = yield* client.ended.pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
            const reading = yield* client.instances.get.pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
            const exiting = yield* client.awaitExit(INSTANCE_42).pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
            yield* finish(opened);
            const failures = yield* Effect.all([Fiber.join(watching), Fiber.join(reading), Fiber.join(exiting)]);
            assert.deepStrictEqual(
                failures.map((failure) => {
                    assertInstanceOf(failure, AutomationError);
                    return { domain: failure.domain, reason: failure.reason._tag, message: failure.message };
                }),
                [expected, expected, expected],
            );
        }),
    );
});

describe('AutomationClient.watch', () => {
    it.effect(
        'holds what arrives before its reply, publishes the changes of its own session in order, and holds up no other process',
        Effect.fnUntraced(function* () {
            const connected = yield* connectClient;
            const { client, peer, subscription } = connected;
            const heard = yield* client.events.pipe(
                Stream.filter(({ event }) => event.instance === INSTANCE_42),
                Stream.take(3),
                Stream.runCollect,
                Effect.forkChild({ startImmediately: true }),
            );
            const watching = yield* client.watch(ACTIVE).pipe(Effect.forkChild({ startImmediately: true }));
            const { id } = yield* peer.take;
            yield* hear(connected, announced(1), announced(90, { referenceScope: OTHER_SESSION }), announced(2));
            assertNone(client.watchId(INSTANCE_42));
            yield* peer.respond(id, WATCHED);
            const { watch: held } = yield* Fiber.join(watching);
            yield* peer.push(subscription, announced(91, { referenceScope: OTHER_SESSION }), announced(3));
            assert.deepStrictEqual(
                (yield* Fiber.join(heard)).map((received) => [received.connection, received.referenceScope, received.watch, received.event.sequence]),
                [1, 2, 3].map((sequence) => [1, SESSION, Option.some(held), sequence]),
            );
        }),
    );

    it.effect(
        'drops only unconfirmed changes after the server refuses the first watch',
        Effect.fnUntraced(function* () {
            const connected = yield* connectClient;
            const { client, peer, subscription } = connected;
            const heard = yield* client.events.pipe(Stream.take(2), Stream.runCollect, Effect.forkChild({ startImmediately: true }));
            const watching = yield* client.watch(ACTIVE).pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
            const { id } = yield* peer.take;
            yield* hear(connected, announced(90), { ...INSTANCES, read: [PROCESS, { ...PROCESS, instance: REPLACEMENT }] });
            assert.isTrue((yield* client.instances.get).isRunning(REPLACEMENT));
            yield* peer.refuse(id);
            assert.strictEqual((yield* Fiber.join(watching)).message, CAPACITY.message);
            assertNone(client.watchId(INSTANCE_42));
            const current = yield* watch(connected);
            yield* peer.push(subscription, announced(1));
            assert.deepStrictEqual(
                (yield* Fiber.join(heard)).map((received) => [received.event.instance, received.watch, received.event.sequence]),
                [
                    [REPLACEMENT, Option.none(), 1],
                    [INSTANCE_42, Option.some(current.watch), 1],
                ],
            );
        }),
    );

    it.effect(
        'fails where the process exits before its reply, after publishing both reports of that exit and nothing else',
        Effect.fnUntraced(function* () {
            const connected = yield* connectClient;
            const { client, peer } = connected;
            const heard = yield* client.events.pipe(Stream.take(3), Stream.runCollect, Effect.forkChild({ startImmediately: true }));
            const watching = yield* client.watch(ACTIVE).pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
            const { id } = yield* peer.take;
            yield* hear(
                connected,
                changed(7, { _tag: 'closed', container: 1, kind: 'dialog' }),
                changed(8, { _tag: 'exited', termination: { ...SIGNALLED, reportPending: true } }),
                { ...INSTANCES, read: [{ ...PROCESS, state: { _tag: 'exited', termination: SIGNALLED } }] },
                changed(9, { _tag: 'exited', termination: SIGNALLED }),
            );
            yield* peer.respond(id, WATCHED);
            assertTrue(AutomationError.hasReason('ended')(yield* Fiber.join(watching)));
            assertNone(client.watchId(INSTANCE_42));
            assert.deepStrictEqual(
                (yield* Fiber.join(heard)).map(({ event }) => [event.instance, event.sequence]),
                [
                    [INSTANCE_42, 8],
                    [INSTANCE_42, 9],
                    [REPLACEMENT, 1],
                ],
            );
        }),
    );

    it.effect.each([
        { name: 'the same watch to another mode of its session', isKept: true, renew: (connected: Connected) => watch(connected, WATCHED, { instance: INSTANCE_42, mode: 'passive' }) },
        { name: 'a new watch to a session that took over', isKept: false, renew: (connected: Connected) => watch(connected, { ...WATCHED, referenceScope: OTHER_SESSION }, { instance: INSTANCE_42, mode: 'passive' }) },
        {
            name: 'a new watch to a process released since, before the release is answered',
            isKept: false,
            renew: Effect.fnUntraced(function* (connected: Connected) {
                const releasing = yield* connected.client.release({ instance: INSTANCE_42 }).pipe(Effect.forkChild({ startImmediately: true }));
                const { id, tag } = yield* connected.peer.take;
                assert.strictEqual(tag, 'release');
                assertNone(connected.client.watchId(INSTANCE_42));
                yield* connected.peer.respond(id);
                yield* Fiber.join(releasing);
                return yield* watch(connected);
            }),
        },
        {
            name: 'a new watch to a server that started again',
            isKept: false,
            renew: Effect.fnUntraced(function* ({ client, peers, peer: first, restart }: Connected) {
                const releasing = yield* client.release({ instance: INSTANCE_42 }).pipe(Effect.exit, Effect.forkChild({ startImmediately: true }));
                assert.strictEqual((yield* first.take).tag, 'release');
                yield* restart;
                const peer = yield* Queue.take(peers);
                assert.strictEqual((yield* peer.take).tag, 'subscribe');
                assertNone(client.watchId(INSTANCE_42));
                const renewed = yield* watch({ client, peer });
                yield* Fiber.join(releasing);
                assert.strictEqual(renewed.connection, 2);
                return renewed;
            }),
        },
    ])(
        'gives $name',
        Effect.fnUntraced(function* ({ renew, isKept }) {
            const connected = yield* connectClient;
            const first = yield* watch(connected);
            const second = yield* renew(connected);
            assert.strictEqual(second.watch === first.watch, isKept);
            assertSome(connected.client.watchId(INSTANCE_42), second);
        }),
    );

    it.effect(
        'keeps a watch whose change of mode the server refuses',
        Effect.fnUntraced(function* () {
            const connected = yield* connectClient;
            const { client, peer } = connected;
            const held = yield* watch(connected);
            const changing = yield* client.watch({ instance: INSTANCE_42, mode: 'passive' }).pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
            yield* Effect.flatMap(peer.take, ({ id }) => peer.refuse(id));
            assert.strictEqual((yield* Fiber.join(changing)).message, CAPACITY.message);
            assertSome(client.watchId(INSTANCE_42), held);
        }),
    );

    it.effect(
        'asks the server nothing for a mode and a session its inventory already shows',
        Effect.fnUntraced(function* () {
            const connected = yield* connectClient;
            const { client, peer } = connected;
            const held = yield* watch(connected);
            yield* hear(connected, { ...INSTANCES, read: [WATCHED] });
            const again = yield* Effect.raceFirst(
                client.watch(ACTIVE),
                Effect.flatMap(peer.take, ({ tag }) => Effect.die(new Error(`unexpected ${tag}`))),
            );
            assert.deepStrictEqual([again.connection, again.watch, again.watched.referenceScope], [held.connection, held.watch, SESSION]);
        }),
    );
});

describe('AutomationClient.act', () => {
    it.effect(
        'dies on a reply it cannot read, which tells no caller whether the steps ran',
        Effect.fnUntraced(function* () {
            const { client, peer } = yield* connectClient;
            const acting = yield* client.act({ instance: INSTANCE_42, steps: [{ _tag: 'press', at: 4 }] }).pipe(Effect.catchDefect(Effect.succeed), Effect.forkChild({ startImmediately: true }));
            yield* Effect.flatMap(peer.take, ({ id }) => peer.respond(id, { outcomes: 0 }));
            assertTrue(Schema.isSchemaError(yield* Fiber.join(acting)));
        }),
    );
});

describe('AutomationClient.launch', () => {
    it.effect(
        'launches a lone URL with empty options and receives the instance alone',
        Effect.fnUntraced(function* () {
            const { request, result } = yield* launch([LAUNCHED]);
            assert.deepStrictEqual({ tag: request.tag, payload: request.payload }, { tag: 'launch', payload: { url: APP.url, documents: [], arguments: [], environment: {}, new: false, openParameters: {} } });
            assert.deepStrictEqual(yield* Effect.fromResult(result), { ...LAUNCHED, opened: Option.none(), state: Option.none(), activation: Option.none(), failed: [] });
        }),
    );

    it.effect(
        'opens a document with explicit activation in the selected process generation',
        Effect.fnUntraced(function* () {
            const { request, result, notified } = yield* launch(
                [
                    { ...LAUNCHED, instance: REPLACEMENT, created: false },
                    { _tag: 'state', state: RUNNING },
                    { _tag: 'failed', failure: FAILURE },
                    { _tag: 'opened', reply: { shapes: 3 } },
                    { _tag: 'activated', activation: { _tag: 'foreground' } },
                    { _tag: 'state', state: { ...RUNNING, active: true } },
                    { _tag: 'failed', failure: SECOND_FAILURE },
                ],
                { url: new URL(APP.url), instance: REPLACEMENT, documents: [new URL('file:///tmp/drawing.canvas')], openParameters: { mode: 'editing' }, activate: true, within: Duration.millis(3650) },
            );
            assert.deepStrictEqual({ tag: request.tag, payload: request.payload }, { tag: 'launch', payload: { url: APP.url, instance: '42@200', documents: ['file:///tmp/drawing.canvas'], arguments: [], environment: {}, new: false, openParameters: { mode: 'editing' }, activate: true, within: 3650 } });
            const { failed, ...opened } = yield* Effect.fromResult(result);
            assert.deepStrictEqual(opened, {
                _tag: 'launched',
                instance: REPLACEMENT,
                identifier: APP.identifier,
                created: false,
                replacedOnDisk: false,
                state: Option.some({ ...RUNNING, active: true }),
                opened: Option.some({ shapes: 3 }),
                activation: Option.some(Result.succeed(Instance.ActivationState.cases.foreground.make({}))),
            });
            assert.deepStrictEqual(failed.map(Struct.get('message')), ['document not open', 'palette unchanged']);
            assert.deepStrictEqual(notified, ['42@200']);
        }),
    );

    it.effect.each([
        { name: 'is cancelled when the server launches nothing', events: [], expected: { _tag: 'AutomationError', reason: 'cancelled', values: [], message: `launch ${APP.url} cancelled` } },
        { name: 'fails with its only failure', events: [{ _tag: 'failed', failure: FAILURE }], expected: FAILURE },
        {
            name: 'fails with its first failure, listing the messages of the rest',
            events: [
                { _tag: 'failed', failure: FAILURE },
                { _tag: 'failed', failure: SECOND_FAILURE },
            ],
            expected: { ...FAILURE, values: ['document', 'palette unchanged'], message: 'document not open\npalette unchanged' },
        },
    ] as const)(
        '$name',
        Effect.fnUntraced(function* ({ events, expected }) {
            const { result, notified } = yield* launch(events);
            const failure = yield* result.pipe(Effect.fromResult, Effect.flip);
            assertInstanceOf(failure, AutomationError);
            assert.deepStrictEqual<unknown>(yield* Schema.encodeEffect(Schema.toCodecJson(AutomationError.Json))(failure), expected);
            assert.deepStrictEqual(notified, []);
        }),
    );
});
