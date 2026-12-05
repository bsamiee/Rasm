import { HostError } from '@rasm/object-model/host-error';
import { Cause, Deferred, Duration, Effect, FiberMap, FileSystem, HashMap, Latch, Number, Option, Path, type Record, Ref, Result, Schema, SchemaGetter, Stream, String } from 'effect';
import { Host, NetAddress } from 'effect/net';
import { Socket } from 'effect/socket';
import { UxpManifest } from '#/manifest.shared';
import { UxpPackage } from '#/packaging.node';

// --- [TYPES] ---------------------------------------------------------------------------

type Action = 'load' | 'debug' | 'reload' | 'unload';
interface Session {
    readonly client: number;
    readonly app: typeof App.Type;
    readonly id: string;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SERVICE = { server: NetAddress.ipv4Loopback, port: 14_001, path: '/socket/cli', prefs: ['Adobe UXP Developer Tool', 'app_prefs.json'] } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Wire = Schema.fromJsonString(Schema.Json);
const App = Schema.Struct({ appId: Schema.String, appName: Schema.String, appVersion: Schema.String });
const ReplyError = Schema.OptionFromOptionalKey(Schema.String).pipe(Schema.decode({ decode: SchemaGetter.transform(Option.filter(String.isNonEmpty)), encode: SchemaGetter.passthrough() }));
const Reply = Schema.StructWithRest(Schema.Struct({ command: Schema.Literal('reply'), requestId: Schema.Int, error: ReplyError }), [Schema.Record(Schema.String, Schema.Json)]);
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

// --- [COMPOSITION] ---------------------------------------------------------------------

const serve = Effect.fn('serve')(function* (folder: string, { answerTimeout = '5 seconds', reloadDebounce = '1 second' }: { readonly answerTimeout?: Duration.Input | undefined; readonly reloadDebounce?: Duration.Input | undefined } = {}) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const timeout = Duration.fromInputUnsafe(answerTimeout);
    const readManifest = Effect.flatMap(fs.readFileString(path.join(folder, UxpManifest.file)), Schema.decodeEffect(UxpManifest.Package));
    const readPrefs = UxpPackage.adobeFolder.pipe(
        Effect.flatMap((adobe) => fs.readFileString(path.join(adobe, ...SERVICE.prefs))),
        Effect.flatMap(Schema.decodeEffect(Prefs)),
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed({ port: SERVICE.port })),
    );
    const [{ id: plugin, host }, { port }] = yield* Effect.all([readManifest, readPrefs], { concurrency: 'unbounded' });
    const service = new URL(SERVICE.path, `ws://${Host.formatHostPort(Host.hostPortUnsafe(SERVICE.server, port))}`).href;
    const unavailable = HostError.of({ _tag: 'Unavailable' }, `UXP Developer Tools at ${service}`);
    const socket = yield* Effect.provide(Socket.makeWebSocket(service), Socket.layerWebSocketConstructorGlobal);
    const [writer, pending, counter, activeSessions, loaders, ready] = yield* Effect.all([
        socket.writer,
        Ref.make(HashMap.empty<number, Deferred.Deferred<typeof Reply.Type>>()),
        Ref.make(0),
        Ref.make(HashMap.empty<number, Session>()),
        FiberMap.make<number>(),
        Latch.make(),
    ]);
    const nextRequestId = Ref.updateAndGet(counter, Number.increment);
    const sendPluginAction = (requestId: number, client: number, action: Action, fields: Record.ReadonlyRecord<string, Schema.Json>) => Effect.flatMap(Effect.orDie(Schema.encodeEffect(Wire)({ command: 'proxy', clientId: client, requestId, message: { ...fields, command: 'Plugin', action } })), writer.write);
    const request = Effect.fnUntraced(function* (client: number, action: Action, fields: Record.ReadonlyRecord<string, Schema.Json>) {
        const [requestId, answer] = yield* Effect.all([nextRequestId, Deferred.make<typeof Reply.Type>()]);
        const reply = yield* Effect.acquireUseRelease(
            Ref.update(pending, HashMap.set(requestId, answer)),
            () =>
                Effect.andThen(sendPluginAction(requestId, client, action, fields), Deferred.await(answer)).pipe(
                    Effect.timeoutOrElse({ duration: timeout, orElse: () => new Cause.TimeoutError(`Plugin/${action} unanswered within ${Duration.format(timeout)}`) }),
                ),
            () => Ref.update(pending, HashMap.remove(requestId)),
        );
        return yield* Option.match(reply.error, { onNone: () => Effect.succeed(reply), onSome: HostError.refused(`Plugin/${action}`) });
    });
    const loadPlugin = Effect.fnUntraced(function* (client: number, app: typeof App.Type) {
        yield* ready.await;
        const { pluginSessionId } = yield* Effect.flatMap(request(client, 'load', { params: { provider: { type: 'disk', path: folder } }, breakOnStart: false }), Schema.decodeUnknownEffect(LoadReply));
        yield* Ref.update(activeSessions, HashMap.set(client, { client, app, id: pluginSessionId }));
        const { wsdebugUrl } = yield* Effect.flatMap(request(client, 'debug', { pluginSessionId }), Schema.decodeUnknownEffect(DebugReply));
        yield* Effect.logInfo(`${plugin} loaded in ${app.appName} ${app.appVersion}, debugger ws://${wsdebugUrl[1]}`);
    });
    const reloadSession = ({ client, app, id }: Session) =>
        request(client, 'reload', { pluginSessionId: id }).pipe(
            Effect.flatMap(Schema.decodeUnknownEffect(LoadReply)),
            Effect.tap(({ pluginSessionId }) => Ref.update(activeSessions, HashMap.set(client, { client, app, id: pluginSessionId }))),
            Effect.andThen(Effect.logInfo(`${plugin} reloaded in ${app.appName}`)),
            Effect.catchCause((cause) => Effect.logError(`${plugin} failed to reload in ${app.appName}`, cause)),
        );
    const unloadSession = ({ client, id }: Session) => Effect.flatMap(nextRequestId, (requestId) => Effect.ignore(sendPluginAction(requestId, client, 'unload', { pluginSessionId: id })));
    const handleFrame = Frame.to.match({
        reply: (frame) =>
            Ref.get(pending).pipe(
                Effect.map(HashMap.get(frame.requestId)),
                Effect.flatMap(
                    Option.match({
                        onNone: () => Effect.logDebug('ignored reply with no pending request').pipe(Effect.annotateLogs({ requestId: frame.requestId })),
                        onSome: (answer) => Deferred.succeed(answer, frame),
                    }),
                ),
            ),
        didCompleteConnection: () => Effect.andThen(ready.open, Effect.logInfo(`connected to UXP Developer Tools at ${service}, loading ${plugin} into ${host.app} hosts`)),
        didAddRuntimeClient: ({ id, app }) =>
            app.appId === host.app
                ? FiberMap.run(
                      loaders,
                      id,
                      loadPlugin(id, app).pipe(Effect.tapCause((cause) => Effect.logError(`${plugin} failed to load in ${app.appName}`, cause))),
                  ).pipe(Effect.asVoid)
                : Effect.void,
        didRemoveRuntimeClient: ({ id, app }) =>
            app.appId === host.app
                ? FiberMap.remove(loaders, id).pipe(Effect.andThen(Ref.update(activeSessions, HashMap.remove(id))), Effect.andThen(Effect.logInfo(`${app.appName} disconnected`)))
                : Effect.void,
        didPluginUnloaded: ({ plugin: { pluginId, hostPlugInSessionId, appInfo } }) =>
            pluginId === plugin
                ? Effect.andThen(
                      Ref.update(
                          activeSessions,
                          HashMap.filter(({ id }) => id !== hostPlugInSessionId),
                      ),
                      Effect.logInfo(`${plugin} unloaded from ${appInfo.appName}`),
                  )
                : Effect.void,
        hostAppLog: ({ details }) => (details.appInfo.appId === host.app ? Effect.logInfo(details.message) : Effect.void),
    });
    const pull = yield* Effect.mapError(Socket.readerString(socket), unavailable);
    const currentSessions = Effect.map(Ref.get(activeSessions), HashMap.toValues);
    yield* Effect.addFinalizer(() => Effect.flatMap(currentSessions, Effect.forEach(unloadSession, { concurrency: 'unbounded', discard: true })));
    const receiveFrames = pull.pipe(Effect.succeed, Stream.fromPull, Stream.mapError(unavailable), Stream.filterMapEffect(decodeFrame), Stream.runForEach(handleFrame));
    const watchFolder = fs.watch(folder).pipe(
        Stream.debounce(reloadDebounce),
        Stream.mapEffect(() => currentSessions),
        Stream.runForEach(Effect.forEach(reloadSession, { discard: true })),
    );
    return yield* Effect.all([receiveFrames, watchFolder], { concurrency: 'unbounded', discard: true });
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
