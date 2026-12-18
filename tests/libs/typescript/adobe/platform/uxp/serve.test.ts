import { join } from 'node:path';
import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { assert, describe, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { UxpPackage } from '@rasm/uxp/package.node';
import { serve } from '@rasm/uxp/serve.node';
import { Context, Deferred, Effect, Fiber, FileSystem, Layer, Logger, Option, Path, Queue, Record, Schema, Stream } from 'effect';
import { HttpRouter, HttpServer, HttpServerResponse } from 'effect/http';
import { NetAddress } from 'effect/net';
import { Socket } from 'effect/socket';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MACHINE = { platform: 'darwin', home: '/Users/fixture' } as const;
const FOLDER = '/fixture/plugin';
const PREFS = join(MACHINE.home, 'Library', 'Application Support', 'Adobe', 'Adobe UXP Developer Tool', 'app_prefs.json');
const PHOTOSHOP = { appId: 'PS', appName: 'Photoshop', appVersion: '27.11.0' };
const ILLUSTRATOR = { appId: 'AI', appName: 'Illustrator', appVersion: '29.0.0' };

// --- [MODELS] --------------------------------------------------------------------------

const Request = Schema.fromJsonString(Schema.Struct({ command: Schema.Literal('proxy'), clientId: Schema.Int, requestId: Schema.Int, message: Schema.Json }));
const Wire = Schema.fromJsonString(Schema.Json);

// --- [OPERATIONS] ----------------------------------------------------------------------

const filesystem = (prefs: string, watch: FileSystem.FileSystem['watch'] = () => Stream.never) => {
    const missing = FileSystem.makeNoop({});
    const files = { [PREFS]: prefs, [join(FOLDER, 'manifest.json')]: '{"manifestVersion":5,"id":"app.rasm.fixture","name":"Fixture","version":"2.3.4","host":{"app":"PS","minVersion":"26.1.0"}}' };
    return FileSystem.makeNoop({ readFileString: (file) => Record.get(files, file).pipe(Option.match({ onSome: Effect.succeed, onNone: () => missing.readFileString(file) })), watch });
};

const developerTools = Effect.fnUntraced(function* () {
    const [socket, requests, events, watching, logs] = yield* Effect.all([Deferred.make<Socket.Writer>(), Queue.unbounded<typeof Request.Type>(), Queue.unbounded<FileSystem.WatchEvent>(), Deferred.make<void>(), Queue.unbounded<string>()]);
    const route = HttpRouter.add('GET', '/socket/cli', (request) =>
        Effect.gen(function* () {
            const connection = yield* request.upgrade;
            const [writer, pull] = yield* Effect.all([connection.writer, Socket.readerString(connection)]);
            yield* Deferred.succeed(socket, writer);
            yield* pull.pipe(
                Effect.succeed,
                Stream.fromPull,
                Stream.mapEffect((frame) => Schema.decodeEffect(Request)(frame)),
                Stream.runForEach((frame) => Queue.offer(requests, frame)),
            );
            return HttpServerResponse.empty();
        }).pipe(Effect.scoped),
    );
    const services = yield* HttpRouter.serve(route, { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layerTest), Layer.build);
    const { address } = Context.get(services, HttpServer.HttpServer);
    assertTrue(NetAddress.isInetAddress(address), 'developer tools must listen on a loopback IP address');
    const fs = filesystem(yield* Schema.encodeEffect(Wire)({ port: String(address.port) }), () => Stream.fromQueue(events).pipe(Stream.onStart(Deferred.succeed(watching, undefined))));
    const fiber = yield* serve(FOLDER).pipe(Effect.provide([Path.layer, Layer.succeed(FileSystem.FileSystem, fs), Logger.layer([Logger.map(Logger.formatSimple, (message) => Queue.offerUnsafe(logs, message))])]), Effect.provideService(UxpPackage.Machine, MACHINE), Effect.forkScoped);
    const writer = yield* Deferred.await(socket).pipe(Effect.timeout('5 seconds'));
    yield* Deferred.await(watching).pipe(Effect.timeout('5 seconds'));
    return {
        send: (frame: Schema.Json) => Schema.encodeEffect(Wire)(frame).pipe(Effect.flatMap(writer.write)),
        next: Queue.take(requests).pipe(Effect.timeout('5 seconds')),
        pending: Queue.poll(requests),
        watch: (event: FileSystem.WatchEvent) => Queue.offer(events, event),
        log: (text: string) =>
            Stream.fromQueue(logs).pipe(
                Stream.filter((entry) => entry.includes(text)),
                Stream.runHead,
                Effect.flatMap(Effect.fromOption),
                Effect.timeout('5 seconds'),
            ),
        stop: Fiber.interrupt(fiber),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(serve, () => {
    it.effect.each([{ port: 65_536 }, { port: 'not a port' }])(
        'rejects $port before opening a connection',
        Effect.fnUntraced(function* ({ port }) {
            const failure = yield* Effect.flip(serve(FOLDER).pipe(Effect.provideService(FileSystem.FileSystem, filesystem(yield* Schema.encodeEffect(Wire)({ port }))), Effect.provideService(UxpPackage.Machine, MACHINE), Effect.provide(Path.layer)));
            assert.instanceOf(failure, Schema.SchemaError);
            assert.include(failure.message, 'port');
        }),
    );

    it.live(
        'waits for completion, loads only a manifest host, debugs the assigned session, reloads it on manifest change, and unloads the latest session on exit',
        Effect.fnUntraced(function* () {
            const udt = yield* developerTools();
            yield* udt.send({ command: 'didAddRuntimeClient', id: 81, app: ILLUSTRATOR });
            yield* udt.send({ command: 'didAddRuntimeClient', id: 39, app: PHOTOSHOP });
            yield* udt.send({ command: 'hostAppLog', details: { message: 'before-completion', appInfo: PHOTOSHOP } });
            yield* udt.log('before-completion');
            assert.deepStrictEqual(yield* udt.pending, Option.none());
            yield* udt.send({ command: 'future-frame', details: { version: 2 } });
            yield* udt.log('skipped unknown UXP Developer Tools frame');
            yield* udt.send({ command: 'didCompleteConnection' });

            const load = yield* udt.next;
            assert.deepStrictEqual([load.clientId, load.message], [39, { command: 'Plugin', action: 'load', params: { provider: { type: 'disk', path: FOLDER } }, breakOnStart: false }]);
            yield* udt.send({ command: 'reply', requestId: load.requestId, pluginSessionId: 'session-one' });
            const debug = yield* udt.next;
            assert.notStrictEqual(debug.requestId, load.requestId);
            assert.deepStrictEqual([debug.clientId, debug.message], [39, { command: 'Plugin', action: 'debug', pluginSessionId: 'session-one' }]);
            yield* udt.send({ command: 'reply', requestId: debug.requestId, error: '', wsdebugUrl: 'ws=127.0.0.1:9999/debug' });
            yield* udt.log('debugger ws://127.0.0.1:9999/debug');

            yield* udt.watch({ _tag: 'Update', path: join(FOLDER, 'main.js') });
            yield* udt.watch({ _tag: 'Remove', path: join(FOLDER, 'manifest.json') });
            yield* udt.watch({ _tag: 'Update', path: join(FOLDER, 'manifest.json') });
            const reload = yield* udt.next;
            assert.deepStrictEqual([reload.clientId, reload.message], [39, { command: 'Plugin', action: 'reload', pluginSessionId: 'session-one' }]);
            yield* udt.send({ command: 'reply', requestId: reload.requestId, pluginSessionId: 'session-two' });
            yield* udt.log('reloaded in Photoshop');
            yield* udt.stop;
            const unload = yield* udt.next;
            assert.deepStrictEqual([unload.clientId, unload.message], [39, { command: 'Plugin', action: 'unload', pluginSessionId: 'session-two' }]);
            assert.strictEqual(new Set([load.requestId, debug.requestId, reload.requestId, unload.requestId]).size, 4);
        }),
    );

    it.live(
        'logs the developer tool refusal, sends no debug for that client, and remains available to another one',
        Effect.fnUntraced(function* () {
            const udt = yield* developerTools();
            yield* udt.send({ command: 'didCompleteConnection' });
            yield* udt.send({ command: 'didAddRuntimeClient', id: 15, app: PHOTOSHOP });
            const load = yield* udt.next;
            yield* udt.send({ command: 'reply', requestId: load.requestId, error: 'disk provider not accessible' });
            const logged = yield* udt.log('failed to load in Photoshop');
            assert.include(logged, 'Plugin/load');
            assert.include(logged, 'disk provider not accessible');
            yield* udt.send({ command: 'didAddRuntimeClient', id: 24, app: PHOTOSHOP });
            const second = yield* udt.next;
            assert.deepStrictEqual([second.clientId, second.message], [24, { command: 'Plugin', action: 'load', params: { provider: { type: 'disk', path: FOLDER } }, breakOnStart: false }]);
        }),
    );

    it.live(
        'abandons a disconnected runtime before its outstanding load reply arrives',
        Effect.fnUntraced(function* () {
            const udt = yield* developerTools();
            yield* udt.send({ command: 'didCompleteConnection' });
            yield* udt.send({ command: 'didAddRuntimeClient', id: 11, app: PHOTOSHOP });
            const abandoned = yield* udt.next;
            yield* udt.send({ command: 'didRemoveRuntimeClient', id: 11, app: PHOTOSHOP });
            yield* udt.log('Photoshop disconnected');
            yield* udt.send({ command: 'reply', requestId: abandoned.requestId, pluginSessionId: 'abandoned' });
            yield* udt.send({ command: 'didAddRuntimeClient', id: 42, app: PHOTOSHOP });
            const active = yield* udt.next;
            assert.deepStrictEqual([active.clientId, active.message], [42, { command: 'Plugin', action: 'load', params: { provider: { type: 'disk', path: FOLDER } }, breakOnStart: false }]);
            yield* udt.send({ command: 'reply', requestId: active.requestId, pluginSessionId: 'active' });
            const debug = yield* udt.next;
            assert.deepStrictEqual([debug.clientId, debug.message], [42, { command: 'Plugin', action: 'debug', pluginSessionId: 'active' }]);
            yield* udt.send({ command: 'reply', requestId: debug.requestId, wsdebugUrl: 'ws=localhost:9999/debug' });
            yield* udt.log('debugger ws://localhost:9999/debug');
            yield* udt.stop;
            const unload = yield* udt.next;
            assert.deepStrictEqual([unload.clientId, unload.message], [42, { command: 'Plugin', action: 'unload', pluginSessionId: 'active' }]);
        }),
    );
});
