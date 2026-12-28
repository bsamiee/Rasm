import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { assertDefined, assertInstanceOf, assertUndefined } from '@effect/vitest/utils';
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

const Request = Schema.TaggedStruct('Request', { id: Schema.Union([Schema.String, Schema.Finite]), tag: Schema.String, payload: Schema.Unknown });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRequest = Schema.decodeUnknownResult(Request);
const decodeLog = Schema.decodeUnknownEffect(Schema.Array(Schema.Unknown));
const encodeMessage = Schema.encodeSync(Schema.fromJsonString(Schema.Json));

const rewritten = <S extends Schema.Top & { readonly DecodingServices: never; readonly EncodingServices: never }>(schema: S, message: unknown) => {
    const codec = Schema.toCodecJson(schema);
    return Schema.encodeSync(codec)(Schema.decodeUnknownSync(codec, { onExcessProperty: 'error' })(message));
};

// --- [FIXTURES] ------------------------------------------------------------------------

const INSTANCE_42 = Schema.decodeSync(Instance.fields.instance)('42@100');
const REPLACEMENT = Schema.decodeSync(Instance.fields.instance)('42@200');
const APP = { name: 'Canvas', identifier: 'example.canvas', url: 'file:///Applications/Canvas.app/', activationPolicy: 'regular' } as const;
const RUNNING = { _tag: 'running', active: false, status: { _tag: 'responding' }, windows: [] } as const;
const PROCESS = { ...Struct.pick(APP, ['identifier', 'url']), instance: INSTANCE_42, state: RUNNING, listeningPorts: [] } as const;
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
        handle, take: Queue.take(requests), close,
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
    const [peers, command, { client, log }] = yield* Effect.all([
        Queue.unbounded<Effect.Success<typeof fakeServerProcess>>(),
        Ref.make<Effect.Effect<Effect.Success<typeof fakeServerProcess>, PlatformError.PlatformError>>(fakeServerProcess),
        makeClient('/Applications/Automation.app/Contents/MacOS/automation-server'),
    ]);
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

// --- [TESTS] ---------------------------------------------------------------------------

describe('AutomationRpcs', () => {
    const responses = messages.responses.map(({ method, result }) => {
        const { successSchema } = Option.getOrThrow(Option.fromUndefinedOr(AutomationRpcs.requests.get(method)));
        return { method, result, schema: RpcSchema.isStreamSchema(successSchema) ? successSchema.success : successSchema };
    });

    it.each(messages.requests)('writes a $method request as the server reads it', ({ method, params }) => {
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
                installations: client.installed.get.pipe(Effect.map(({ installations }) => installations.map(Struct.get('name'))), Effect.forkChild({ startImmediately: true })),
                instances: client.instances.get.pipe(Effect.map(({ entries }) => entries.map(Struct.get('instance'))), Effect.forkChild({ startImmediately: true })),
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
            assert.deepStrictEqual(yield* Effect.all(Array.replicate(log, 4)), [
                { logLevel: 'Warn', text: 'instances read failed' },
                { logLevel: 'Warn', text: 'session read failed' },
                { logLevel: 'Warn', text: 'event read failed' },
                { logLevel: 'Error', text: 'server push decode failed' },
            ]);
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
            assert.deepStrictEqual(yield* Effect.all([log, log]), [{ logLevel: 'Error', text: '⌘ unavailable' }, { logLevel: 'Warn', text: 'plain startup diagnostic' }]);
            const reading = yield* client.instances.get.pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
            const listing = yield* client.installed.get.pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
            yield* peer.push(subscription, { ...LISTED, installations: 'malformed' });
            assert.deepStrictEqual(yield* log, { logLevel: 'Error', text: 'server push decode failed' });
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
            assert.deepStrictEqual(Option.map(recovered, ({ entries }) => entries.map(Struct.get('instance'))), Option.some(['42@100']));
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

    it.effect(
        'publishes a changed instance',
        Effect.fnUntraced(function* () {
            const { peer, subscription, client } = yield* connectClient;
            const waiting = yield* client.events.pipe(Stream.take(1), Stream.runCollect, Effect.forkChild({ startImmediately: true }));
            yield* peer.push(subscription, { _tag: 'changed', read: { instance: PROCESS.instance, sequence: 17, at: '2026-01-02T03:04:05.000Z', change: { _tag: 'announced', text: 'Circle added' } } });
            assert.deepStrictEqual(yield* Fiber.join(waiting), [{ instance: INSTANCE_42, sequence: 17, at: DateTime.makeUnsafe('2026-01-02T03:04:05.000Z'), change: { _tag: 'announced', text: 'Circle added' } }]);
        }),
    );

    it.effect(
        'subscribes again after the server ends, publishing through the same references',
        Effect.fnUntraced(function* () {
            const { client, peers, restart } = yield* connectClient;
            const connections = yield* client.connections.pipe(Stream.take(2), Stream.runCollect, Effect.forkChild({ startImmediately: true }));
            assert.isTrue((yield* client.instances.get).isRunning(INSTANCE_42));
            yield* restart;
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
            assert.deepStrictEqual(failures.map((failure) => {
                assertInstanceOf(failure, AutomationError);
                return { domain: failure.domain, reason: failure.reason._tag, message: failure.message };
            }), [expected, expected, expected]);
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
            assert.deepStrictEqual(
                { tag: request.tag, payload: request.payload },
                { tag: 'launch', payload: { url: APP.url, instance: '42@200', documents: ['file:///tmp/drawing.canvas'], arguments: [], environment: {}, new: false, openParameters: { mode: 'editing' }, activate: true, within: 3650 } },
            );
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
