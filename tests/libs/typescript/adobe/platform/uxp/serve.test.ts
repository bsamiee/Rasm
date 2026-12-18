import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPackage } from '@rasm/uxp/package.node';
import { serve } from '@rasm/uxp/serve.node';
import { Context, Deferred, Effect, Fiber, FileSystem, Layer, Logger, Option, Path, Queue, Schema, Stream } from 'effect';
import { HttpRouter, HttpServer, HttpServerResponse } from 'effect/http';
import { NetAddress } from 'effect/net';
import { Socket } from 'effect/socket';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PHOTOSHOP = { appId: 'PS', appName: 'Photoshop', appVersion: '27.11.0' };
const ILLUSTRATOR = { appId: 'AI', appName: 'Illustrator', appVersion: '29.0.0' };

// --- [MODELS] --------------------------------------------------------------------------

const Request = Schema.fromJsonString(Schema.Struct({ command: Schema.Literal('proxy'), clientId: Schema.Int, requestId: Schema.Int, message: Schema.Json }));
const Wire = Schema.fromJsonString(Schema.Json);

// --- [OPERATIONS] ----------------------------------------------------------------------

const installed = Effect.fnUntraced(function* (port: string | number) {
    const [path, home] = yield* Effect.all([
        Path.Path,
        temporaryFolder({ 'Library/Application Support/Adobe/Adobe UXP Developer Tool/app_prefs.json': yield* Schema.encodeEffect(Wire)({ port }), [`plugin/${UxpManifest.file}`]: '{"manifestVersion":5,"id":"app.rasm.fixture","name":"Fixture","version":"2.3.4","host":{"app":"PS","minVersion":"26.1.0"}}' }),
    ]);
    return { home, plugin: path.join(home, 'plugin') };
});
const developerTools = Effect.fnUntraced(function* () {
    const [socket, requests, changes, watching, logs] = yield* Effect.all([Deferred.make<Socket.Writer>(), Queue.unbounded<typeof Request.Type>(), Queue.unbounded<FileSystem.WatchEvent>(), Deferred.make<void>(), Queue.unbounded<string>()]);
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
    const [fs, { home, plugin }] = yield* Effect.all([FileSystem.FileSystem, installed(String(address.port))]);
    const watched = FileSystem.FileSystem.of({ ...fs, watch: () => Stream.fromQueue(changes).pipe(Stream.onStart(Deferred.succeed(watching, undefined))) });
    const fiber = yield* serve(plugin).pipe(Effect.provideService(FileSystem.FileSystem, watched), Effect.provide(Logger.layer([Logger.map(Logger.formatSimple, (message) => Queue.offerUnsafe(logs, message))])), Effect.provideService(UxpPackage.Machine, { platform: 'darwin', home }), Effect.forkScoped);
    const writer = yield* Deferred.await(socket);
    yield* Deferred.await(watching);
    const send = (frame: Schema.Json) => Schema.encodeEffect(Wire)(frame).pipe(Effect.flatMap(writer.write));
    const next = Queue.take(requests);
    return {
        plugin,
        send,
        next,
        pending: Queue.poll(requests),
        change: (event: FileSystem.WatchEvent) => Queue.offer(changes, event),
        logged: (text: string) =>
            Stream.fromQueue(logs).pipe(
                Stream.filter((entry) => entry.includes(text)),
                Stream.runHead,
                Effect.flatMap(Effect.fromOption),
            ),
        stop: Fiber.interrupt(fiber),
        loaded: Effect.fnUntraced(function* (client: number, session: string) {
            yield* send({ command: 'didAddRuntimeClient', id: client, app: PHOTOSHOP });
            const load = yield* next;
            yield* send({ command: 'reply', requestId: load.requestId, pluginSessionId: session });
            const debug = yield* next;
            yield* send({ command: 'reply', requestId: debug.requestId, wsdebugUrl: 'ws=127.0.0.1:9999/debug' });
            return { load, debug };
        }),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('serve', (suite) => {
    suite.effect.each([{ port: 65_536 }, { port: 'not a port' }])(
        'refuses the developer tool port $port before opening a connection',
        Effect.fnUntraced(function* ({ port }) {
            const { home, plugin } = yield* installed(port);
            const failure = yield* Effect.flip(serve(plugin).pipe(Effect.provideService(UxpPackage.Machine, { platform: 'darwin', home })));
            assert.instanceOf(failure, Schema.SchemaError);
        }),
    );

    suite.effect(
        'loads into no runtime before the developer tool completes its connection, then only into a host the manifest names, past a frame it cannot read',
        Effect.fnUntraced(function* () {
            const tools = yield* developerTools();
            yield* tools.send({ command: 'didAddRuntimeClient', id: 81, app: ILLUSTRATOR });
            yield* tools.send({ command: 'didAddRuntimeClient', id: 39, app: PHOTOSHOP });
            yield* tools.send({ command: 'hostAppLog', details: { message: 'before-completion', appInfo: PHOTOSHOP } });
            yield* tools.logged('before-completion');
            assert.deepStrictEqual(yield* tools.pending, Option.none());
            yield* tools.send({ command: 'future-frame', details: { version: 2 } });
            yield* tools.send({ command: 'didCompleteConnection' });
            const load = yield* tools.next;
            assert.deepStrictEqual([load.clientId, load.message], [39, { command: 'Plugin', action: 'load', params: { provider: { type: 'disk', path: tools.plugin } }, breakOnStart: false }]);
        }),
    );

    suite.effect(
        'debugs the session a load assigns, naming its debugger by WebSocket URL, and unloads it when stopped',
        Effect.fnUntraced(function* () {
            const tools = yield* developerTools();
            yield* tools.send({ command: 'didCompleteConnection' });
            const { load, debug } = yield* tools.loaded(39, 'session-one');
            assert.deepStrictEqual([debug.clientId, debug.message], [39, { command: 'Plugin', action: 'debug', pluginSessionId: 'session-one' }]);
            yield* tools.logged('ws://127.0.0.1:9999/debug');
            yield* tools.stop;
            const unload = yield* tools.next;
            assert.deepStrictEqual([unload.clientId, unload.message], [39, { command: 'Plugin', action: 'unload', pluginSessionId: 'session-one' }]);
            assert.strictEqual(new Set([load.requestId, debug.requestId, unload.requestId]).size, 3);
        }),
    );

    suite.effect(
        'reloads the latest session on each change to the manifest, and on no other change',
        Effect.fnUntraced(function* () {
            const tools = yield* developerTools();
            const path = yield* Path.Path;
            yield* tools.send({ command: 'didCompleteConnection' });
            yield* tools.loaded(39, 'session-one');
            yield* tools.change({ _tag: 'Update', path: path.join(tools.plugin, 'main.js') });
            yield* tools.change({ _tag: 'Remove', path: path.join(tools.plugin, UxpManifest.file) });
            yield* tools.change({ _tag: 'Update', path: path.join(tools.plugin, UxpManifest.file) });
            const first = yield* tools.next;
            yield* tools.send({ command: 'reply', requestId: first.requestId, pluginSessionId: 'session-two' });
            yield* tools.change({ _tag: 'Update', path: path.join(tools.plugin, UxpManifest.file) });
            const second = yield* tools.next;
            assert.deepStrictEqual(
                [first.message, second.message],
                [
                    { command: 'Plugin', action: 'reload', pluginSessionId: 'session-one' },
                    { command: 'Plugin', action: 'reload', pluginSessionId: 'session-two' },
                ],
            );
        }),
    );

    suite.effect(
        'sends no debug for a load the developer tool refused, and loads into the next runtime',
        Effect.fnUntraced(function* () {
            const tools = yield* developerTools();
            yield* tools.send({ command: 'didCompleteConnection' });
            yield* tools.send({ command: 'didAddRuntimeClient', id: 15, app: PHOTOSHOP });
            const load = yield* tools.next;
            yield* tools.send({ command: 'reply', requestId: load.requestId, error: 'disk provider not accessible' });
            yield* tools.logged('disk provider not accessible');
            yield* tools.send({ command: 'didAddRuntimeClient', id: 24, app: PHOTOSHOP });
            const second = yield* tools.next;
            assert.deepStrictEqual([second.clientId, second.message], [24, { command: 'Plugin', action: 'load', params: { provider: { type: 'disk', path: tools.plugin } }, breakOnStart: false }]);
        }),
    );

    suite.effect(
        'abandons a disconnected runtime, ignoring the load reply that arrives after it left',
        Effect.fnUntraced(function* () {
            const tools = yield* developerTools();
            yield* tools.send({ command: 'didCompleteConnection' });
            yield* tools.send({ command: 'didAddRuntimeClient', id: 11, app: PHOTOSHOP });
            const abandoned = yield* tools.next;
            yield* tools.send({ command: 'didRemoveRuntimeClient', id: 11, app: PHOTOSHOP });
            yield* tools.send({ command: 'didAddRuntimeClient', id: 42, app: PHOTOSHOP });
            const active = yield* tools.next;
            yield* tools.send({ command: 'reply', requestId: abandoned.requestId, pluginSessionId: 'abandoned' });
            yield* tools.send({ command: 'reply', requestId: active.requestId, pluginSessionId: 'active' });
            const debug = yield* tools.next;
            assert.deepStrictEqual([debug.clientId, debug.message], [42, { command: 'Plugin', action: 'debug', pluginSessionId: 'active' }]);
        }),
    );
});
