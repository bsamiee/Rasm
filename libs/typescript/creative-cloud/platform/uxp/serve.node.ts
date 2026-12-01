import { createServer } from 'node:http';
import Vulcan from '@adobe-fixed-uxp/uxp-devtools-helper/DevToolNativeLib';
import { layer } from '@effect/platform-node/NodeHttpServer';
import { Cause, Data, Deferred, Duration, Effect, FileSystem, Formatter, Layer, Match, Option, Path, Predicate, Record, Ref, Result, Schema, Stream } from 'effect';
import { HttpRouter, type HttpServerRequest, HttpServerResponse } from 'effect/http';
import { Socket } from 'effect/socket';
import { UxpManifest } from '#/manifest.shared';

// --- [TYPES] ---------------------------------------------------------------------------

interface Link {
    readonly send: (frame: Schema.Json) => Effect.Effect<void, Socket.SocketError>;
    readonly notify: (command: string, action: string, fields?: Record.ReadonlyRecord<string, Schema.Json>) => Effect.Effect<void, Socket.SocketError>;
    readonly request: (command: string, action: string, fields?: Record.ReadonlyRecord<string, Schema.Json>) => Effect.Effect<typeof Reply.Type, UxpError | Socket.SocketError>;
    readonly pending: Ref.Ref<Record.ReadonlyRecord<string, Deferred.Deferred<typeof Reply.Type>>>;
}
interface Host extends Link {
    readonly info: typeof Info.Type;
}
interface Broker {
    readonly folder: string;
    readonly plugin: string;
    readonly app: string;
    readonly answerTimeout: Duration.Duration;
    readonly sessions: Ref.Ref<Record.ReadonlyRecord<string, Host>>;
    readonly frontends: Ref.Ref<Record.ReadonlyRecord<string, Frontend>>;
}
type Frontend = Data.TaggedEnum<{
    Attached: { readonly writer: Socket.Writer };
    Releasing: { readonly answered: Deferred.Deferred<void> };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const BROKER = { host: '127.0.0.1', port: 14_001, endpoint: 'UTDS', version: '1.0.0' } as const;
const PATHS = { app: '/socket/app', cdt: '/socket/cdt/' } as const;
const RELEASE = JSON.stringify({ id: 0, method: 'Debugger.disable' });

// --- [MODELS] --------------------------------------------------------------------------

const Frontend = Data.taggedEnum<Frontend>();
const Wire = Schema.fromJsonString(Schema.Json);
const Reply = Schema.StructWithRest(Schema.Struct({ command: Schema.Literal('reply'), requestId: Schema.Int, error: Schema.optionalKey(Schema.String) }), [Schema.Record(Schema.String, Schema.Json)]).annotate({
    description: 'Host answer to one broker request, its result fields beside the request id',
});
const Frame = Schema.fromJsonString(
    Schema.Union([
        Schema.Struct({ command: Schema.Literal('initRuntimeClient') }),
        Reply,
        Schema.Struct({ command: Schema.Literal('CDT'), pluginSessionId: Schema.String, cdtMessage: Schema.String }),
        Schema.Struct({ command: Schema.Literal('UXP'), action: Schema.Literal('unloaded'), pluginSessionId: Schema.String }),
        Schema.Struct({ command: Schema.Literal('UXP'), action: Schema.Literal('log'), message: Schema.String }),
    ]),
).annotate({ description: 'Frame a UXP host sends its developer-tools broker on the app socket' });
const Info = Schema.Struct({ appId: Schema.String, appName: Schema.String, appVersion: Schema.String, uxpVersion: Schema.String }).annotate({ description: 'App/info answer naming the host build and its UXP' });
const Release = Schema.fromJsonString(Schema.Struct({ id: Schema.Literal(0) })).annotate({ description: 'CDP answer to the Debugger.disable a broker sends for a debugger that left' });
const Loaded = Schema.Struct({ pluginSessionId: Schema.NonEmptyString }).annotate({ description: 'Plugin/load or Plugin/reload answer naming the session a debugger attaches to' });

// --- [ERRORS] --------------------------------------------------------------------------

class UxpError extends Schema.TaggedError<UxpError, { readonly brand: unique symbol }>()('UxpError', {
    reason: Schema.TaggedUnion({ Refused: { error: Schema.String }, Unanswered: { within: Schema.Duration } }),
    subject: Schema.String,
    message: Schema.String,
}) {
    static readonly of = (reason: UxpError['reason'], subject: string) =>
        UxpError.make({ reason, subject, message: [subject, reason._tag.toLowerCase(), ...UxpError.fields.reason.match(reason, { Refused: ({ error }) => [Formatter.format(error)], Unanswered: ({ within }) => ['within', Duration.format(within)] })].join(' ') });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const address = (id: string) => `ws://${BROKER.host}:${BROKER.port}${PATHS.cdt}${id}`;
const frames = <E, R>(socket: Socket.Socket, opened: Effect.Effect<void, E, R>) => Stream.fromPull(Effect.tap(Socket.readerString(socket), () => opened)).pipe(Stream.catchTag('SocketError', () => Stream.empty));
const link = Effect.fnUntraced(function* (socket: Socket.Socket, answerTimeout: Duration.Duration) {
    const [writer, pending, counter] = yield* Effect.all([socket.writer, Ref.make<Record.ReadonlyRecord<string, Deferred.Deferred<typeof Reply.Type>>>({}), Ref.make(0)]);
    const send: Link['send'] = (frame) => Effect.flatMap(Effect.orDie(Schema.encodeEffect(Wire)(frame)), writer.write);
    const numbered = (command: string, action: string, fields: Record.ReadonlyRecord<string, Schema.Json> = {}) =>
        Effect.map(
            Ref.updateAndGet(counter, (at) => at + 1),
            (requestId) => ({ ...fields, command, action, requestId }),
        );
    const request: Link['request'] = Effect.fnUntraced(function* (command, action, fields) {
        const subject = `${command}/${action}`;
        const [sent, answer] = yield* Effect.all([numbered(command, action, fields), Deferred.make<typeof Reply.Type>()]);
        const key = String(sent.requestId);
        yield* Ref.update(pending, Record.set(key, answer));
        yield* send(sent);
        const reply = yield* Deferred.await(answer).pipe(Effect.timeoutOrElse({ duration: answerTimeout, orElse: () => UxpError.of({ _tag: 'Unanswered', within: answerTimeout }, subject) }), Effect.ensuring(Ref.update(pending, Record.remove(key))));
        return reply.error === undefined || reply.error === '' ? reply : yield* UxpError.of({ _tag: 'Refused', error: reply.error }, subject);
    });
    return { send, notify: (command, action, fields) => Effect.flatMap(numbered(command, action, fields), send), request, pending } satisfies Link;
});
const replied = (pending: Link['pending'], reply: typeof Reply.Type) =>
    Effect.flatMap(Ref.get(pending), (held) =>
        Option.match(Record.get(held, String(reply.requestId)), {
            onNone: () => Effect.logDebug(`Host answer ${String(reply.requestId)} closes no open request`),
            onSome: (answer) => Deferred.succeed(answer, reply),
        }),
    );
const relayed = (broker: Broker, id: string, cdtMessage: string) =>
    Effect.flatMap(Ref.get(broker.frontends), (held) =>
        Option.match(Record.get(held, id), {
            onNone: () => Effect.void,
            onSome: Frontend.$match({
                Attached: ({ writer }) => Effect.ignore(writer.write(cdtMessage)),
                Releasing: ({ answered }) => Effect.when(Deferred.succeed(answered, undefined), Schema.decodeOption(Release)(cdtMessage).pipe(Option.isSome, Effect.succeed)),
            }),
        }),
    );
const placed = Effect.fnUntraced(function* (broker: Broker, host: Host) {
    const { pluginSessionId } = yield* Effect.flatMap(host.request('Plugin', 'load', { params: { provider: { type: 'disk', path: broker.folder } }, breakOnStart: false }), Schema.decodeUnknownEffect(Loaded));
    yield* Ref.update(broker.sessions, Record.set(pluginSessionId, host));
    yield* Effect.logInfo(`${broker.plugin} loaded in ${host.info.appName} ${host.info.appVersion}, its debugger attaches at ${address(pluginSessionId)}`);
});
const identified = Effect.fnUntraced(function* (broker: Broker, linked: Link, held: Ref.Ref<Option.Option<typeof Info.Type>>) {
    const info = yield* Effect.flatMap(linked.request('App', 'info'), Schema.decodeUnknownEffect(Info));
    yield* Ref.set(held, Option.some(info));
    yield* Effect.logInfo(`${info.appName} ${info.appVersion} (${info.appId}, UXP ${info.uxpVersion}) connected`);
    return yield* info.appId === broker.app ? placed(broker, { ...linked, info }) : Effect.logInfo(`${broker.plugin} declares host ${broker.app}, so ${info.appName} takes no load`);
});
const connect = Effect.fnUntraced(function* (broker: Broker, socket: Socket.Socket) {
    const [linked, held] = yield* Effect.all([link(socket, broker.answerTimeout), Ref.make(Option.none<typeof Info.Type>())]);
    const decoded = (text: string) => Effect.catchTag(Effect.map(Schema.decodeEffect(Frame)(text), Result.succeed), 'SchemaError', () => Effect.as(Effect.logWarning(`Host frame skipped, none of its known commands: ${text}`), Result.failVoid));
    yield* frames(socket, linked.send({ command: 'ready' })).pipe(
        Stream.filterMapEffect(decoded),
        Stream.runForEach(
            Match.type<typeof Frame.Type>().pipe(
                Match.when({ command: 'initRuntimeClient' }, () =>
                    identified(broker, linked, held).pipe(
                        Effect.tapCause((cause) => Effect.logError(`${broker.plugin} did not load`, cause)),
                        Effect.forkScoped,
                        Effect.asVoid,
                    ),
                ),
                Match.when({ command: 'reply' }, (reply) => replied(linked.pending, reply)),
                Match.when({ command: 'CDT' }, ({ pluginSessionId, cdtMessage }) => relayed(broker, pluginSessionId, cdtMessage)),
                Match.when({ command: 'UXP', action: 'unloaded' }, ({ pluginSessionId }) => Effect.andThen(Ref.update(broker.sessions, Record.remove(pluginSessionId)), Effect.logInfo(`${broker.plugin} session ${pluginSessionId} unloaded`))),
                Match.when({ command: 'UXP', action: 'log' }, ({ message }) => Effect.logInfo(message)),
                Match.exhaustive,
            ),
        ),
    );
    yield* Ref.update(
        broker.sessions,
        Record.filter((host) => host.pending !== linked.pending),
    );
    yield* Effect.logInfo(`${Option.match(yield* Ref.get(held), { onNone: () => 'Unidentified host', onSome: ({ appName }) => appName })} disconnected`);
}, Effect.scoped);
const released = Effect.fnUntraced(function* (broker: Broker, id: string, host: Host, answered: Deferred.Deferred<void>) {
    yield* host.send({ command: 'CDT', pluginSessionId: id, cdtMessage: RELEASE });
    yield* Effect.timeoutOption(Deferred.await(answered), broker.answerTimeout);
    yield* Ref.update(
        broker.frontends,
        Record.filter((held, key) => key !== id || !Frontend.$is('Releasing')(held) || held.answered !== answered),
    );
    yield* host.notify('Plugin', 'cdtDisconnected', { pluginSessionId: id });
});
const attach = Effect.fnUntraced(function* (broker: Broker, id: string, host: Host, socket: Socket.Socket) {
    const [writer, answered] = yield* Effect.all([socket.writer, Deferred.make<void>()]);
    const opened = Effect.gen(function* () {
        const replaced = yield* Ref.modify(broker.frontends, (held) => [Option.filter(Record.get(held, id), Frontend.$is('Attached')), Record.set(held, id, Frontend.Attached({ writer }))]);
        yield* Effect.transposeOption(Option.map(replaced, (previous) => Effect.ignore(previous.writer.write(new Socket.CloseEvent(4000, 'Replaced by a newer debugger')))));
        yield* host.notify('Plugin', 'cdtConnected', { pluginSessionId: id });
    });
    yield* frames(socket, opened).pipe(Stream.runForEach((cdtMessage) => host.send({ command: 'CDT', pluginSessionId: id, cdtMessage })));
    const last = yield* Ref.modify(broker.frontends, (held) => (Option.exists(Record.get(held, id), (current) => Frontend.$is('Attached')(current) && current.writer === writer) ? [true, Record.set(held, id, Frontend.Releasing({ answered }))] : [false, held]));
    yield* Effect.when(Effect.ignore(released(broker, id, host, answered)), Effect.succeed(last));
}, Effect.scoped);
const debugged = (broker: Broker) => (request: HttpServerRequest.HttpServerRequest) =>
    Effect.gen(function* () {
        const { session = '' } = yield* HttpRouter.params;
        const host = Record.get(yield* Ref.get(broker.sessions), session);
        return yield* Option.match(host, {
            onNone: () => Effect.succeed(HttpServerResponse.empty({ status: 404 })),
            onSome: (held) =>
                Effect.as(
                    Effect.flatMap(request.upgrade, (socket) => attach(broker, session, held, socket)),
                    HttpServerResponse.empty(),
                ),
        });
    });
const rekeyed = (broker: Broker, id: string, host: Host, reloaded: Option.Option<typeof Loaded.Type>) =>
    Option.match(
        Option.filter(reloaded, ({ pluginSessionId }) => pluginSessionId !== id),
        { onNone: () => Effect.void, onSome: ({ pluginSessionId }) => Ref.update(broker.sessions, (all) => Record.set(Record.remove(all, id), pluginSessionId, host)) },
    );
const reloaded = (broker: Broker) =>
    Effect.flatMap(Ref.get(broker.sessions), (held) =>
        Effect.forEach(
            Record.toEntries(held),
            ([id, host]) =>
                host.request('Plugin', 'reload', { pluginSessionId: id }).pipe(
                    Effect.map(Schema.decodeUnknownOption(Loaded)),
                    Effect.flatMap((answer) => rekeyed(broker, id, host, answer)),
                    Effect.andThen(Effect.logInfo(`${broker.plugin} reloaded in ${host.info.appName}`)),
                    Effect.catchCause((cause) => Effect.logError(`${broker.plugin} did not reload in ${host.info.appName}`, cause)),
                ),
            { discard: true },
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const serve = Effect.fn('serve')(function* (folder: string, { answerTimeout, reloadDebounce }: { readonly answerTimeout: Duration.Duration; readonly reloadDebounce: Duration.Duration }) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const { id: plugin, host } = yield* Effect.flatMap(fs.readFileString(path.join(folder, UxpManifest.file)), Schema.decodeEffect(UxpManifest.Package));
    const [sessions, frontends, details] = yield* Effect.all([Ref.make<Record.ReadonlyRecord<string, Host>>({}), Ref.make<Record.ReadonlyRecord<string, Frontend>>({}), Effect.orDie(Schema.encodeEffect(Wire)({ port: BROKER.port }))]);
    const broker: Broker = { folder, plugin, app: host.app, answerTimeout, sessions, frontends };
    const routes = Layer.mergeAll(
        HttpRouter.add('GET', PATHS.app, (request) =>
            request.upgrade.pipe(
                Effect.flatMap((socket) => connect(broker, socket)),
                Effect.tapCauseIf(Predicate.not(Cause.hasInterruptsOnly), (cause) => Effect.logError('UXP host connection failed', cause)),
                Effect.as(HttpServerResponse.empty()),
            ),
        ),
        HttpRouter.add('GET', `${PATHS.cdt}:session`, debugged(broker)),
        HttpRouter.add(
            'GET',
            '/json/list',
            Effect.flatMap(Ref.get(sessions), (held) => HttpServerResponse.json(Record.collect(held, (id, { info }) => ({ id, type: 'node', title: `${plugin} in ${info.appName} ${info.appVersion}`, description: `UXP ${info.uxpVersion}`, webSocketDebuggerUrl: address(id) })))),
        ),
    );
    yield* Layer.build(HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }).pipe(Layer.provide(layer(createServer, { host: BROKER.host, port: BROKER.port }))));
    yield* Effect.acquireRelease(
        Effect.sync(() => {
            const adapter = new Vulcan.VulcanAdapter(BROKER.endpoint, BROKER.version);
            adapter.setServerDetails(true, details);
            return adapter;
        }),
        (adapter) =>
            Effect.sync(() => {
                adapter.setServerDetails(false, details);
                adapter.disconnect();
            }),
    );
    yield* Effect.logInfo(`UXP broker for ${plugin} listening on ${BROKER.host}:${String(BROKER.port)}, announced once to running ${host.app} hosts`);
    return yield* fs.watch(folder).pipe(
        Stream.debounce(reloadDebounce),
        Stream.runForEach(() => reloaded(broker)),
    );
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
