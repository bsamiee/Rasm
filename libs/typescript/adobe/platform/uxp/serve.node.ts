import { HostError } from '@rasm/object-model/errors';
import { Cause, Deferred, Duration, Effect, FiberMap, FileSystem, HashMap, Latch, Number, Option, Path, type Record, Ref, Result, Schema, SchemaGetter, Stream, String } from 'effect';
import { Host, NetAddress } from 'effect/net';
import { Socket } from 'effect/socket';
import { UxpManifest } from '#/manifest.shared';
import { UxpPackage } from '#/packaging.node';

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

// --- [COMPOSITION] ---------------------------------------------------------------------

const serve = Effect.fn('serve')(function* (folder: string, { answerTimeout, reloadDebounce }: { readonly answerTimeout: Duration.Duration; readonly reloadDebounce: Duration.Duration }) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const readPrefs = UxpPackage.adobeFolder.pipe(
        Effect.flatMap((adobe) => fs.readFileString(path.join(adobe, ...SERVICE.prefs))),
        Effect.flatMap(Schema.decodeEffect(Prefs)),
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed({ port: SERVICE.port })),
    );
    const [manifest, { port }] = yield* Effect.all([Effect.flatMap(fs.readFileString(path.join(folder, UxpManifest.file)), Schema.decodeEffect(UxpManifest.Package)), readPrefs], { concurrency: 'unbounded' });
    const service = new URL(SERVICE.path, `ws://${Host.formatHostPort(Host.hostPortUnsafe(SERVICE.server, port))}`).href;
    const unavailable = HostError.of({ _tag: 'Unavailable' }, `UXP Developer Tools at ${service}`);
    const socket = yield* Effect.provide(Socket.makeWebSocket(service), Socket.layerWebSocketConstructorGlobal);
    const [writer, pending, counter, activeSessions, loaders, ready] = yield* Effect.all([socket.writer, Ref.make(HashMap.empty<number, Deferred.Deferred<Reply>>()), Ref.make(0), Ref.make(HashMap.empty<number, { readonly app: App; readonly id: string }>()), FiberMap.make<number>(), Latch.make()]);
    const nextRequestId = Ref.updateAndGet(counter, Number.increment);
    const sendPluginAction = (requestId: number, client: number, message: Record.ReadonlyRecord<string, Schema.Json> & { readonly action: 'load' | 'debug' | 'reload' | 'unload' }) =>
        Schema.encodeEffect(Wire)({ command: 'proxy', clientId: client, requestId, message: { ...message, command: 'Plugin' } }).pipe(Effect.orDie, Effect.flatMap(writer.write));
    const request = Effect.fnUntraced(function* (client: number, message: Parameters<typeof sendPluginAction>[2]) {
        const [requestId, answer] = yield* Effect.all([nextRequestId, Deferred.make<Reply>()]);
        const reply = yield* Effect.acquireUseRelease(
            Ref.update(pending, HashMap.set(requestId, answer)),
            () => Effect.andThen(sendPluginAction(requestId, client, message), Deferred.await(answer)).pipe(Effect.timeoutOrElse({ duration: answerTimeout, orElse: () => new Cause.TimeoutError(`Plugin/${message.action} unanswered within ${Duration.format(answerTimeout)}`) })),
            () => Ref.update(pending, HashMap.remove(requestId)),
        );
        return yield* Option.match(reply.error, { onNone: () => Effect.succeed(reply), onSome: HostError.refused(`Plugin/${message.action}`) });
    });
    const attach = (client: number, app: App, message: Parameters<typeof sendPluginAction>[2]) =>
        request(client, message).pipe(
            Effect.flatMap(Schema.decodeUnknownEffect(LoadReply)),
            Effect.tap(({ pluginSessionId }) => Ref.update(activeSessions, HashMap.set(client, { app, id: pluginSessionId }))),
        );
    const handleFrame = Frame.to.match({
        reply: Effect.fnUntraced(function* (frame) {
            const waiting = HashMap.get(yield* Ref.get(pending), frame.requestId);
            return yield* Option.match(waiting, { onNone: () => Effect.logDebug('ignored reply with no pending request').pipe(Effect.annotateLogs({ requestId: frame.requestId })), onSome: (answer) => Deferred.succeed(answer, frame) });
        }),
        didCompleteConnection: () => Effect.andThen(ready.open, Effect.logInfo(`connected to UXP Developer Tools at ${service}, loading ${manifest.id} into ${manifest.host.app} hosts`)),
        didAddRuntimeClient: ({ id, app }) =>
            Effect.gen(function* () {
                yield* ready.await;
                const { pluginSessionId } = yield* attach(id, app, { action: 'load', params: { provider: { type: 'disk', path: folder } }, breakOnStart: false });
                const { wsdebugUrl } = yield* Effect.flatMap(request(id, { action: 'debug', pluginSessionId }), Schema.decodeUnknownEffect(DebugReply));
                yield* Effect.logInfo(`${manifest.id} loaded in ${app.appName} ${app.appVersion}, debugger ws://${wsdebugUrl[1]}`);
            }).pipe(Effect.ignoreCause({ log: 'Error', message: `${manifest.id} failed to load in ${app.appName}` }), FiberMap.run(loaders, id), Effect.when(Effect.succeed(app.appId === manifest.host.app))),
        didRemoveRuntimeClient: ({ id, app }) => FiberMap.remove(loaders, id).pipe(Effect.andThen(Ref.update(activeSessions, HashMap.remove(id))), Effect.andThen(Effect.logInfo(`${app.appName} disconnected`)), Effect.when(Effect.succeed(app.appId === manifest.host.app))),
        didPluginUnloaded: ({ plugin: { pluginId, hostPlugInSessionId, appInfo } }) => activeSessions.pipe(Ref.update(HashMap.filter(({ id }) => id !== hostPlugInSessionId)), Effect.andThen(Effect.logInfo(`${manifest.id} unloaded from ${appInfo.appName}`)), Effect.when(Effect.succeed(pluginId === manifest.id))),
        hostAppLog: ({ details }) => Effect.logInfo(details.message).pipe(Effect.when(Effect.succeed(details.appInfo.appId === manifest.host.app))),
    });
    const pull = yield* Effect.mapError(Socket.readerString(socket), unavailable);
    yield* Effect.addFinalizer(() => Ref.get(activeSessions).pipe(Effect.flatMap(Effect.forEach(([client, session]) => Effect.flatMap(nextRequestId, (requestId) => Effect.ignore(sendPluginAction(requestId, client, { action: 'unload', pluginSessionId: session.id }))), { concurrency: 'unbounded', discard: true }))));
    const receiveFrames = pull.pipe(
        Effect.succeed,
        Stream.fromPull,
        Stream.mapError(unavailable),
        Stream.filterMapEffect((text) => Effect.catchTag(Effect.map(Schema.decodeEffect(Frame)(text), Result.succeed), 'SchemaError', () => Effect.as(Effect.logWarning('skipped unknown UXP Developer Tools frame').pipe(Effect.annotateLogs({ frame: text })), Result.failVoid))),
        Stream.runForEach(handleFrame),
    );
    const watchFolder = fs.watch(folder).pipe(
        Stream.debounce(reloadDebounce),
        Stream.mapEffect(() => Ref.get(activeSessions)),
        Stream.runForEach(
            Effect.forEach(
                ([client, session]) => attach(client, session.app, { action: 'reload', pluginSessionId: session.id }).pipe(Effect.andThen(Effect.logInfo(`${manifest.id} reloaded in ${session.app.appName}`)), Effect.ignoreCause({ log: 'Error', message: `${manifest.id} failed to reload in ${session.app.appName}` })),
                { discard: true },
            ),
        ),
    );
    return yield* Effect.all([receiveFrames, watchFolder], { concurrency: 'unbounded', discard: true });
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
