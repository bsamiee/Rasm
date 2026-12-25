import { ObjectModelError } from '@rasm/object-model/errors';
import { Deferred, Effect, FiberMap, FileSystem, Function, HashMap, Latch, type LogLevel, Number, Option, Path, Predicate, type Record, Ref, Schema, SchemaGetter, Stream, String, Struct } from 'effect';
import { Host, NetAddress } from 'effect/net';
import { Socket } from 'effect/socket';
import { UxpManifest } from '#/manifest';
import { UxpPackage } from '#/package.node';

// --- [VALUES] --------------------------------------------------------------------------

const SERVICE = { server: NetAddress.ipv4Loopback, port: 14_001, path: '/socket/cli', prefs: ['Adobe UXP Developer Tool', 'app_prefs.json'] } as const;
const LEVELS = new Map<string, LogLevel.Severity>([
    ['error', 'Error'],
    ['warn', 'Warn'],
    ['verbose', 'Debug'],
]);

// --- [TYPES] ---------------------------------------------------------------------------

const App = Schema.Struct({ appId: Schema.String, appName: Schema.String, appVersion: Schema.String });
const ReplyError = Schema.OptionFromOptionalKey(Schema.String).pipe(Schema.decode({ decode: SchemaGetter.transform(Option.filter(String.isNonEmpty)), encode: SchemaGetter.passthrough() }));
const Reply = Schema.StructWithRest(Schema.Struct({ command: Schema.Literal('reply'), requestId: Schema.Int, error: ReplyError }), [Schema.Record(Schema.String, Schema.Json)]);
const Frame = Schema.fromJsonString(
    Schema.Union([
        Schema.Struct({ command: Schema.Literal('didAddRuntimeClient'), id: Schema.Int, app: App }),
        Schema.Struct({ command: Schema.Literal('didRemoveRuntimeClient'), id: Schema.Int, app: App }),
        Schema.Struct({ command: Schema.Literal('didCompleteConnection') }),
        Schema.Struct({ command: Schema.Literal('didPluginUnloaded'), plugin: Schema.Struct({ pluginId: Schema.String, hostPlugInSessionId: Schema.String, appInfo: App }) }),
        Schema.Struct({ command: Schema.Literal('hostAppLog'), details: Schema.Struct({ level: Schema.optionalKey(Schema.String), message: Schema.String, appInfo: App }) }),
        Reply,
    ]).pipe(Schema.toTaggedUnion('command')),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeMessage = Schema.encodeEffect(Schema.fromJsonString(Schema.Json));
const decodePreferences = Schema.decodeEffect(
    Schema.fromJsonString(
        Schema.Struct({
            port: Schema.Union([Schema.Int, Schema.FiniteFromString])
                .check(Schema.isInt(), Schema.isBetween({ minimum: 0, maximum: 65_535 }))
                .pipe(Schema.withDecodingDefaultKey(Effect.succeed(SERVICE.port))),
        }),
    ),
);
const decodeLoadReply = Schema.decodeUnknownEffect(Schema.Struct({ pluginSessionId: Schema.NonEmptyString }));
const decodeDebugReply = Schema.decodeUnknownEffect(Schema.Struct({ wsdebugUrl: Schema.TemplateLiteralParser(['ws=', Schema.String]) }));
const decodePackage = Schema.decodeEffect(UxpManifest.Package);
const decodeFrame = Schema.decodeEffect(Frame);

const serveUxp = Effect.fn('serveUxp')(function* (folder: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const readPrefs = UxpPackage.adobeFolder.pipe(
        Effect.flatMap((adobe) => fs.readFileString(path.join(adobe, ...SERVICE.prefs))),
        Effect.flatMap(decodePreferences),
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed({ port: SERVICE.port })),
    );
    const [manifest, { port }] = yield* Effect.all([Effect.flatMap(fs.readFileString(path.join(folder, UxpManifest.file)), decodePackage), readPrefs], { concurrency: 'unbounded' });
    const hosts: ReadonlySet<string> = new Set(manifest.host.map(Struct.get('app')));
    const service = new URL(SERVICE.path, `ws://${Host.formatHostPort(Host.hostPortUnsafe(SERVICE.server, port))}`).href;
    const toolsUnavailable = ObjectModelError.unavailable(`UXP Developer Tools at ${service}`);
    const socket = yield* Effect.provide(Socket.makeWebSocket(service), Socket.layerWebSocketConstructorGlobal);
    const [writer, pendingRequests, counter, sessions, loaders, ready] = yield* Effect.all([
        socket.writer,
        Ref.make(HashMap.empty<number, { readonly client: number; readonly answer: Deferred.Deferred<typeof Reply.Type, ObjectModelError> }>()),
        Ref.make(0),
        Ref.make(HashMap.empty<number, { readonly app: typeof App.Type; readonly id: string }>()),
        FiberMap.make<number>(),
        Latch.make(),
    ]);
    const nextRequestId = Ref.updateAndGet(counter, Number.increment);
    const current = sessions.pipe(Ref.get, Effect.map(HashMap.toEntries));
    const forHost = (app: typeof App.Type) => Effect.when(Effect.succeed(hosts.has(app.appId)));
    const sendPluginAction = (client: number, message: Record.ReadonlyRecord<string, Schema.Json> & { readonly action: 'load' | 'debug' | 'reload' | 'unload' }) => (requestId: number) =>
        encodeMessage({ command: 'proxy', clientId: client, requestId, message: { ...message, command: 'Plugin' } }).pipe(Effect.orDie, Effect.flatMap(writer.write));
    const fail = (matches: Predicate.Predicate<{ readonly client: number }>, error: ObjectModelError) =>
        Ref.modify(pendingRequests, (requests) => [requests.pipe(HashMap.filter(matches), HashMap.toValues), HashMap.filter(requests, Predicate.not(matches))] as const).pipe(Effect.flatMap(Effect.forEach(({ answer }) => Deferred.fail(answer, error), { concurrency: 'unbounded', discard: true })));
    const failAll = fail(Function.constTrue, toolsUnavailable());
    const request = Effect.fnUntraced(function* (client: number, message: Parameters<typeof sendPluginAction>[1]) {
        const [requestId, answer] = yield* Effect.all([nextRequestId, Deferred.make<typeof Reply.Type, ObjectModelError>()]);
        const reply = yield* Ref.update(pendingRequests, HashMap.set(requestId, { client, answer })).pipe(Effect.andThen(sendPluginAction(client, message)(requestId)), Effect.andThen(Deferred.await(answer)), Effect.ensuring(Ref.update(pendingRequests, HashMap.remove(requestId))));
        return yield* Option.match(reply.error, { onNone: () => Effect.succeed(reply), onSome: ObjectModelError.refused(`Plugin/${message.action}`) });
    });
    const handleFrame = Frame.to.match({
        reply: Effect.fnUntraced(function* (frame) {
            const pendingRequest = HashMap.get(yield* Ref.get(pendingRequests), frame.requestId);
            return yield* Option.match(pendingRequest, { onNone: () => Effect.logDebug('ignored reply with no pending request').pipe(Effect.annotateLogs({ requestId: frame.requestId })), onSome: ({ answer }) => Deferred.succeed(answer, frame) });
        }),
        didCompleteConnection: () => Effect.andThen(ready.open, Effect.logInfo(`connected to UXP Developer Tools at ${service}, loading ${manifest.id} into ${[...hosts].join(', ')} hosts`)),
        didAddRuntimeClient: ({ id, app }) =>
            Effect.gen(function* () {
                yield* ready.await;
                const { pluginSessionId } = yield* Effect.flatMap(request(id, { action: 'load', params: { provider: { type: 'disk', path: folder } }, breakOnStart: false }), decodeLoadReply);
                yield* Ref.update(sessions, HashMap.set(id, { app, id: pluginSessionId }));
                const { wsdebugUrl } = yield* Effect.flatMap(request(id, { action: 'debug', pluginSessionId }), decodeDebugReply);
                yield* Effect.logInfo(`${manifest.id} loaded in ${app.appName} ${app.appVersion}, debugger ws://${wsdebugUrl[1]}`);
            }).pipe(Effect.ignoreCause({ log: 'Error', message: `${manifest.id} failed to load in ${app.appName}` }), FiberMap.run(loaders, id), forHost(app)),
        didRemoveRuntimeClient: ({ id, app }) => fail(({ client }) => client === id, ObjectModelError.unavailable(app.appName)()).pipe(Effect.andThen(FiberMap.remove(loaders, id)), Effect.andThen(Ref.update(sessions, HashMap.remove(id))), Effect.andThen(Effect.logInfo(`${app.appName} disconnected`)), forHost(app)),
        didPluginUnloaded: ({ plugin: { pluginId, hostPlugInSessionId, appInfo } }) => (pluginId === manifest.id ? sessions.pipe(Ref.update(HashMap.filter(({ id }) => id !== hostPlugInSessionId)), Effect.andThen(Effect.logInfo(`${manifest.id} unloaded from ${appInfo.appName}`))) : Effect.void),
        hostAppLog: ({ details: { level = '', message, appInfo } }) => Effect.logWithLevel(LEVELS.get(level) ?? 'Info')(message).pipe(forHost(appInfo)),
    });
    const pull = yield* Effect.mapError(Socket.readerString(socket), toolsUnavailable);
    yield* Effect.addFinalizer(() => failAll.pipe(Effect.andThen(current), Effect.flatMap(Effect.forEach(([client, { id }]) => nextRequestId.pipe(Effect.flatMap(sendPluginAction(client, { action: 'unload', pluginSessionId: id })), Effect.ignore), { concurrency: 'unbounded', discard: true }))));
    const receiveFrames = pull.pipe(
        Effect.succeed,
        Stream.fromPull,
        Stream.mapError(toolsUnavailable),
        Stream.filterMapEffect((text) =>
            decodeFrame(text).pipe(
                Effect.tapError(() => Effect.logWarning('skipped unknown UXP Developer Tools frame').pipe(Effect.annotateLogs({ frame: text }))),
                Effect.result,
            ),
        ),
        Stream.runForEach(handleFrame),
        Effect.ensuring(failAll),
    );
    const reloadOnManifest = fs.watch(folder).pipe(
        Stream.filter((event) => event._tag !== 'Remove' && path.basename(event.path) === UxpManifest.file),
        Stream.debounce('100 millis'),
        Stream.mapEffect(() => current),
        Stream.runForEach(
            Effect.forEach(([client, { app, id }]) => request(client, { action: 'reload', pluginSessionId: id }).pipe(Effect.andThen(Effect.logInfo(`${manifest.id} reloaded in ${app.appName}`)), Effect.ignoreCause({ log: 'Error', message: `${manifest.id} failed to reload in ${app.appName}` })), {
                concurrency: 'unbounded',
                discard: true,
            }),
        ),
    );
    return yield* Effect.raceFirst(receiveFrames, reloadOnManifest);
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { serveUxp };
