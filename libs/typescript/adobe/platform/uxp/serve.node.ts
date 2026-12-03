import { HostError } from '@rasm/object-model/host-object';
import { Cause, Deferred, Duration, Effect, FileSystem, Match, Option, Path, Record, Ref, Result, Schema, Stream } from 'effect';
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

const SERVICE = { host: '127.0.0.1', port: 14_001, path: '/socket/cli', prefs: ['Adobe UXP Developer Tool', 'app_prefs.json'] } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Wire = Schema.fromJsonString(Schema.Json);
const App = Schema.Struct({ appId: Schema.String, appName: Schema.String, appVersion: Schema.String });
const Reply = Schema.StructWithRest(Schema.Struct({ command: Schema.Literal('reply'), requestId: Schema.Int, error: Schema.optionalKey(Schema.String) }), [Schema.Record(Schema.String, Schema.Json)]);
const Frame = Schema.fromJsonString(
    Schema.Union([
        Schema.Struct({ command: Schema.Literal('didAddRuntimeClient'), id: Schema.Int, app: App }),
        Schema.Struct({ command: Schema.Literal('didRemoveRuntimeClient'), id: Schema.Int, app: App }),
        Schema.Struct({ command: Schema.Literal('didCompleteConnection') }),
        Schema.Struct({ command: Schema.Literal('didPluginUnloaded'), plugin: Schema.Struct({ pluginId: Schema.String, hostPlugInSessionId: Schema.String, appInfo: App }) }),
        Schema.Struct({ command: Schema.Literal('hostAppLog'), details: Schema.Struct({ message: Schema.String, appInfo: App }) }),
        Reply,
    ]),
);
const Prefs = Schema.fromJsonString(Schema.Struct({ port: Schema.optionalKey(Schema.Union([Schema.Int, Schema.FiniteFromString])) }));
const Loaded = Schema.Struct({ pluginSessionId: Schema.NonEmptyString });
const Debugged = Schema.Struct({ wsdebugUrl: Schema.TemplateLiteralParser(['ws=', Schema.String]) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const serve = Effect.fn('serve')(function* (folder: string, { answerTimeout, reloadDebounce }: { readonly answerTimeout: Duration.Duration; readonly reloadDebounce: Duration.Duration }) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const { id: plugin, host } = yield* Effect.flatMap(fs.readFileString(path.join(folder, UxpManifest.file)), Schema.decodeEffect(UxpManifest.Package));
    const { port = SERVICE.port } = yield* UxpPackage.adobeFolder.pipe(
        Effect.flatMap((adobe) => fs.readFileString(path.join(adobe, ...SERVICE.prefs))),
        Effect.flatMap(Schema.decodeEffect(Prefs)),
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed<typeof Prefs.Type>({})),
    );
    const service = `ws://${SERVICE.host}:${String(port)}${SERVICE.path}`;
    const socket = yield* Effect.provide(Socket.makeWebSocket(service), Socket.layerWebSocketConstructorGlobal);
    const [writer, pending, counter, sessions, connected] = yield* Effect.all([socket.writer, Ref.make<Record.ReadonlyRecord<string, Deferred.Deferred<typeof Reply.Type>>>({}), Ref.make(0), Ref.make<Record.ReadonlyRecord<string, Session>>({}), Deferred.make<void>()]);
    const numbered = Ref.updateAndGet(counter, (at) => at + 1);
    const proxied = (requestId: number, client: number, action: Action, fields: Record.ReadonlyRecord<string, Schema.Json>) => Effect.flatMap(Effect.orDie(Schema.encodeEffect(Wire)({ command: 'proxy', clientId: client, requestId, message: { ...fields, command: 'Plugin', action } })), writer.write);
    const request = Effect.fnUntraced(function* (client: number, action: Action, fields: Record.ReadonlyRecord<string, Schema.Json>) {
        const [requestId, answer] = yield* Effect.all([numbered, Deferred.make<typeof Reply.Type>()]);
        const key = String(requestId);
        yield* Ref.update(pending, Record.set(key, answer));
        yield* proxied(requestId, client, action, fields);
        const reply = yield* Deferred.await(answer).pipe(Effect.timeoutOrElse({ duration: answerTimeout, orElse: () => new Cause.TimeoutError(`Plugin/${action} unanswered within ${Duration.format(answerTimeout)}`) }), Effect.ensuring(Ref.update(pending, Record.remove(key))));
        return reply.error === undefined || reply.error === '' ? reply : yield* HostError.refused(`Plugin/${action}`)(reply.error);
    });
    const placed = Effect.fnUntraced(function* (client: number, app: typeof App.Type) {
        yield* Deferred.await(connected);
        const { pluginSessionId } = yield* Effect.flatMap(request(client, 'load', { params: { provider: { type: 'disk', path: folder } }, breakOnStart: false }), Schema.decodeUnknownEffect(Loaded));
        yield* Ref.update(sessions, Record.set(String(client), { client, app, id: pluginSessionId }));
        const { wsdebugUrl } = yield* Effect.flatMap(request(client, 'debug', { pluginSessionId }), Schema.decodeUnknownEffect(Debugged));
        yield* Effect.logInfo(`${plugin} loaded in ${app.appName} ${app.appVersion}, its debugger attaches at ws://${wsdebugUrl[1]}`);
    });
    const reload = Effect.fnUntraced(
        function* ({ client, app, id }: Session) {
            const { pluginSessionId } = yield* Effect.flatMap(request(client, 'reload', { pluginSessionId: id }), Schema.decodeUnknownEffect(Loaded));
            yield* Ref.update(sessions, Record.set(String(client), { client, app, id: pluginSessionId }));
            yield* Effect.logInfo(`${plugin} reloaded in ${app.appName}`);
        },
        (reloading, { app }) => Effect.catchCause(reloading, (cause) => Effect.logError(`${plugin} did not reload in ${app.appName}`, cause)),
    );
    const unloaded = Effect.gen(function* () {
        for (const { client, id } of Record.values(yield* Ref.get(sessions))) {
            yield* Effect.ignore(proxied(yield* numbered, client, 'unload', { pluginSessionId: id }));
        }
    });
    const handled = Match.type<typeof Frame.Type>().pipe(
        Match.when({ command: 'reply' }, (reply) =>
            Effect.flatMap(Ref.get(pending), (held) =>
                Option.match(Record.get(held, String(reply.requestId)), {
                    onNone: () => Effect.logDebug(`UXP Developer Tools answer ${String(reply.requestId)} closes no open request`),
                    onSome: (answer) => Deferred.succeed(answer, reply),
                }),
            ),
        ),
        Match.when({ command: 'didCompleteConnection' }, () => Effect.andThen(Deferred.succeed(connected, undefined), Effect.logInfo(`UXP Developer Tools at ${service} connected, loading ${plugin} into each ${host.app} host it lists`))),
        Match.when({ command: 'didAddRuntimeClient', app: { appId: host.app } }, ({ id, app }) =>
            placed(id, app).pipe(
                Effect.tapCause((cause) => Effect.logError(`${plugin} did not load in ${app.appName}`, cause)),
                Effect.forkScoped,
                Effect.asVoid,
            ),
        ),
        Match.when({ command: 'didRemoveRuntimeClient', app: { appId: host.app } }, ({ id, app }) => Effect.andThen(Ref.update(sessions, Record.remove(String(id))), Effect.logInfo(`${app.appName} disconnected`))),
        Match.when({ command: 'didPluginUnloaded', plugin: { pluginId: plugin } }, ({ plugin: { hostPlugInSessionId, appInfo } }) =>
            Effect.andThen(
                Ref.update(
                    sessions,
                    Record.filter(({ id }) => id !== hostPlugInSessionId),
                ),
                Effect.logInfo(`${plugin} unloaded from ${appInfo.appName}`),
            ),
        ),
        Match.when({ command: 'hostAppLog', details: { appInfo: { appId: host.app } } }, ({ details }) => Effect.logInfo(details.message)),
        Match.orElse(() => Effect.void),
    );
    const decoded = (text: string) => Effect.catchTag(Effect.map(Schema.decodeEffect(Frame)(text), Result.succeed), 'SchemaError', () => Effect.as(Effect.logWarning(`UXP Developer Tools frame skipped, none of its known commands: ${text}`), Result.failVoid));
    const listened = Stream.fromPull(Effect.tap(Socket.readerString(socket), () => Effect.addFinalizer(() => unloaded))).pipe(Stream.mapError(HostError.of({ _tag: 'Unavailable' }, `UXP Developer Tools at ${service}`)), Stream.filterMapEffect(decoded), Stream.runForEach(handled));
    return yield* Effect.all(
        [
            listened,
            fs.watch(folder).pipe(
                Stream.debounce(reloadDebounce),
                Stream.runForEach(() => Effect.flatMap(Ref.get(sessions), (held) => Effect.forEach(Record.values(held), reload, { discard: true }))),
            ),
        ],
        { concurrency: 'unbounded', discard: true },
    );
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
