import { once } from 'node:events';
import { basename } from 'node:path';
import process from 'node:process';
import { executor } from '@rasm/nx/executor';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Deferred, Effect, FiberMap, FileSystem, Function, HashMap, Latch, Number, Option, Path, Predicate, type Record, Ref, Schema, SchemaGetter, Stream, String, Struct } from 'effect';
import { Host, NetAddress } from 'effect/net';
import { Socket } from 'effect/socket';
import { adobeFolder } from '#/adobe';
import { UxpError } from '#/errors';
import { Manifest } from '#/manifest';

// --- [MODELS] --------------------------------------------------------------------------

class App extends Schema.Opaque<App>()(Schema.Struct({ appId: Schema.String, appName: Schema.String, appVersion: Schema.String })) {}
class Reply extends Schema.Opaque<Reply>()(
    Schema.StructWithRest(
        Schema.Struct({
            command: Schema.Literal('reply'),
            requestId: Schema.Int,
            error: Schema.OptionFromOptionalKey(Schema.String).pipe(Schema.decode({ decode: SchemaGetter.transform(Option.filter(String.isNonEmpty)), encode: SchemaGetter.passthrough() })),
        }),
        [Schema.Record(Schema.String, Schema.Json)],
    ),
) {}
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
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed(14_001))),
    }),
);
const Wire = Schema.fromJsonString(Schema.Json);
const LoadReply = Schema.Struct({ pluginSessionId: Schema.NonEmptyString });
const DebugReply = Schema.Struct({ wsdebugUrl: Schema.TemplateLiteralParser(['ws=', Schema.String]) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const serveUxp = executor(
    Schema.Struct({}).annotate({
        description: 'Serves an unpacked Adobe UXP plugin build to running Adobe hosts through UXP Developer Tools, reloading on manifest updates and unloading at exit',
    }),
    function* (_options, context) {
        const [fs, path, adobe] = yield* Effect.all([FileSystem.FileSystem, Path.Path, adobeFolder]);
        const { port } = yield* fs.readFileString(path.join(adobe, 'Adobe UXP Developer Tool', 'app_prefs.json')).pipe(
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed('{}')),
            Effect.flatMap(Schema.decodeEffect(Prefs)),
        );
        const service = new URL('/socket/cli', `ws://${Host.formatHostPort(Host.hostPortUnsafe(NetAddress.ipv4Loopback, port))}`).href;
        const unavailable = UxpError.of({ _tag: 'Unavailable' }, service);
        yield* Effect.raceAllFirst([
            Effect.forEach(
                yield* Manifest.locate(context),
                Effect.fnUntraced(function* ({ manifest, folder }) {
                    const hosts: ReadonlySet<string> = new Set(manifest.hosts.map(Struct.get('app')));
                    const socket = yield* Effect.provide(Socket.makeWebSocket(service), Socket.layerWebSocketConstructorGlobal);
                    const [writer, pending, counter, sessions, loaders, ready] = yield* Effect.all([
                        socket.writer,
                        Ref.make(HashMap.empty<number, { readonly client: number; readonly deferred: Deferred.Deferred<Reply, UxpError> }>()),
                        Ref.make(0),
                        Ref.make(HashMap.empty<number, { readonly app: App; readonly id: string }>()),
                        FiberMap.make<number>(),
                        Latch.make(),
                    ]);
                    const nextRequestId = Ref.updateAndGet(counter, Number.increment);
                    const current = sessions.pipe(Ref.get, Effect.map(HashMap.toEntries));
                    const forHost = (app: App) => Effect.when(Effect.succeed(hosts.has(app.appId)));
                    const write = (client: number, message: Record.ReadonlyRecord<string, Schema.Json>) => (requestId: number) => Schema.encodeEffect(Wire)({ command: 'proxy', clientId: client, requestId, message: { ...message, command: 'Plugin' } }).pipe(Effect.orDie, Effect.flatMap(writer.write));
                    const fail = (matches: Predicate.Predicate<{ readonly client: number }>, error: UxpError) =>
                        Ref.modify(pending, (requests) => [requests.pipe(HashMap.filter(matches), HashMap.toValues), HashMap.filter(requests, Predicate.not(matches))] as const).pipe(Effect.flatMap(Effect.forEach(({ deferred }) => Deferred.fail(deferred, error), { concurrency: 'unbounded', discard: true })));
                    const closed = fail(Function.constTrue, UxpError.of({ _tag: 'Disconnected' }, service)());
                    const request = Effect.fnUntraced(function* (client: number, message: { readonly action: string } & Record.ReadonlyRecord<string, Schema.Json>) {
                        const [requestId, deferred] = yield* Effect.all([nextRequestId, Deferred.make<Reply, UxpError>()]);
                        const reply = yield* Effect.acquireRelease(Ref.update(pending, HashMap.set(requestId, { client, deferred })), () => Ref.update(pending, HashMap.remove(requestId))).pipe(Effect.andThen(write(client, message)(requestId)), Effect.andThen(Deferred.await(deferred)), Effect.scoped);
                        return yield* Option.match(reply.error, { onNone: () => Effect.succeed(reply), onSome: (answer) => UxpError.of({ _tag: 'Refused', answer }, `Plugin/${message.action}`)() });
                    });
                    const handle = Frame.to.match({
                        reply: (frame) =>
                            pending.pipe(
                                Ref.get,
                                Effect.map(HashMap.get(frame.requestId)),
                                Effect.flatMap(
                                    Option.match({
                                        onNone: () => Effect.logDebug('ignored reply with no pending request').pipe(Effect.annotateLogs({ requestId: frame.requestId })),
                                        onSome: ({ deferred }) => Deferred.succeed(deferred, frame),
                                    }),
                                ),
                            ),
                        didCompleteConnection: () => Effect.andThen(ready.open, Effect.logInfo(`connected to UXP Developer Tools at ${service}, loading ${manifest.id} into ${[...hosts].join(', ')} hosts`)),
                        didAddRuntimeClient: ({ id, app }) =>
                            FiberMap.run(
                                loaders,
                                id,
                                Effect.gen(function* () {
                                    yield* ready.await;
                                    const { pluginSessionId } = yield* Effect.flatMap(request(id, { action: 'load', params: { provider: { type: 'disk', path: folder } }, breakOnStart: false }), Schema.decodeUnknownEffect(LoadReply));
                                    yield* Ref.update(sessions, HashMap.set(id, { app, id: pluginSessionId }));
                                    const { wsdebugUrl } = yield* Effect.flatMap(request(id, { action: 'debug', pluginSessionId }), Schema.decodeUnknownEffect(DebugReply));
                                    yield* Effect.logInfo(`${manifest.id} loaded in ${app.appName} ${app.appVersion}, debugger ws://${wsdebugUrl[1]}`);
                                }).pipe(Effect.ignoreCause({ log: 'Error', message: `${manifest.id} failed to load in ${app.appName}` })),
                            ).pipe(forHost(app)),
                        didRemoveRuntimeClient: ({ id, app }) =>
                            fail(({ client }) => client === id, UxpError.of({ _tag: 'Disconnected' }, app.appName)()).pipe(Effect.andThen(FiberMap.remove(loaders, id)), Effect.andThen(Ref.update(sessions, HashMap.remove(id))), Effect.andThen(Effect.logInfo(`${app.appName} disconnected`)), forHost(app)),
                        didPluginUnloaded: ({ plugin }) =>
                            Ref.update(
                                sessions,
                                HashMap.filter(({ id }) => id !== plugin.hostPlugInSessionId),
                            ).pipe(Effect.andThen(Effect.logInfo(`${manifest.id} unloaded from ${plugin.appInfo.appName}`)), Effect.when(Effect.succeed(plugin.pluginId === manifest.id))),
                        hostAppLog: ({ details }) => Effect.logInfo(details.message).pipe(forHost(details.appInfo)),
                    });
                    const pull = yield* Effect.mapError(Socket.readerString(socket), unavailable);
                    yield* Effect.addFinalizer(() => closed.pipe(Effect.andThen(current), Effect.flatMap(Effect.forEach(([client, { id }]) => nextRequestId.pipe(Effect.flatMap(write(client, { action: 'unload', pluginSessionId: id })), Effect.ignore), { concurrency: 'unbounded', discard: true }))));
                    yield* Effect.raceFirst(
                        pull.pipe(
                            Effect.succeed,
                            Stream.fromPull,
                            Stream.mapError(unavailable),
                            Stream.filterMapEffect((text) =>
                                Schema.decodeEffect(Frame)(text).pipe(
                                    Effect.tapError(() => Effect.logWarning('skipped unknown UXP Developer Tools frame').pipe(Effect.annotateLogs({ frame: text }))),
                                    Effect.result,
                                ),
                            ),
                            Stream.runForEach(handle),
                            Effect.ensuring(closed),
                        ),
                        fs.watch(folder).pipe(
                            Stream.filter((event) => event._tag !== 'Remove' && basename(event.path) === UxpManifest.file),
                            Stream.mapEffect(() => current),
                            Stream.runForEach(
                                Effect.forEach(
                                    ([client, { app, id }]) =>
                                        request(client, { action: 'reload', pluginSessionId: id }).pipe(
                                            Effect.flatMap(Schema.decodeUnknownEffect(LoadReply)),
                                            Effect.tap(({ pluginSessionId }) => Ref.update(sessions, HashMap.set(client, { app, id: pluginSessionId }))),
                                            Effect.andThen(Effect.logInfo(`${manifest.id} reloaded in ${app.appName}`)),
                                            Effect.ignoreCause({ log: 'Error', message: `${manifest.id} failed to reload in ${app.appName}` }),
                                        ),
                                    { concurrency: 'unbounded', discard: true },
                                ),
                            ),
                        ),
                    );
                }, Effect.scoped),
                { concurrency: 'unbounded', discard: true },
            ),
            ...['SIGINT', 'SIGTERM'].map((signalName) => Effect.promise((signal) => once(process, signalName, { signal }))),
        ]);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { serveUxp };
