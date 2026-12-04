import { Array, Cause, Context, Deferred, Duration, Effect, Exit, Latch, Layer, Number, Option, Predicate, Record, Ref, Schedule, Schema, type Scope, Stream, SubscriptionRef } from 'effect';
import { Headers, HttpRouter, type HttpServerError, HttpServerRequest, HttpServerResponse, Url, UrlParams } from 'effect/http';
import { NetAddress } from 'effect/net';
import { type Rpc, RpcClient, type RpcClientError, type RpcGroup, type RpcSerialization, RpcServer } from 'effect/rpc';
import { Socket, SocketServer } from 'effect/socket';

// --- [TYPES] ---------------------------------------------------------------------------

interface Peer<Rpcs extends Rpc.Any, Identity = undefined, Flatten extends boolean = false> {
    readonly key: string;
    readonly identity: Identity;
    readonly requests: ReadonlySet<string>;
    readonly client: Flatten extends true ? RpcClient.RpcClient.Flat<Rpcs, RpcClientError.RpcClientError> : RpcClient.RpcClient<Rpcs, RpcClientError.RpcClientError>;
    readonly serves: <Sub extends Rpc.Any>(group: RpcGroup.RpcGroup<Sub>) => boolean;
    readonly disconnect: (close?: Socket.CloseEvent) => Effect.Effect<void>;
}
type SocketOptions = NonNullable<Parameters<typeof Socket.makeWebSocket>[1]>;
type ServerOptions = NonNullable<Parameters<typeof RpcServer.layer>[1]>;
type DialOptions<E = never, R = never> = SocketOptions &
    ServerOptions & {
        readonly url: URL;
        readonly peer?: Effect.Effect<UrlParams.Input, E, R> | undefined;
        readonly redial?: Duration.Input | undefined;
    };
type ProtocolOptions = Omit<NonNullable<Parameters<typeof RpcClient.makeProtocolSocket>[0]>, 'retryPolicy' | 'retryTransientErrors' | 'onTransientError'>;
type ClientOptions<Flatten extends boolean> = Omit<NonNullable<Parameters<typeof RpcClient.make>[1]>, 'flatten'> & {
    readonly flatten?: Flatten | undefined;
};
type ListenBase<Flatten extends boolean> = ProtocolOptions &
    ClientOptions<Flatten> & {
        readonly path: HttpRouter.PathInput;
        readonly origin?: string | Predicate.Predicate<Option.Option<string>> | undefined;
    };
interface ListenIdentified<Identity, RD, Flatten extends boolean> extends ListenBase<Flatten> {
    readonly peer: Schema.ConstraintCodec<Identity, Record.ReadonlyRecord<string, string | readonly string[] | undefined>, RD, unknown>;
    readonly key: (identity: Identity) => string;
}
interface Listener<Rpcs extends Rpc.Any, Identity, Flatten extends boolean> {
    readonly peers: Effect.Effect<readonly Peer<Rpcs, Identity, Flatten>[]>;
    readonly changes: Stream.Stream<readonly Peer<Rpcs, Identity, Flatten>[]>;
    readonly get: (key: string) => Effect.Effect<Option.Option<Peer<Rpcs, Identity, Flatten>>>;
}
type RouteRequirements<Rpcs extends Rpc.Any, RD = never, EI = never> = HttpRouter.HttpRouter | RpcSerialization.RpcSerialization | Rpc.MiddlewareClient<Rpcs> | RD | HttpRouter.Request.From<'Error', HttpServerError.HttpServerError | EI>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUPERSEDED = new Socket.CloseEvent(4000, 'superseded by newer peer of its key');
const CLOSED = new Socket.CloseEvent(1000);
const REQUESTS = 'requests';

// --- [OPERATIONS] ----------------------------------------------------------------------

const openError = (cause: unknown) => Socket.SocketError.make({ reason: Socket.SocketOpenError.make({ kind: 'Unknown', cause }) });
const isOpenError = (error: unknown) => Socket.isSocketError(error) && Schema.is(Socket.SocketOpenError)(error.reason);
const ensureOpenError = (error: Socket.SocketError) => (Schema.is(Socket.SocketOpenError)(error.reason) ? error : openError(error));
const originAllowed = (origin: ListenBase<boolean>['origin'], headers: Headers.Headers) => {
    if (origin === undefined) {
        return true;
    }
    const header = Headers.get(headers, 'origin');
    return Predicate.isString(origin) ? Option.contains(header, origin) : origin(header);
};
const connect = Effect.fnUntraced(
    function* <A, X, Y>(href: string, options: SocketOptions, handler: (socket: Socket.Socket) => Effect.Effect<A, X, Y>) {
        const { reader, writer } = yield* Socket.makeWebSocket(href, options);
        const [opened, superseded] = yield* Effect.all([Effect.mapError(reader, ensureOpenError), Ref.make(false)]);
        const pull = Effect.tapError(opened.pull, ({ reason }) => Ref.set(superseded, Schema.is(Socket.SocketCloseError)(reason) && reason.code === SUPERSEDED.code));
        yield* handler(Socket.make({ reader: Effect.succeed({ ...opened, pull }), writer }));
        return yield* Ref.get(superseded);
    },
    Effect.scoped,
    Effect.exit,
);
const dial = <Rpcs extends Rpc.Any, E = never, R = never>(group: RpcGroup.RpcGroup<Rpcs>, { url, peer, redial = Duration.seconds(1), openTimeout, protocols, headers, highWaterMark, disableFatalDefects = true, ...serverOptions }: DialOptions<E, R>) => {
    const delay = Duration.fromInputUnsafe(redial);
    const socketOptions: SocketOptions = { openTimeout, protocols, headers, highWaterMark };
    const advertised = [...group.requests.keys()].map((tag): readonly [string, string] => [REQUESTS, tag]);
    const target =
        peer === undefined
            ? Effect.succeed(Url.modifyUrlParams(url, (existing) => existing.pipe(UrlParams.remove(REQUESTS), UrlParams.appendAll(advertised))).href)
            : Effect.map(peer, (identity) => Url.modifyUrlParams(url, (existing) => existing.pipe(UrlParams.setAll(identity), UrlParams.remove(REQUESTS), UrlParams.appendAll(advertised))).href);
    const server = Effect.map(Effect.context<R | Socket.WebSocketConstructor>(), (services) => ({
        address: NetAddress.inetAddressUnsafe(NetAddress.ipv4Unspecified, 0),
        run: <A, X, Y>(handler: (socket: Socket.Socket) => Effect.Effect<A, X, Y>) =>
            Stream.fromEffectSchedule(
                Effect.flatMap(target, (href) => connect(href, socketOptions, handler)),
                Schedule.forever.pipe(
                    Schedule.setInputType<Exit.Exit<boolean, X | Socket.SocketError>>(),
                    Schedule.addDelay(({ input }) => Effect.succeed(Option.exists(Exit.findErrorOption(input), isOpenError) ? delay : Duration.zero)),
                ),
            ).pipe(
                Stream.takeUntil((exit) => Exit.isSuccess(exit) && exit.value),
                Stream.map((exit) => Option.map(Option.filter(Exit.getCause(exit), Predicate.not(Cause.hasInterruptsOnly)), Cause.pretty)),
                Stream.changes,
                Stream.runForEach(Option.match({ onNone: () => Effect.void, onSome: (failure) => Effect.logError(`${url.href}: peer failed, redial at once after a close, in ${Duration.format(delay)} after a refusal`, failure) })),
                Effect.andThen(Effect.logInfo(`${url.href}: peer ended, newer peer of its key connected`)),
                Effect.catchCause((cause) => (Cause.hasInterruptsOnly(cause) ? Effect.interrupt : Effect.logError(`${url.href}: peer ended, peer identity failed`, cause))),
                Effect.andThen(Effect.never),
                Effect.updateContext((current: Context.Context<Exclude<Y, Scope.Scope>>) => Context.merge(services, current)),
            ),
    }));
    return RpcServer.layer(group, { disableFatalDefects, ...serverOptions }).pipe(Layer.provide(RpcServer.layerProtocolSocketServer), Layer.provide(Layer.effect(SocketServer.SocketServer)(server)));
};
const accept = Effect.fnUntraced(function* <Rpcs extends Rpc.Any, Identity, EI, RD, const Flatten extends boolean>(
    group: RpcGroup.RpcGroup<Rpcs>,
    options: ListenBase<Flatten>,
    links: SubscriptionRef.SubscriptionRef<Record.ReadonlyRecord<string, Peer<Rpcs, Identity, Flatten>>>,
    identify: Effect.Effect<{ readonly key: string; readonly identity: Identity }, EI, HttpServerRequest.ParsedSearchParams | RD>,
    request: HttpServerRequest.HttpServerRequest,
) {
    const [{ key: name, identity }, params] = yield* Effect.all([identify, HttpServerRequest.ParsedSearchParams]);
    const [socket, made, connected, ended] = yield* Effect.all([request.upgrade, Deferred.make<Peer<Rpcs, Identity, Flatten>>(), Ref.make<Option.Option<Peer<Rpcs, Identity, Flatten>>>(Option.none()), Latch.make()]);
    const writer = yield* socket.writer;
    const requests: ReadonlySet<string> = new Set(Option.match(Record.get(params, REQUESTS), { onNone: Array.empty, onSome: Array.ensure }));
    const hooks = {
        onConnect: Effect.gen(function* () {
            const entry = yield* Deferred.await(made);
            yield* Ref.set(connected, Option.some(entry));
            const stale = yield* SubscriptionRef.modify(links, (held) => [Record.get(held, name), Record.set(held, name, entry)]);
            yield* Effect.transposeOption(Option.map(stale, (previous) => previous.disconnect(SUPERSEDED)));
            yield* Effect.logInfo('peer connected');
        }),
        onDisconnect: Effect.gen(function* () {
            const entry = yield* Ref.get(connected);
            if (Option.isSome(entry)) {
                yield* SubscriptionRef.update(links, (held) => (held[name] === entry.value ? Record.remove(held, name) : held));
                yield* Effect.logInfo('peer disconnected');
            }
            yield* ended.open;
        }),
    };
    const { pingInterval = Duration.infinity, pingTimeout, onPingTimeout, flatten, spanPrefix, spanAttributes, generateRequestId, disableTracing } = options;
    const protocol = yield* RpcClient.makeProtocolSocket({ pingInterval, pingTimeout, onPingTimeout, retryPolicy: Schedule.recurs(0) }).pipe(Effect.provideService(RpcClient.ConnectionHooks, hooks), Effect.provideService(Socket.Socket, socket), Effect.annotateLogs(params));
    const client = yield* Effect.provideService(RpcClient.make(group, { flatten, spanPrefix, spanAttributes, generateRequestId, disableTracing }), RpcClient.Protocol, protocol);
    const disconnect = (close: Socket.CloseEvent = CLOSED) => Effect.ignore(writer.write(close));
    const serves = <Sub extends Rpc.Any>(sub: RpcGroup.RpcGroup<Sub>) => requests.isSupersetOf(sub.requests);
    yield* Deferred.succeed(made, { key: name, identity, requests, client, serves, disconnect });
    return yield* Effect.as(ended.await, HttpServerResponse.empty());
});
const register = Effect.fnUntraced(function* <Rpcs extends Rpc.Any, Identity, EI, RD, const Flatten extends boolean>(
    group: RpcGroup.RpcGroup<Rpcs>,
    options: ListenBase<Flatten>,
    identify: (nextId: Effect.Effect<string>) => Effect.Effect<{ readonly key: string; readonly identity: Identity }, EI, HttpServerRequest.ParsedSearchParams | RD>,
) {
    const [router, links, counter, services] = yield* Effect.all([HttpRouter.HttpRouter, SubscriptionRef.make<Record.ReadonlyRecord<string, Peer<Rpcs, Identity, Flatten>>>({}), Ref.make(0), Effect.context<RpcSerialization.RpcSerialization | Rpc.MiddlewareClient<Rpcs> | RD>()]);
    const nextId = Effect.map(Ref.updateAndGet(counter, Number.increment), String);
    const resolved = identify(nextId);
    yield* router.add('GET', options.path, (request) =>
        originAllowed(options.origin, request.headers) ? Effect.updateContext(accept(group, options, links, resolved, request), (context: Context.Context<HttpRouter.Provided>) => Context.merge(services, context)) : Effect.succeed(HttpServerResponse.empty({ status: 403 })),
    );
    return {
        peers: Effect.map(SubscriptionRef.get(links), Record.values),
        changes: Stream.map(SubscriptionRef.changes(links), Record.values),
        get: (key: string) => Effect.map(SubscriptionRef.get(links), Record.get(key)),
    };
});
function listen<Rpcs extends Rpc.Any, Identity, RD, const Flatten extends boolean = false>(group: RpcGroup.RpcGroup<Rpcs>, options: ListenIdentified<Identity, RD, Flatten>): Effect.Effect<Listener<Rpcs, Identity, Flatten>, never, RouteRequirements<Rpcs, RD, Schema.SchemaError>>;
function listen<Rpcs extends Rpc.Any, const Flatten extends boolean = false>(group: RpcGroup.RpcGroup<Rpcs>, options: ListenBase<Flatten>): Effect.Effect<Listener<Rpcs, undefined, Flatten>, never, RouteRequirements<Rpcs>>;
function listen<Rpcs extends Rpc.Any, Identity, RD, const Flatten extends boolean = false>(
    group: RpcGroup.RpcGroup<Rpcs>,
    options: ListenIdentified<Identity, RD, Flatten> | ListenBase<Flatten>,
): Effect.Effect<Listener<Rpcs, Identity, Flatten> | Listener<Rpcs, undefined, Flatten>, never, RouteRequirements<Rpcs, RD, Schema.SchemaError>> {
    if ('peer' in options) {
        return register(group, options, () => HttpServerRequest.schemaSearchParams(options.peer).pipe(Effect.map((identity) => ({ key: options.key(identity), identity }))));
    }
    return register(group, options, (nextId) => Effect.map(nextId, (key) => ({ key, identity: undefined })));
}
const Peer = {
    dial,
    listen,
    serves:
        <Sub extends Rpc.Any>(group: RpcGroup.RpcGroup<Sub>) =>
        ({ requests }: { readonly requests: ReadonlySet<string> }) =>
            requests.isSupersetOf(group.requests),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Peer };
