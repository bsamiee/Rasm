import { assert, describe, expect, it } from '@effect/vitest';
import { AutomationClient } from '@rasm/macos-automation/client.node';
import { AutomationError } from '@rasm/macos-automation/errors';
import { Array, type Cause, Context, Deferred, Effect, Fiber, Layer, Logger, Option, Path, pipe, Queue, Ref, References, Schema, Sink, Stream, Struct, SubscriptionRef } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { RpcSerialization } from 'effect/rpc';
import { TestClock } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const APP_URL = 'file:///samples/Canvas.app/';
const APP = { name: 'Canvas', identifier: 'example.canvas', url: APP_URL, activationPolicy: 'regular' } as const;
const RUNNING = { _tag: 'running', active: false, status: { _tag: 'responding' }, windows: [] } as const;
const PROCESS = { instance: '42@100', identifier: APP.identifier, url: APP_URL, state: RUNNING, listeningPorts: [] } as const;
const LISTED = { _tag: 'installations', installations: [APP], unreadable: [] } as const;
const INSTANCES = { _tag: 'instances', read: [PROCESS] } as const;
const READY = [LISTED, INSTANCES] as const;
const MALFORMED = { _tag: 'instances', read: 'not an instance snapshot' } as const;
const LAUNCHED = { _tag: 'launched', instance: PROCESS.instance, identifier: APP.identifier, created: true } as const;
const FAILURE = { _tag: 'AutomationError', subject: 'canvas', reason: 'notOpen', values: ['document'], message: 'document not open', recoverySuggestion: 'choose a sample' } as const;
const SECOND_FAILURE = { _tag: 'AutomationError', subject: 'palette', reason: 'noChangeSeen', values: [], message: 'palette unchanged' } as const;

// --- [MODELS] --------------------------------------------------------------------------

class Request extends Schema.Opaque<Request>()(Schema.TaggedStruct('Request', { id: Schema.Union([Schema.String, Schema.Finite]), tag: Schema.String, payload: Schema.Unknown })) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const makePeer = Effect.gen(function* () {
    const [requests, output, exit] = yield* Effect.all([Queue.unbounded<Request>(), Queue.unbounded<string, Cause.Done>(), Deferred.make<ChildProcessSpawner.ExitCode>()]);
    const parser = RpcSerialization.ndJsonRpc().makeUnsafe();
    const send = (message: Schema.Json) => Schema.encodeEffect(Schema.fromJsonString(Schema.Json))(message).pipe(Effect.flatMap((encoded) => Queue.offer(output, `${encoded}\n`)));
    const stdout = Stream.fromQueue(output).pipe(Stream.encodeText);
    const close = Deferred.succeed(exit, ChildProcessSpawner.ExitCode(1)).pipe(Effect.andThen(Queue.end(output)), Effect.asVoid);
    const handle = ChildProcessSpawner.makeHandle({
        pid: ChildProcessSpawner.ProcessId(1),
        exitCode: Deferred.await(exit),
        exitStatus: exit.pipe(
            Deferred.await,
            Effect.map((code) => ({ _tag: 'Exited', code })),
        ),
        isRunning: exit.pipe(
            Deferred.isDone,
            Effect.map((done) => !done),
        ),
        kill: () => close,
        stdin: Sink.forEach((bytes: Uint8Array) => Queue.offerAll(requests, Array.getSomes(Array.map(parser.decode(bytes), (value) => Schema.decodeUnknownOption(Request)(value))))),
        stdout,
        stderr: Stream.empty,
        all: stdout,
        getInputFd: () => Sink.drain,
        getOutputFd: () => Stream.empty,
        unref: Effect.succeed(Effect.void),
    });
    return {
        handle,
        take: Queue.take(requests),
        push: (id: string | number, ...values: readonly Schema.Json[]) => send({ jsonrpc: '2.0', id, chunk: true, result: values }),
        finish: (id: string | number) => send({ jsonrpc: '2.0', id, result: null }),
        close,
    };
});

const harness = Effect.gen(function* () {
    const [peers, logs] = yield* Effect.all([Queue.unbounded<Effect.Success<typeof makePeer>>(), Queue.unbounded<Logger.Options<unknown>>()]);
    const spawner = ChildProcessSpawner.make(() =>
        makePeer.pipe(
            Effect.tap((peer) => Queue.offer(peers, peer)),
            Effect.map(Struct.get('handle')),
        ),
    );
    const { layer } = yield* AutomationClient.fromBundle('synthetic-canvas', Option.none()).pipe(Effect.provide(Path.layer));
    const built = Layer.build(layer.pipe(Layer.provide(Layer.succeed(ChildProcessSpawner.ChildProcessSpawner, spawner)))).pipe(
        Effect.map(Context.get(AutomationClient)),
        Effect.provideService(References.MinimumLogLevel, 'Warn'),
        Effect.provideService(Logger.CurrentLoggers, new Set([Logger.make((entry) => Queue.offerUnsafe(logs, entry))])),
    );
    const started = yield* Effect.forkChild(built, { startImmediately: true });
    const peer = yield* Queue.take(peers);
    const subscription = yield* peer.take;
    assert.strictEqual(subscription.tag, 'subscribe');
    return { started, peer, subscription: subscription.id, reconnect: Queue.take(peers), log: Queue.take(logs) };
});

const ready = Effect.gen(function* () {
    const held = yield* harness;
    yield* held.peer.push(held.subscription, ...READY);
    const client = yield* Fiber.join(held.started);
    return { ...held, client };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('AutomationClient subscription', () => {
    it.effect.each([
        { first: LISTED, newer: { ...LISTED, installations: [{ ...APP, name: 'Canvas 2' }] }, second: INSTANCES, names: ['Canvas 2'], pids: ['42@100'] },
        { first: INSTANCES, newer: { ...INSTANCES, read: [{ ...PROCESS, instance: '81@300' }] }, second: LISTED, names: ['Canvas'], pids: ['81@300'] },
    ])(
        'does not become ready with $first._tag alone, retaining the latest snapshot when the other stream arrives',
        Effect.fnUntraced(function* ({ first, newer, second, names, pids }) {
            const { peer, subscription, started, log } = yield* harness;
            yield* peer.push(subscription, first, newer, MALFORMED);
            const diagnosed = yield* log;
            assert.strictEqual(diagnosed.logLevel, 'Error');
            assert.include(yield* Schema.decodeUnknownEffect(Schema.Array(Schema.Unknown))(diagnosed.message), 'server push decode failed');
            assert.isUndefined(started.pollUnsafe());
            yield* peer.push(subscription, second);
            const client = yield* Fiber.join(started);
            assert.deepStrictEqual((yield* SubscriptionRef.get(client.installed)).installations.map(Struct.get('name')), names);
            assert.deepStrictEqual((yield* SubscriptionRef.get(client.running)).map(Struct.get('instance')), pids);
        }),
    );

    it.effect(
        'fails readiness if the child never answers and exits before either snapshot arrives',
        Effect.fnUntraced(function* () {
            const { peer, started } = yield* harness;
            yield* peer.close;
            const error = yield* started.pipe(Fiber.join, Effect.flip);
            assert.deepStrictEqual({ tag: error._tag, reason: error.reason._tag }, { tag: 'RpcClientError', reason: 'SocketOpenError' });
        }),
    );

    it.effect(
        'does not treat a failed instance read as the first successful running snapshot',
        Effect.fnUntraced(function* () {
            const { peer, subscription, started, log } = yield* harness;
            yield* peer.push(subscription, LISTED, { _tag: 'instances', read: { $error: FAILURE } });
            const diagnosed = yield* log;
            assert.strictEqual(diagnosed.logLevel, 'Warn');
            assert.include(yield* Schema.decodeUnknownEffect(Schema.Array(Schema.Unknown))(diagnosed.message), 'instances read failed');
            assert.isUndefined(started.pollUnsafe());
            yield* peer.push(subscription, INSTANCES);
            const client = yield* Fiber.join(started);
            assert.deepStrictEqual((yield* SubscriptionRef.get(client.running)).map(Struct.get('instance')), ['42@100']);
        }),
    );

    it.effect(
        'ignores an invalid push and a failed read while continuing to deliver the next valid event and state',
        Effect.fnUntraced(function* () {
            const { peer, subscription, client, log } = yield* ready;
            const changed = { instance: PROCESS.instance, sequence: 17, at: '2026-01-02T03:04:05.000Z', change: { _tag: 'announced', text: 'Circle added' } } as const;
            const waiting = yield* client.changes.pipe(Stream.take(1), Stream.runCollect, Effect.forkChild({ startImmediately: true }));
            yield* peer.push(subscription, MALFORMED, { _tag: 'instances', read: { $error: FAILURE } }, { _tag: 'session', read: { locked: true } }, { _tag: 'changed', read: changed });

            expect((yield* Fiber.join(waiting)).map(({ instance, sequence, change }) => ({ instance, sequence, change }))).toStrictEqual([{ instance: '42@100', sequence: 17, change: { _tag: 'announced', text: 'Circle added' } }]);

            assert.deepStrictEqual(yield* client.session, Option.some({ onConsole: true, locked: true, asleep: false, secureInput: false }));
            assert.deepStrictEqual((yield* SubscriptionRef.get(client.running)).map(Struct.get('instance')), ['42@100']);
            assert.deepStrictEqual([(yield* log).logLevel, (yield* log).logLevel], ['Error', 'Warn']);
        }),
    );

    it.effect(
        'subscribes again after an answered subprocess ends and publishes new snapshots through the existing references',
        Effect.fnUntraced(function* () {
            const { client, peer, reconnect, log } = yield* ready;
            const connections = yield* client.connected.pipe(Stream.take(2), Stream.runCollect, Effect.forkChild({ startImmediately: true }));
            yield* peer.close;
            const diagnosed = yield* log;
            assert.include(yield* Schema.decodeUnknownEffect(Schema.Array(Schema.Unknown))(diagnosed.message), 'server connection ended, resubscribing');
            yield* TestClock.adjust('5 seconds');
            const next = yield* reconnect;
            const request = yield* next.take;
            assert.strictEqual(request.tag, 'subscribe');
            yield* next.push(request.id, { ...LISTED, installations: [{ ...APP, name: 'Canvas Restored' }] });
            const names = yield* SubscriptionRef.changes(client.installed).pipe(
                Stream.map(({ installations }) => installations.map(Struct.get('name'))),
                Stream.filter((entries) => entries.includes('Canvas Restored')),
                Stream.take(1),
                Stream.runCollect,
            );
            assert.deepStrictEqual(names, [['Canvas Restored']]);
            assert.deepStrictEqual(yield* Fiber.join(connections), [1, 2]);
        }),
    );
});

describe('AutomationClient launch stream', () => {
    it.effect(
        'calls back for each launched event and folds the final state, reply, and all failures into the last launched result',
        Effect.fnUntraced(function* () {
            const { client, peer } = yield* ready;
            const notified = yield* Ref.make<readonly string[]>([]);
            const launch = yield* client.launch({ url: new URL(APP_URL) }, ({ instance }) => Ref.update(notified, Array.append(instance))).pipe(Effect.forkChild({ startImmediately: true }));
            const request = yield* peer.take;
            assert.strictEqual(request.tag, 'launch');
            assert.deepStrictEqual(request.payload, { url: APP_URL, documents: [], arguments: [], environment: {}, new: false, opening: {} });
            yield* peer.push(request.id, LAUNCHED, { _tag: 'state', state: RUNNING }, { _tag: 'opened', reply: 'first' }, { _tag: 'failed', failure: FAILURE });
            yield* peer.push(request.id, { ...LAUNCHED, instance: '81@300', created: false }, { _tag: 'state', state: { ...RUNNING, active: true } }, { _tag: 'opened', reply: { shapes: 3 } }, { _tag: 'failed', failure: SECOND_FAILURE });
            yield* peer.finish(request.id);
            const result = yield* Fiber.join(launch);

            expect(Struct.omit(result, ['failed'])).toStrictEqual({
                _tag: 'launched',
                instance: '81@300',
                identifier: 'example.canvas',
                created: false,
                state: Option.some({ ...RUNNING, active: true }),
                opened: Option.some({ shapes: 3 }),
            });

            assert.deepStrictEqual(result.failed.map(Struct.get('message')), ['document not open', 'palette unchanged']);
            assert.deepStrictEqual(yield* Ref.get(notified), ['42@100', '81@300']);
        }),
    );

    it.effect(
        'returns absent state and reply when a stream contains only the launched event',
        Effect.fnUntraced(function* () {
            const { client, peer } = yield* ready;
            const launch = yield* client.launch({ url: new URL(APP_URL) }, () => Effect.void).pipe(Effect.forkChild({ startImmediately: true }));
            const request = yield* peer.take;
            yield* peer.push(request.id, LAUNCHED);
            yield* peer.finish(request.id);
            const result = yield* Fiber.join(launch);

            expect(result).toStrictEqual({ ...LAUNCHED, opened: Option.none(), state: Option.none(), failed: [] });
        }),
    );

    it.effect(
        'cancels a stream that finishes without launching or reporting a failure',
        Effect.fnUntraced(function* () {
            const { client, peer } = yield* ready;
            const launch = yield* client.launch({ url: new URL(APP_URL) }, () => Effect.die('unexpected launch callback')).pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
            const request = yield* peer.take;
            yield* peer.finish(request.id);
            const result = yield* Fiber.join(launch);
            const failure = yield* pipe(result, Option.liftPredicate(Schema.is(AutomationError)), Effect.fromOption);
            assert.deepStrictEqual({ reason: failure.reason, subject: failure.subject, values: failure.values }, { reason: { _tag: 'Cancelled' }, subject: `launch ${APP_URL}`, values: [] });
        }),
    );

    it.effect.each([
        { events: [{ _tag: 'failed', failure: FAILURE }], reason: { _tag: 'NotOpen' }, subject: 'canvas', values: ['document'], recoverySuggestion: 'choose a sample' },
        {
            events: [
                { _tag: 'failed', failure: FAILURE },
                { _tag: 'failed', failure: SECOND_FAILURE },
            ],
            reason: { _tag: 'NotOpen' },
            subject: 'canvas',
            values: ['document', 'palette unchanged'],
            recoverySuggestion: 'choose a sample',
        },
    ] as const)(
        'fails with $reason._tag when no launched event precedes stream completion',
        Effect.fnUntraced(function* ({ events, reason, subject, values, recoverySuggestion }) {
            const { client, peer } = yield* ready;
            const launch = yield* client.launch({ url: new URL(APP_URL) }, () => Effect.die('unexpected launch callback')).pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
            const request = yield* peer.take;
            yield* peer.push(request.id, ...events);
            yield* peer.finish(request.id);
            const result = yield* Fiber.join(launch);
            const failure = yield* pipe(result, Option.liftPredicate(Schema.is(AutomationError)), Effect.fromOption);
            assert.deepStrictEqual({ reason: failure.reason, subject: failure.subject, values: failure.values, recoverySuggestion: failure.recoverySuggestion }, { reason, subject, values, recoverySuggestion });
        }),
    );
});
