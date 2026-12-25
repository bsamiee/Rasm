import { assert, describe, it } from '@effect/vitest';
import { assertDefined, assertInstanceOf, assertUndefined } from '@effect/vitest/utils';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { Array, type Cause, DateTime, Deferred, Effect, Fiber, Logger, Option, Queue, Ref, References, Schema, Sink, Stream, Struct } from 'effect';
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
const INSTANCE_81 = Schema.decodeSync(Instance.fields.instance)('81@300');
const APP = { name: 'Canvas', identifier: 'example.canvas', url: 'file:///Applications/Canvas.app/', activationPolicy: 'regular' } as const;
const RUNNING = { _tag: 'running', active: false, status: { _tag: 'responding' }, windows: [] } as const;
const PROCESS = { ...Struct.pick(APP, ['identifier', 'url']), instance: INSTANCE_42, state: RUNNING, listeningPorts: [] } as const;
const LISTED = { _tag: 'installations', installations: [APP], unreadable: [] } as const;
const INSTANCES = { _tag: 'instances', read: [PROCESS] } as const;
const READY = [LISTED, INSTANCES] as const;
const MALFORMED = { _tag: 'instances', read: 'not an instance snapshot' } as const;
const LAUNCHED = { _tag: 'launched', instance: PROCESS.instance, identifier: APP.identifier, created: true, replacedOnDisk: false } as const;
const FAILURE = { _tag: 'AutomationError', reason: 'notOpen', values: ['document'], message: 'document not open', recoverySuggestion: 'choose a sample', cause: { name: 'TestDomain', message: 'sandbox denied' } } as const;
const SECOND_FAILURE = { _tag: 'AutomationError', reason: 'noChangeSeen', values: [], message: 'palette unchanged' } as const;
const makeServerProcess = Effect.gen(function* () {
    const [requests, output, exit] = yield* Effect.all([Queue.unbounded<typeof Request.Type>(), Queue.unbounded<string, Cause.Done>(), Deferred.make<ChildProcessSpawner.ExitCode>()]);
    const parser = RpcSerialization.ndJsonRpc().makeUnsafe();
    const send = (message: Schema.Json) => Queue.offer(output, `${encodeMessage(message)}\n`);
    const stdout = Stream.fromQueue(output).pipe(Stream.encodeText);
    const exitCode = Deferred.await(exit);
    const close = exit.pipe(Deferred.succeed(ChildProcessSpawner.ExitCode(1)), Effect.andThen(Queue.end(output)));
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
        stderr: Stream.empty,
        all: stdout,
        getInputFd: () => Sink.drain,
        getOutputFd: () => Stream.empty,
        unref: Effect.succeed(Effect.void),
    });
    return { handle, take: Queue.take(requests), push: (id: string | number, ...values: readonly Schema.Json[]) => send({ jsonrpc: '2.0', id, chunk: true, result: values }), finish: (id: string | number) => send({ jsonrpc: '2.0', id, result: null }), close };
});

const openClient = Effect.gen(function* () {
    const [peers, logs] = yield* Effect.all([Queue.unbounded<Effect.Success<typeof makeServerProcess>>(), Queue.unbounded<Logger.Options<unknown>>()]);
    const spawner = ChildProcessSpawner.make(() =>
        makeServerProcess.pipe(
            Effect.tap((peer) => Queue.offer(peers, peer)),
            Effect.map(Struct.get('handle')),
        ),
    );
    const built = AutomationClient.make('/Applications/Automation.app/Contents/MacOS/automation-server').pipe(
        Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner),
        Effect.provideService(References.MinimumLogLevel, 'Warn'),
        Effect.provideService(Logger.CurrentLoggers, new Set([Logger.make((entry) => Queue.offerUnsafe(logs, entry))])),
    );
    const started = yield* Effect.forkChild(built, { startImmediately: true });
    const peer = yield* Queue.take(peers);
    const subscription = yield* peer.take;
    assert.strictEqual(subscription.tag, 'subscribe');
    return { started, peer, subscription: subscription.id, peers, log: Queue.take(logs) };
});

const connectedClient = Effect.gen(function* () {
    const held = yield* openClient;
    yield* held.peer.push(held.subscription, ...READY);
    const client = yield* Fiber.join(held.started);
    return { ...held, client };
});

const launched = Effect.fnUntraced(function* (...events: readonly Schema.Json[]) {
    const { client, peer } = yield* connectedClient;
    const notified = yield* Ref.make<readonly string[]>([]);
    const launch = yield* client.launch({ url: new URL(APP.url) }, ({ instance }) => Ref.update(notified, Array.append(instance))).pipe(Effect.result, Effect.forkChild({ startImmediately: true }));
    const request = yield* peer.take;
    yield* Effect.forEach(events, (event) => peer.push(request.id, event), { discard: true });
    yield* peer.finish(request.id);
    const result = yield* Fiber.join(launch);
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
        { first: LISTED, newer: { ...LISTED, installations: [{ ...APP, name: 'Canvas 2' }] }, second: INSTANCES, names: ['Canvas 2'], instances: ['42@100'] },
        { first: INSTANCES, newer: { ...INSTANCES, read: [{ ...PROCESS, instance: INSTANCE_81 }] }, second: LISTED, names: ['Canvas'], instances: ['81@300'] },
    ])(
        'starts on the newest of each snapshot when $first._tag arrive first',
        Effect.fnUntraced(function* ({ first, newer, second, names, instances }) {
            const { peer, subscription, started } = yield* openClient;
            yield* peer.push(subscription, first, newer);
            yield* peer.push(subscription, second);
            const client = yield* Fiber.join(started);
            assert.deepStrictEqual((yield* client.installed.get).installations.map(Struct.get('name')), names);
            assert.deepStrictEqual((yield* client.instances.get).rows.map(Struct.get('instance')), instances);
        }),
    );

    it.effect(
        'fails to start when the server exits before answering',
        Effect.fnUntraced(function* () {
            const { peer, started } = yield* openClient;
            yield* peer.close;
            const error = yield* started.pipe(Fiber.join, Effect.flip);
            assert.deepStrictEqual({ tag: error._tag, reason: error.reason._tag }, { tag: 'RpcClientError', reason: 'SocketOpenError' });
        }),
    );

    it.effect(
        'waits past a failed read for the first snapshot of instances',
        Effect.fnUntraced(function* () {
            const { peer, subscription, started, log } = yield* openClient;
            yield* peer.push(subscription, LISTED, { _tag: 'instances', read: { $error: FAILURE } });
            const diagnosed = yield* log;
            assert.strictEqual(diagnosed.logLevel, 'Warn');
            assert.include(yield* decodeLog(diagnosed.message), 'instances read failed');
            assertUndefined(started.pollUnsafe());
            yield* peer.push(subscription, INSTANCES);
            const client = yield* Fiber.join(started);
            assert.deepStrictEqual((yield* client.instances.get).rows.map(Struct.get('instance')), ['42@100']);
        }),
    );

    it.effect(
        'reads a push longer than the 16 MiB a line may hold by default',
        Effect.fnUntraced(function* () {
            const { peer, subscription, client } = yield* connectedClient;
            const name = 'C'.repeat(17 * 2 ** 20);
            yield* peer.push(subscription, { ...LISTED, installations: [{ ...APP, name }] });
            const listed = yield* client.installed.changes.pipe(
                Stream.filter(({ installations }) => installations.some((each) => each.name.length === name.length)),
                Stream.runHead,
            );
            assert.isTrue(Option.isSome(listed));
        }),
    );

    it.effect(
        'ends the wait for an exit once the instance it saw listed is gone, and not before it was listed',
        Effect.fnUntraced(function* () {
            const { peer, subscription, client } = yield* connectedClient;
            const exit = yield* Effect.forkChild(client.exit(INSTANCE_81), { startImmediately: true });
            const listed = yield* client.follow(INSTANCE_81).pipe(Stream.filter(Option.isSome), Stream.runHead, Effect.forkChild({ startImmediately: true }));
            yield* peer.push(subscription, { ...INSTANCES, read: [{ ...PROCESS, instance: INSTANCE_81 }] });
            yield* Fiber.join(listed);
            assertUndefined(exit.pollUnsafe());
            yield* peer.push(subscription, INSTANCES);
            yield* Fiber.join(exit);
        }),
    );

    it.effect(
        'publishes a changed instance',
        Effect.fnUntraced(function* () {
            const { peer, subscription, client } = yield* connectedClient;
            const waiting = yield* client.changes.pipe(Stream.take(1), Stream.runCollect, Effect.forkChild({ startImmediately: true }));
            yield* peer.push(subscription, { _tag: 'changed', read: { instance: PROCESS.instance, sequence: 17, at: '2026-01-02T03:04:05.000Z', change: { _tag: 'announced', text: 'Circle added' } } });
            assert.deepStrictEqual(yield* Fiber.join(waiting), [{ instance: INSTANCE_42, sequence: 17, at: DateTime.makeUnsafe('2026-01-02T03:04:05.000Z'), change: { _tag: 'announced', text: 'Circle added' } }]);
        }),
    );

    it.effect(
        'keeps its last readings past pushes it cannot read',
        Effect.fnUntraced(function* () {
            const { peer, subscription, client, log } = yield* connectedClient;
            yield* peer.push(subscription, { _tag: 'session', read: { locked: true } }, MALFORMED, { _tag: 'session', read: { $error: FAILURE } });
            const undecoded = yield* log;
            const failed = yield* log;
            assert.strictEqual(undecoded.logLevel, 'Error');
            assert.include(yield* decodeLog(undecoded.message), 'server push decode failed');
            assert.strictEqual(failed.logLevel, 'Warn');
            assert.include(yield* decodeLog(failed.message), 'session read failed');
            assert.deepStrictEqual((yield* client.instances.get).rows.map(Struct.get('instance')), ['42@100']);
            assert.deepStrictEqual(yield* client.session, Option.some({ onConsole: true, locked: true, asleep: false, secureInput: false }));
        }),
    );

    it.effect(
        'subscribes again after the server ends, publishing through the same references',
        Effect.fnUntraced(function* () {
            const { client, peer, peers, log } = yield* connectedClient;
            const connections = yield* client.connections.pipe(Stream.take(2), Stream.runCollect, Effect.forkChild({ startImmediately: true }));
            yield* peer.close;
            const diagnosed = yield* log;
            assert.include(yield* decodeLog(diagnosed.message), 'server connection ended, resubscribing');
            assert.strictEqual(yield* Queue.size(peers), 0);
            yield* TestClock.adjust('5 seconds');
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
        }),
    );

    it.effect(
        'ends once a restarted server exits before answering',
        Effect.fnUntraced(function* () {
            const { peer, peers, client } = yield* connectedClient;
            const watching = yield* client.ended.pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
            yield* peer.close;
            yield* TestClock.adjust('5 seconds');
            const next = yield* Queue.take(peers);
            yield* next.take;
            yield* next.close;
            const failure = yield* Fiber.join(watching);
            assertInstanceOf(failure, AutomationError);
            assert.deepStrictEqual({ reason: failure.reason, message: failure.message }, { reason: { _tag: 'ended' }, message: '/Applications/Automation.app/Contents/MacOS/automation-server ended' });
        }),
    );
});

describe('AutomationClient.launch', () => {
    it.effect(
        'launches a lone URL with empty options and receives the instance alone',
        Effect.fnUntraced(function* () {
            const { request, result } = yield* launched(LAUNCHED);
            assert.deepStrictEqual({ tag: request.tag, payload: request.payload }, { tag: 'launch', payload: { url: APP.url, documents: [], arguments: [], environment: {}, new: false, opening: {} } });
            assert.deepStrictEqual(yield* Effect.fromResult(result), { ...LAUNCHED, opened: Option.none(), state: Option.none(), failed: [] });
        }),
    );

    it.effect(
        'returns the last launched instance, its state, and its reply beside every failure',
        Effect.fnUntraced(function* () {
            const { result, notified } = yield* launched(
                LAUNCHED,
                { _tag: 'state', state: RUNNING },
                { _tag: 'opened', reply: 'first' },
                { _tag: 'failed', failure: FAILURE },
                { ...LAUNCHED, instance: INSTANCE_81, created: false },
                { _tag: 'state', state: { ...RUNNING, active: true } },
                { _tag: 'opened', reply: { shapes: 3 } },
                { _tag: 'failed', failure: SECOND_FAILURE },
            );
            const { failed, ...last } = yield* Effect.fromResult(result);
            assert.deepStrictEqual(last, { _tag: 'launched', instance: INSTANCE_81, identifier: 'example.canvas', created: false, replacedOnDisk: false, state: Option.some({ ...RUNNING, active: true }), opened: Option.some({ shapes: 3 }) });
            assert.deepStrictEqual(failed.map(Struct.get('message')), ['document not open', 'palette unchanged']);
            assert.deepStrictEqual(notified, ['42@100', '81@300']);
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
            const { result, notified } = yield* launched(...events);
            const failure = yield* result.pipe(Effect.fromResult, Effect.flip);
            assertInstanceOf(failure, AutomationError);
            assert.deepStrictEqual<unknown>(yield* Schema.encodeEffect(Schema.toCodecJson(AutomationError.Json))(failure), expected);
            assert.deepStrictEqual(notified, []);
        }),
    );
});
