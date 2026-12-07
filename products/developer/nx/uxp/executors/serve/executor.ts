import { once } from 'node:events';
import { basename, dirname, join, posix } from 'node:path';
import process from 'node:process';
import { normalizePath } from '@nx/devkit';
import { executor } from '@rasm/nx/executor';
import { Array, Cause, Deferred, Effect, FiberMap, FileSystem, HashMap, Latch, Number, Option, Path, type Record, Ref, Result, Schema, SchemaGetter, Stream, String } from 'effect';
import { Host, NetAddress } from 'effect/net';
import { Socket } from 'effect/socket';
import { Uxp } from '#/manifest';

// --- [TYPES] ---------------------------------------------------------------------------

type Action = 'load' | 'debug' | 'reload' | 'unload';

interface Session {
    readonly app: App;
    readonly id: string;
}

interface PendingRequest {
    readonly client: number;
    readonly deferred: Deferred.Deferred<Reply, Error>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SERVICE = { server: NetAddress.ipv4Loopback, port: 14_001, path: '/socket/cli', prefs: ['Adobe UXP Developer Tool', 'app_prefs.json'] } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Wire = Schema.fromJsonString(Schema.Json);
class App extends Schema.Opaque<App>()(Schema.Struct({ appId: Schema.String, appName: Schema.String, appVersion: Schema.String })) {}
const ReplyError = Schema.OptionFromOptionalKey(Schema.String).pipe(Schema.decode({ decode: SchemaGetter.transform(Option.filter(String.isNonEmpty)), encode: SchemaGetter.passthrough() }));
class Reply extends Schema.Opaque<Reply>()(Schema.StructWithRest(Schema.Struct({ command: Schema.Literal('reply'), requestId: Schema.Int, error: ReplyError }), [Schema.Record(Schema.String, Schema.Json)])) {}
const Frame = Schema.fromJsonString(
    Schema.Union([
        Schema.Struct({ command: Schema.Literal('didAddRuntimeClient'), id: Schema.Int, app: App }),
        Schema.Struct({ command: Schema.Literal('didRemoveRuntimeClient'), id: Schema.Int, app: App }),
        Schema.Struct({ command: Schema.Literal('didCompleteConnection') }),
        Schema.Struct({ command: Schema.Literal('didPluginUnloaded'), plugin: Schema.Struct({ pluginId: Schema.String, hostPlugInSessionId: Schema.String, appInfo: App }) }),
        Schema.Struct({ command: Schema.Literal('hostAppLog'), details: Schema.Struct({ message: Schema.String, appInfo: App }) }),
        Reply,
    ]).pipe(Schema.toTaggedUnion('command')),
);
const Prefs = Schema.fromJsonString(
    Schema.Struct({
        port: Schema.Union([Schema.Int, Schema.FiniteFromString])
            .check(Schema.isInt(), Schema.isBetween({ minimum: 0, maximum: 65_535 }))
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed(SERVICE.port))),
    }),
);
const LoadReply = Schema.Struct({ pluginSessionId: Schema.NonEmptyString });
const DebugReply = Schema.Struct({ wsdebugUrl: Schema.TemplateLiteralParser(['ws=', Schema.String]) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeFrame = (text: string) => Effect.catchTag(Effect.map(Schema.decodeEffect(Frame)(text), Result.succeed), 'SchemaError', () => Effect.as(Effect.logWarning('skipped unknown UXP Developer Tools frame').pipe(Effect.annotateLogs({ frame: text })), Result.failVoid));

const failMatchingPending = Effect.fnUntraced(function* (pending: Ref.Ref<HashMap.HashMap<number, PendingRequest>>, matches: (entry: PendingRequest) => boolean, reason: Error) {
    const removed = yield* Ref.modify(pending, (current) => [current.pipe(HashMap.filter(matches), HashMap.toValues), HashMap.filter(current, (entry) => !matches(entry))] as const);
    yield* Effect.forEach(removed, ({ deferred }) => Deferred.fail(deferred, reason), { concurrency: 'unbounded', discard: true });
});

const resolveFolders = Effect.fnUntraced(function* (root: string, projectRoot: string, projectName: string, targetName: string, written: readonly string[]) {
    const fs = yield* FileSystem.FileSystem;
    const candidates =
        written.length > 0
            ? written
                  .map(normalizePath)
                  .filter((file) => !file.endsWith(Uxp.ARCHIVE_EXT) && posix.basename(file) === Uxp.MANIFEST_FILE)
                  .map((file) => join(root, file))
            : [join(root, projectRoot, Uxp.MANIFEST_FILE)];
    const folders = yield* Effect.filterMapEffect(
        candidates,
        (file) =>
            fs.readFileString(file).pipe(
                Effect.flatMap(Schema.decodeEffect(Uxp.ManifestJson)),
                Effect.as(Result.succeed(dirname(file))),
                Effect.orElseSucceed(() => Result.failVoid),
            ),
        { concurrency: 'unbounded' },
    );
    return yield* Array.match(folders, {
        onEmpty: () => Effect.fail(new Cause.NoSuchElementError(`${projectName}:${targetName} finds no ${Uxp.MANIFEST_FILE} it takes in what ${written.length > 0 ? 'its builds wrote' : 'its folder holds'}`)),
        onNonEmpty: Effect.succeed,
    });
});

const serveFolder = Effect.fnUntraced(function* (folder: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const readPrefs = Uxp.adobeFolder.pipe(
        Effect.flatMap((adobe) => fs.readFileString(path.join(adobe, ...SERVICE.prefs))),
        Effect.flatMap(Schema.decodeEffect(Prefs)),
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed({ port: SERVICE.port })),
    );
    const [manifest, { port }] = yield* Effect.all([Effect.flatMap(fs.readFileString(path.join(folder, Uxp.MANIFEST_FILE)), Schema.decodeEffect(Uxp.ManifestJson)), readPrefs], { concurrency: 'unbounded' });
    const pluginId = manifest.id;
    const hostApps = new Set(Uxp.hostsOf(manifest).map(({ app }) => app));
    const service = new URL(SERVICE.path, `ws://${Host.formatHostPort(Host.hostPortUnsafe(SERVICE.server, port))}`).href;
    const unavailable = (cause: unknown) => new Cause.UnknownError(cause, `UXP Developer Tools unavailable at ${service}`);
    const socket = yield* Effect.provide(Socket.makeWebSocket(service), Socket.layerWebSocketConstructorGlobal);
    const [writer, pending, counter, activeSessions, loaders, ready] = yield* Effect.all([socket.writer, Ref.make(HashMap.empty<number, PendingRequest>()), Ref.make(0), Ref.make(HashMap.empty<number, Session>()), FiberMap.make<number>(), Latch.make()]);
    const nextRequestId = Ref.updateAndGet(counter, Number.increment);
    const sendPluginAction = (requestId: number, client: number, action: Action, fields: Record.ReadonlyRecord<string, Schema.Json>) => Schema.encodeEffect(Wire)({ command: 'proxy', clientId: client, requestId, message: { ...fields, command: 'Plugin', action } }).pipe(Effect.orDie, Effect.flatMap(writer.write));
    const request = Effect.fnUntraced(function* (client: number, action: Action, fields: Record.ReadonlyRecord<string, Schema.Json>) {
        const [requestId, deferred] = yield* Effect.all([nextRequestId, Deferred.make<Reply, Error>()]);
        const reply = yield* Effect.acquireRelease(Ref.update(pending, HashMap.set(requestId, { client, deferred })), () => Ref.update(pending, HashMap.remove(requestId))).pipe(Effect.andThen(sendPluginAction(requestId, client, action, fields)), Effect.andThen(Deferred.await(deferred)), Effect.scoped);
        return yield* Option.match(reply.error, {
            onNone: () => Effect.succeed(reply),
            onSome: (message) => Effect.fail(new Cause.UnknownError(message, `Plugin/${action} refused: ${message}`)),
        });
    });
    const loadPlugin = Effect.fnUntraced(function* (client: number, app: App) {
        yield* ready.await;
        const { pluginSessionId } = yield* Effect.flatMap(request(client, 'load', { params: { provider: { type: 'disk', path: folder } }, breakOnStart: false }), Schema.decodeUnknownEffect(LoadReply));
        yield* Ref.update(activeSessions, HashMap.set(client, { app, id: pluginSessionId }));
        const { wsdebugUrl } = yield* Effect.flatMap(request(client, 'debug', { pluginSessionId }), Schema.decodeUnknownEffect(DebugReply));
        yield* Effect.logInfo(`${pluginId} loaded in ${app.appName} ${app.appVersion}, debugger ws://${wsdebugUrl[1]}`);
    });
    const reloadSession = ([client, { app, id }]: readonly [number, Session]) =>
        request(client, 'reload', { pluginSessionId: id }).pipe(
            Effect.flatMap(Schema.decodeUnknownEffect(LoadReply)),
            Effect.tap(({ pluginSessionId }) => Ref.update(activeSessions, HashMap.set(client, { app, id: pluginSessionId }))),
            Effect.andThen(Effect.logInfo(`${pluginId} reloaded in ${app.appName}`)),
            Effect.ignoreCause({ log: 'Error', message: `${pluginId} failed to reload in ${app.appName}` }),
        );
    const unloadSession = ([client, { id }]: readonly [number, Session]) => Effect.flatMap(nextRequestId, (requestId) => Effect.ignore(sendPluginAction(requestId, client, 'unload', { pluginSessionId: id })));
    const handleFrame = Frame.to.match({
        reply: (frame) =>
            Ref.get(pending).pipe(
                Effect.map(HashMap.get(frame.requestId)),
                Effect.flatMap(
                    Option.match({
                        onNone: () => Effect.logDebug('ignored reply with no pending request').pipe(Effect.annotateLogs({ requestId: frame.requestId })),
                        onSome: ({ deferred }) => Deferred.succeed(deferred, frame),
                    }),
                ),
            ),
        didCompleteConnection: () => Effect.andThen(ready.open, Effect.logInfo(`connected to UXP Developer Tools at ${service}, loading ${pluginId} into ${[...hostApps].join(', ')} hosts`)),
        didAddRuntimeClient: ({ id, app }) => (hostApps.has(app.appId) ? FiberMap.run(loaders, id, loadPlugin(id, app).pipe(Effect.ignoreCause({ log: 'Error', message: `${pluginId} failed to load in ${app.appName}` }))).pipe(Effect.asVoid) : Effect.void),
        didRemoveRuntimeClient: ({ id, app }) =>
            hostApps.has(app.appId)
                ? failMatchingPending(pending, (entry) => entry.client === id, new Cause.UnknownError(id, `${app.appName} disconnected before answering`)).pipe(
                      Effect.andThen(FiberMap.remove(loaders, id)),
                      Effect.andThen(Ref.update(activeSessions, HashMap.remove(id))),
                      Effect.andThen(Effect.logInfo(`${app.appName} disconnected`)),
                  )
                : Effect.void,
        didPluginUnloaded: ({ plugin: { pluginId: unloaded, hostPlugInSessionId, appInfo } }) => (unloaded === pluginId ? activeSessions.pipe(Ref.update(HashMap.filter(({ id }) => id !== hostPlugInSessionId)), Effect.andThen(Effect.logInfo(`${pluginId} unloaded from ${appInfo.appName}`))) : Effect.void),
        hostAppLog: ({ details }) => (hostApps.has(details.appInfo.appId) ? Effect.logInfo(details.message) : Effect.void),
    });
    const pull = yield* Effect.mapError(Socket.readerString(socket), unavailable);
    const currentSessions = activeSessions.pipe(Ref.get, Effect.map(HashMap.toEntries));
    const failAllPending = (reason: string) => failMatchingPending(pending, () => true, new Cause.UnknownError(service, reason));
    yield* Effect.addFinalizer(() => failAllPending(`UXP Developer Tools closed ${service}`).pipe(Effect.andThen(Effect.flatMap(currentSessions, Effect.forEach(unloadSession, { concurrency: 'unbounded', discard: true })))));
    const receiveFrames = pull.pipe(Effect.succeed, Stream.fromPull, Stream.mapError(unavailable), Stream.filterMapEffect(decodeFrame), Stream.runForEach(handleFrame), Effect.ensuring(failAllPending(`UXP Developer Tools socket closed ${service}`)));
    const watchManifest = fs.watch(folder).pipe(
        Stream.filter((event) => event._tag !== 'Remove' && basename(event.path) === Uxp.MANIFEST_FILE),
        Stream.mapEffect(() => currentSessions),
        Stream.runForEach(Effect.forEach(reloadSession, { concurrency: 'unbounded', discard: true })),
    );
    yield* Effect.raceFirst(receiveFrames, watchManifest);
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

const serveUxp = executor(
    Schema.Struct({}).annotate({
        description: 'Serves an unpacked Adobe UXP plugin build to running Adobe hosts through UXP Developer Tools, reloading on manifest updates and unloading at exit',
    }),
    function* (_options, { files, project, root, targetName = 'serve' }) {
        const folders = yield* resolveFolders(root, project.data.root, project.name, targetName, yield* files);
        yield* Effect.raceAllFirst([Effect.forEach(folders, serveFolder, { concurrency: 'unbounded', discard: true }), ...['SIGINT', 'SIGTERM'].map((signalName) => Effect.promise((signal) => once(process, signalName, { signal })))]);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { serveUxp };
